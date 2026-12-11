#!/usr/bin/env bash
# The firehose on a real cluster: the agents inside the broker containers switch it on and off on every node,
# and a message published on one node and taken on another is seen on both. Started by local-docker-cluster.sh.
#   tests/cluster-trace.sh BIN_DIR
# Needs: RMQ_CLUSTER_MGMT_URLS, RMQ_USER, RMQ_PASSWORD, RMQ_AGENT_URLS, RMQDIAG_TOKEN.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: cluster-trace.sh BIN_DIR}" && pwd)"
read -r -a urls <<<"${RMQ_CLUSTER_MGMT_URLS:?RMQ_CLUSTER_MGMT_URLS}"
read -r -a agents <<<"${RMQ_AGENT_URLS:?RMQ_AGENT_URLS}"
rmq_user="${RMQ_USER:?RMQ_USER}"
rmq_pass="${RMQ_PASSWORD:?RMQ_PASSWORD}"
: "${RMQDIAG_TOKEN:?RMQDIAG_TOKEN}"
export RMQDIAG_PROBE_USER="$rmq_user" RMQDIAG_PROBE_PASSWORD="$rmq_pass"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

version="$("$bin/rmqdiag" version | awk '{print $2}')"
version="${version%-dev}"
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$version" | sort -V | head -1)" = "$1" ]; }
if ! version_ge 0.3.0; then
  skip "the firehose on a cluster (from 0.3.0)"
  exit 0
fi

agent_args=()
for a in "${agents[@]}"; do agent_args+=(--agent "$a"); done
# api URL PATH [curl args]: the management API of one node.
api() { local base="$1" path="$2"; shift 2; curl -fsS -u "$rmq_user:$rmq_pass" "$@" "$base$path"; }
node_of() { api "$1" /api/overview | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["node"])'; }
tracing() { api "${urls[0]}" /api/vhosts/%2F | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tracing"])'; }

echo "== the firehose on every node"
api "${urls[0]}" /api/exchanges/%2F/trace.x -X PUT -H 'content-type: application/json' -d '{"type":"topic","durable":true}' >/dev/null
api "${urls[0]}" /api/queues/%2F/trace.q -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' >/dev/null
api "${urls[0]}" /api/bindings/%2F/e/trace.x/q/trace.q -X POST -H 'content-type: application/json' -d '{"routing_key":"t.#"}' >/dev/null
publisher="$(node_of "${urls[0]}")"
taker="$(node_of "${urls[2]}")"
probe_host="${urls[1]#http://}"
probe_host="${probe_host%%:*}"

expect_eq "the firehose is off before the trace" "$(tracing)" "False"
"$bin/rmqdiag" trace live "${agent_args[@]}" --probe-addrs "$probe_host:5672" --duration 10s --execute --format json >"$work/live.json" 2>"$work/live.err" &
pid=$!
on=0
for _ in $(seq 1 30); do
  if grep -q "is on, on 3 node" "$work/live.err"; then on=1; break; fi
  sleep 0.5
done
expect_eq "the agents turned the firehose on, on the three nodes" "$on" "1"
expect_eq "the broker says the vhost traces" "$(tracing)" "True"
# Published through the first node, taken through the third: two nodes make the copies.
api "${urls[0]}" /api/exchanges/%2F/trace.x/publish -X POST -H 'content-type: application/json' \
  -d '{"properties":{"message_id":"cluster-1"},"routing_key":"t.one","payload":"c1","payload_encoding":"string"}' >/dev/null
sleep 1
api "${urls[2]}" /api/queues/%2F/trace.q/get -X POST -H 'content-type: application/json' -d '{"count":5,"ackmode":"ack_requeue_false","encoding":"auto"}' >/dev/null
wait "$pid"
expect_eq "trace live exits with 0" "$?" "0"
check "the firehose is off again" test "$(tracing)" = False
check "the output is a trace" test -s "$work/live.json"
msg() { json_get "$work/live.json" "[m for m in d['messages'] if m['key'] == 'cluster-1'][0]$1"; }
expect_eq "the message is published on the node it was sent to" "$(msg "['events'][0]['node']")" "$publisher"
expect_eq "it went to its queue" "$(msg "['events'][0]['routed_queues']")" "['trace.q']"
expect_eq "it is delivered on the node it was taken from" "$(json_get "$work/live.json" '[e["node"] for m in d["messages"] if m["key"] == "cluster-1" for e in m["events"] if e["kind"] == "deliver"][0]')" "$taker"
expect_eq "nothing is left waiting" "$(msg "['waiting']")" "[]"
echo "== a probe followed through every node"
"$bin/rmqdiag" trace probe "${agent_args[@]}" --probe-addrs "$probe_host:5672" --exchange trace.x --key t.probe --expire 30s --wait 4s --execute --format json >"$work/probe.json" 2>"$work/probe.err"
expect_eq "trace probe exits with 0" "$?" "0"
expect_eq "the agents turned the firehose on and off again" "$(grep -c 'is on, on 3 node\|is off again' "$work/probe.err")" "2"
check "the firehose is off after the probe" test "$(tracing)" = False
expect_eq "the broker confirmed the probe" "$(json_get "$work/probe.json" 'd["sends"][0]["confirmed"]')" "True"
expect_eq "the probe went to its queue" "$(json_get "$work/probe.json" 'd["messages"][0]["events"][0]["routed_queues"]')" "['trace.q']"

run_out="$("$bin/rmqdiag" dr status "${agent_args[@]}" 2>&1)"
if contains "$run_out" "trace-on"; then fail "no agent keeps the firehose on record"; else pass "no agent keeps the firehose on record"; fi

finish
