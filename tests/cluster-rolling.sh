#!/usr/bin/env bash
# The rolling restart of the upgrade guide on a real cluster. Started by local-docker-cluster.sh inside the
# container next to the brokers; the agents run inside the broker containers (they run rabbitmq-upgrade and
# rabbitmq-queues there), so the commands of the guide are really executed.
#   tests/cluster-rolling.sh BIN_DIR
# Needs: RMQ_CLUSTER_MGMT_URLS, RMQ_USER, RMQ_PASSWORD, RMQ_AGENT_URLS, RMQDIAG_TOKEN.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: cluster-rolling.sh BIN_DIR}" && pwd)"
read -r -a urls <<<"${RMQ_CLUSTER_MGMT_URLS:?RMQ_CLUSTER_MGMT_URLS}"
read -r -a agents <<<"${RMQ_AGENT_URLS:?RMQ_AGENT_URLS}"
rmq_user="${RMQ_USER:?RMQ_USER}"
rmq_pass="${RMQ_PASSWORD:?RMQ_PASSWORD}"
: "${RMQDIAG_TOKEN:?RMQDIAG_TOKEN}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

version="$("$bin/rmqdiag" version | awk '{print $2}')"
version="${version%-dev}"
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$version" | sort -V | head -1)" = "$1" ]; }
if ! version_ge 0.2.1; then
  skip "rolling restart of the upgrade guide (from 0.2.1)"
  exit 0
fi

run() {
  OUT="$("$@" 2>&1)"
  RC=$?
}
api() { curl -fsS -u "$rmq_user:$rmq_pass" "$@"; }
agent_args=()
for a in "${agents[@]}"; do agent_args+=(--agent "$a"); done
up_nodes() { api "${urls[0]}/api/nodes" | python3 -I -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if n["running"]))'; }
# whole_cluster: waits until every node runs and RabbitMQ calls all of them safe.
whole_cluster() {
  for _ in $(seq 1 60); do
    if [ "$(up_nodes 2>/dev/null)" = 3 ] && "$bin/rmqdiag" health "${agent_args[@]}" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
# leader_nodes: how many different nodes lead the queues of this run.
leader_nodes() {
  api "${urls[0]}/api/queues/%2F" | python3 -I -c 'import json,sys; print(len({q["node"] for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag-roll-")}))'
}

if version_ge 0.8.0; then
  echo "== the Erlang VM beside each node"
  "$bin/rmqdiag" runtime "${agent_args[@]}" --format json >"$work/runtime.json" 2>/dev/null
  expect_eq "runtime exits with 0" "$?" "0"
  expect_eq "the agents read the flags of the three nodes" "$(json_get "$work/runtime.json" 'sum(1 for n in d["report"]["nodes"] if (n.get("vm") or {}).get("pid", 0) > 0)')" "3"
  expect_eq "the nodes run the RabbitMQ defaults" "$(json_get "$work/runtime.json" 'all(n["vm"]["dist_buffer_kb"] == 128000 and n["vm"]["busy_wait"] == "none" and n["vm"]["bind"] == "db" for n in d["report"]["nodes"]), d["report"].get("same_flags", False)')" "(True, True)"
  expect_eq "and no runtime finding" "$(json_get "$work/runtime.json" '[f["rule_id"] for f in d["findings"] if f["rule_id"] in ("runtime-defaults-lost", "runtime-flags-differ", "runtime-busy-wait")]')" "[]"
  expect_eq "containers on one machine bind their schedulers to the same cores" "$(json_get "$work/runtime.json" '[len(f.get("evidence", [])) for f in d["findings"] if f["rule_id"] == "runtime-binding-shared"]')" "[3]"
  if version_ge 0.8.1; then
    expect_eq "the agents measure every scheduler thread and the CPUs of their node" \
      "$(json_get "$work/runtime.json" 'all(len(n["vm"].get("schedulers", [])) == n["schedulers"] and n["vm"].get("cores") and n["vm"].get("cpu_window_ms", 0) > 0 and n["vm"]["balancing"] == "compaction (the default)" for n in d["report"]["nodes"])')" "True"
  fi
fi

echo "== the plan"
run "$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all --set method=app
expect_eq "the dry run passes: every agent knows the waits and the rebalance" "$RC" "0"
expect_contains "the plan has the wait between the nodes" "$OUT" "rabbitmq-upgrade await_online_quorum_plus_one"
expect_contains "the plan has the rebalance at the end" "$OUT" "rabbitmq-queues rebalance all"
expect_contains "the dry run changed nothing" "$OUT" "the cluster was not changed"
run "$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all --set rebalance=none --set await_quorum=false
expect_eq "both steps can be switched off" "$RC" "0"
if contains "$OUT" "rabbitmq-queues rebalance" || contains "$OUT" "await_online_quorum_plus_one"; then fail "the plan of the cycle without the steps does not mention them"; else pass "the plan of the cycle without the steps does not mention them"; fi
run "$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all --set await_timeout=20m
expect_eq "a wait longer than an action may run is refused" "$RC" "1"
expect_contains "the refusal names the parameter" "$OUT" "await_timeout"

echo "== queues with all their leaders on one node"
# Declared through one node, they all start there: the cycle moves the leaders, the rebalance spreads them.
for i in 1 2 3 4 5 6; do
  api -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' "${urls[0]}/api/queues/%2F/rmqdiag-roll-$i" >/dev/null
done
ready=0
for _ in $(seq 1 40); do
  if [ "$(api "${urls[0]}/api/queues/%2F" | python3 -I -c 'import json,sys; print(sum(1 for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag-roll-") and len(q.get("online") or []) == 3))')" = 6 ]; then ready=1; break; fi
  sleep 1
done
expect_eq "the six queues have a replica online on every node" "$ready" "1"
expect_eq "all their leaders are on one node" "$(leader_nodes)" "1"

echo "== a rolling restart as in the guide"
run "$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all --set method=app --set pause=5s --hold 10s --settle 15s --interval 5s --execute --json "$work/roll.json"
expect_eq "the cycle ends with 0" "$RC" "0"
check "the run is recorded" test -s "$work/roll.json"
expect_eq "the injection step succeeded" "$(json_get "$work/roll.json" '[s["ok"] for s in d["steps"] if s["name"] == "inject"][0]')" "True"
expect_eq "the recovery step succeeded: nothing was left to roll back" "$(json_get "$work/roll.json" '[s["ok"] for s in d["steps"] if s["name"] == "recover"][0]')" "True"
inject_output="$(json_get "$work/roll.json" '[s.get("output", "") for s in d["steps"] if s["name"] == "inject"][0]')"
expect_eq "every node is followed by the wait for quorum+1" "$(grep -c 'quorum+1 online' <<<"$inject_output")" "3"
expect_eq "the nodes go one by one in the order of their names" "$(grep -oE '^rabbit@[^:]+' <<<"$inject_output" | tr '\n' ' ')" "$(grep -oE '^rabbit@[^:]+' <<<"$inject_output" | sort | tr '\n' ' ')"
expect_contains "the rebalance ran on the last node and the output says what it did" "$inject_output" "leaders now"
expect_contains "the leaders before and after the cycle are written down" "$inject_output" "leaders of the replicated queues: before the cycle"
check "every node was seen stopped during the run" test "$(json_get "$work/roll.json" 'all(any(not n["running"] for sm in d["samples"] for n in sm["nodes"] if n["name"] == name) for name in {n["name"] for n in d["before"]["nodes"]})')" = True
check "no finding says that the cycle stopped, failed or could not be rolled back" test "$(json_get "$work/roll.json" 'not any(f["rule_id"].rsplit("/", 1)[-1] in ("quorum-not-restored", "restart-failed", "rebalance-failed", "recover-failed", "node-not-back") for f in d["findings"])')" = True
expect_eq "all three nodes run afterwards" "$(up_nodes)" "3"
check "RabbitMQ calls every node healthy afterwards" whole_cluster
check "the leaders are on more than one node afterwards" test "$(leader_nodes)" -ge 2

echo "== the cycle stops when the queues do not recover"
# The third node dies while the second one is being restarted: the queues stay at their minimum of
# replicas, so the wait after the second node must end the cycle, and the third node is not touched.
mapfile -t names < <(api "${urls[0]}/api/nodes" | python3 -I -c 'import json,sys; print("\n".join(sorted(n["name"] for n in json.load(sys.stdin))))')
second="${names[1]}"
third="${names[2]}"
third_agent=""
for a in "${agents[@]}"; do
  info="$(curl -fsS -H "Authorization: Bearer $RMQDIAG_TOKEN" "$a/v1/info" 2>/dev/null)"
  if contains "$info" "\"node\":\"$third\""; then third_agent="$a"; fi
done
[ -n "$third_agent" ] || { fail "found the agent of $third"; finish; }
"$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all --set method=app --set pause=5s --set await_timeout=15s --hold 10s --settle 15s --interval 5s --execute --json "$work/fail.json" >"$work/fail.log" 2>&1 &
scenario_pid=$!
seen=0
for _ in $(seq 1 120); do
  if grep -qF "rolling-restart: node $second" "$work/fail.log"; then seen=1; break; fi
  sleep 1
done
expect_eq "the cycle reached the second node" "$seen" "1"
code="$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $RMQDIAG_TOKEN" -H 'content-type: application/json' \
  -d '{"params":{"method":"app"},"ttl_seconds":600}' "$third_agent/v1/actions/node-stop")"
expect_eq "the third node was stopped from outside" "$code" "200"
finished=0
for _ in $(seq 1 120); do
  if ! kill -0 "$scenario_pid" 2>/dev/null; then finished=1; break; fi
  sleep 2
done
[ "$finished" = 1 ] || { kill "$scenario_pid" 2>/dev/null; fail "the cycle ended by itself"; }
wait "$scenario_pid"
expect_eq "a cycle that had to stop ends with 1" "$?" "1"
fail_log="$(cat "$work/fail.log")"
expect_contains "the error says that the queues did not regain quorum+1" "$fail_log" "did not regain quorum+1"
expect_eq "the finding for it is critical" "$(json_get "$work/fail.json" '[f["severity"] for f in d["findings"] if f["rule_id"].endswith("/quorum-not-restored")]')" "['critical']"
fail_output="$(json_get "$work/fail.json" '[s.get("output", "") for s in d["steps"] if s["name"] == "inject"][0]')"
if grep -q "^$third:" <<<"$fail_output"; then fail "the third node was not touched"; else pass "the third node was not touched"; fi
expect_contains "the output keeps what rabbitmq-upgrade said" "$fail_output" "await-quorum said"
if contains "$fail_output" "rebalance"; then fail "a cycle that stopped does not rebalance"; else pass "a cycle that stopped does not rebalance"; fi
check "the nodes are back after the rollback" whole_cluster

finish
