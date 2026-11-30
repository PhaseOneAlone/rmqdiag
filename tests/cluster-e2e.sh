#!/usr/bin/env bash
# The checks that need a cluster. Started by local-docker-cluster.sh inside a container next to the brokers.
#   tests/cluster-e2e.sh BIN_DIR up|down
# up: all nodes run; down: one node (STOPPED_NODE) has been stopped.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: cluster-e2e.sh BIN_DIR up|down}" && pwd)"
phase="${2:?usage: cluster-e2e.sh BIN_DIR up|down}"
read -r -a urls <<<"${RMQ_CLUSTER_MGMT_URLS:?RMQ_CLUSTER_MGMT_URLS}"
rmq_user="${RMQ_USER:?RMQ_USER}"
rmq_pass="${RMQ_PASSWORD:?RMQ_PASSWORD}"
work="$(mktemp -d)"
agent_pids=()
cleanup() {
  for pid in "${agent_pids[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done
  rm -rf "$work"
}
trap cleanup EXIT

version="$("$bin/rmqdiag" version | awk '{print $2}')"
version="${version%-dev}"
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$version" | sort -V | head -1)" = "$1" ]; }
if ! version_ge 0.2.1; then
  skip "cluster checks (from 0.2.1)"
  exit 0
fi

run() {
  OUT="$("$@" 2>&1)"
  RC=$?
}
# run_json: the output only, for a command whose standard output is a JSON document.
run_json() {
  OUT="$("$@" 2>/dev/null)"
  RC=$?
}
free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
api() { curl -fsS -u "$rmq_user:$rmq_pass" "$@"; }

token="$(python3 -I -c 'import secrets; print(secrets.token_hex(12))')"
export RMQDIAG_TOKEN="$token"
hostname_re="^$(python3 -I -c 'import re,socket; print(re.escape(socket.gethostname()))')\$"
agent_args=()
for url in "${urls[@]}"; do
  port="$(free_port)"
  RMQDIAG_MGMT_USER="$rmq_user" RMQDIAG_MGMT_PASSWORD="$rmq_pass" \
    "$bin/rmqdiag-agent" --listen "127.0.0.1:$port" --mgmt-url "$url" --prometheus-url '' --allow-actions --dr-mode --dr-host-pattern "$hostname_re" \
    >"$work/agent-$port.log" 2>&1 &
  agent_pids+=("$!")
  agent_args+=(--agent "http://127.0.0.1:$port")
  for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && break; sleep 0.2; done
done

up_nodes() { api "${urls[0]}/api/nodes" | python3 -I -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if n["running"]))'; }

if [ "$phase" = up ]; then
  echo "== health of a healthy cluster"
  expect_eq "the broker sees three running nodes" "$(up_nodes)" "3"
  run "$bin/rmqdiag" health "${agent_args[@]}"
  expect_eq "health exits with 0" "$RC" "0"
  expect_contains "health sums the nodes up" "$OUT" "Nodes: 3 ok, 0 failed, 0 could not be checked"

  echo "== links between the nodes"
  run_json "$bin/rmqdiag" snapshot "${agent_args[@]}"
  echo "$OUT" >"$work/snap-links.json"
  expect_eq "every node is measured against the two others: six links" "$(json_get "$work/snap-links.json" 'len(d["links"])')" "6"
  check "every link has its connections and none failed" test "$(json_get "$work/snap-links.json" 'all(l["samples"] >= 3 and l.get("failed", 0) == 0 and l["max_ms"] > 0 for l in d["links"])')" = True
  check "the round trip inside the test network is a LAN's" test "$(json_get "$work/snap-links.json" 'all(l["median_ms"] < 20 for l in d["links"])')" = True
  check "each link goes from a node to another node of the cluster" test "$(json_get "$work/snap-links.json" 'all(l["from"] != l["to"] and l["to"].startswith("rabbit@") for l in d["links"])')" = True
  run "$bin/rmqdiag" status "${agent_args[@]}"
  expect_contains "status shows the links" "$OUT" "RTT MIN/MEDIAN/MAX"
  run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
  if contains "$OUT" node-link; then fail "a healthy network has no link findings"; else pass "a healthy network has no link findings"; fi

  echo "== a queue that depends on two nodes"
  api -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum","x-quorum-initial-group-size":2}}' "${urls[0]}/api/queues/%2F/rmqdiag-pair" >/dev/null
  members=""
  for _ in $(seq 1 30); do
    members="$(api "${urls[0]}/api/queues/%2F/rmqdiag-pair" | python3 -I -c 'import json,sys; q = json.load(sys.stdin); print(" ".join(sorted(q.get("online") or [])) if len(q.get("online") or []) == 2 else "")')"
    [ -n "$members" ] && break
    sleep 1
  done
  [ -n "$members" ] || { fail "the quorum queue got two online members"; finish; }
  member_a="${members%% *}"
  member_b="${members##* }"
  outsider="$(api "${urls[0]}/api/nodes" | python3 -I -c 'import json,sys; m = sys.argv[1].split(); print([n["name"] for n in json.load(sys.stdin) if n["name"] not in m][0])' "$members")"

  run_json "$bin/rmqdiag" health "${agent_args[@]}" --format json
  expect_eq "health exits with 3 when a node cannot be stopped safely" "$RC" "3"
  echo "$OUT" >"$work/health.json"
  # quorum_of NODE: the status of the check on the node, and whether it names the queue
  quorum_of() { json_get "$work/health.json" '[(c["status"], any("rmqdiag-pair" in x for x in c.get("details", []))) for n in d if n["node"] == "'"$1"'" for c in n["checks"] if c["id"] == "quorum-critical"][0]'; }
  expect_eq "RabbitMQ says the first member of the queue is critical, and names the queue" "$(quorum_of "$member_a")" "('failed', True)"
  expect_eq "RabbitMQ says the second member of the queue is critical, and names the queue" "$(quorum_of "$member_b")" "('failed', True)"
  expect_eq "the node that holds no replica is safe to stop" "$(quorum_of "$outsider")" "('ok', False)"
  expect_eq "the other checks of a critical node pass" "$(json_get "$work/health.json" 'all(c["status"] in ("ok", "skipped") for n in d for c in n["checks"] if c["id"] != "quorum-critical")')" "True"
  run "$bin/rmqdiag" health "${agent_args[@]}" --node "$member_a"
  expect_eq "--node shows only that node" "$(grep -cE '^rabbit@[^ ]+ · ' <<<"$OUT")" "1"

  echo "== scenarios refuse a node that RabbitMQ says is critical"
  run "$bin/rmqdiag" scenario run node-stop "${agent_args[@]}" --node "$member_a"
  expect_eq "node-stop of a critical node is refused" "$RC" "1"
  expect_contains "the refusal quotes the check of RabbitMQ" "$OUT" "RabbitMQ's own check quorum-critical"
  expect_contains "the refusal names the queue" "$OUT" "rmqdiag-pair"
  expect_contains "the refusal says how to override" "$OUT" "allow_quorum_loss"
  run "$bin/rmqdiag" scenario run node-stop "${agent_args[@]}" --node "$member_a" --set allow_quorum_loss=true
  expect_eq "the override lets the dry run through" "$RC" "0"
  expect_contains "the override is said aloud" "$OUT" "going on because of --set allow_quorum_loss=true"
  run "$bin/rmqdiag" scenario run node-stop "${agent_args[@]}" --node "$outsider"
  expect_eq "node-stop of a node that nothing depends on passes the dry run" "$RC" "0"
  expect_contains "the dry run changed nothing" "$OUT" "the cluster was not changed"
  run "$bin/rmqdiag" scenario run rolling-restart "${agent_args[@]}" --node all
  expect_eq "rolling-restart is refused while a node is critical" "$RC" "1"
  expect_contains "the refusal names a node" "$OUT" "rabbit@"
  run "$bin/rmqdiag" scenario run node-drain-revive "${agent_args[@]}" --node "$member_a"
  expect_eq "a drain keeps every replica and is not refused" "$RC" "0"

  echo "== the queue goes away"
  api -X DELETE "${urls[0]}/api/queues/%2F/rmqdiag-pair" >/dev/null
  run "$bin/rmqdiag" health "${agent_args[@]}"
  expect_eq "with no queue that depends on two nodes the cluster is healthy again" "$RC" "0"
  run "$bin/rmqdiag" scenario run node-stop "${agent_args[@]}" --node "$member_a"
  expect_eq "and node-stop passes the dry run on the former member" "$RC" "0"

  # What the second phase needs: a queue with a replica on every node, so that the two nodes that stay
  # depend on each other once the third is stopped (a quorum queue exists in every RabbitMQ version).
  api -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' "${urls[0]}/api/queues/%2F/rmqdiag-trio" >/dev/null
  all_online=0
  for _ in $(seq 1 30); do
    if [ "$(api "${urls[0]}/api/queues/%2F/rmqdiag-trio" | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin).get("online") or []))')" = 3 ]; then all_online=1; break; fi
    sleep 1
  done
  expect_eq "the queue with a replica on every node has all of them online" "$all_online" "1"
else
  echo "== links with a node down"
  run_json "$bin/rmqdiag" snapshot "${agent_args[@]}"
  echo "$OUT" >"$work/snap-links.json"
  check "a node that is stopped is not measured: its links are not reported as lost" test "$(json_get "$work/snap-links.json" 'all(l["to"] != "'"${STOPPED_NODE:?STOPPED_NODE}"'" or l.get("failed", 0) == 0 for l in d.get("links", []))')" = True
  check "the nodes that run still see each other" test "$(json_get "$work/snap-links.json" 'len([l for l in d.get("links", []) if l["to"] != "'"$STOPPED_NODE"'" and l.get("failed", 0) == 0])')" -ge 2
  run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
  if contains "$OUT" node-link-loss; then fail "a stopped node is not a lost link"; else pass "a stopped node is not a lost link"; fi

  echo "== health with a node down"
  stopped="${STOPPED_NODE:?STOPPED_NODE}"
  run_json "$bin/rmqdiag" health "${agent_args[@]}" --format json
  expect_eq "health exits with 3: the two nodes that run cannot lose another one" "$RC" "3"
  echo "$OUT" >"$work/health.json"
  check "exactly one agent has an error and no checks" test "$(json_get "$work/health.json" 'len([n for n in d if n.get("error") and not n.get("checks")])')" -eq 1
  check "the two nodes that run say that stopping them loses the quorum" test "$(json_get "$work/health.json" 'len([n for n in d if any(c["id"] == "quorum-critical" and c["status"] == "failed" for c in n.get("checks", []))])')" -eq 2
  check "the queue is named among what would lose its quorum" test "$(json_get "$work/health.json" 'any("rmqdiag-trio" in x for n in d for c in n.get("checks", []) for x in c.get("details", []))')" = True
  run "$bin/rmqdiag" health "${agent_args[@]}"
  expect_contains "the text output says that a node could not be asked" "$OUT" "could not ask the node"
  survivor="$(json_get "$work/health.json" '[n["node"] for n in d if n.get("checks")][0]')"
  run "$bin/rmqdiag" scenario run node-stop "${agent_args[@]}" --node "$survivor"
  expect_eq "node-stop of a survivor is refused" "$RC" "1"
fi

finish
