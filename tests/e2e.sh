#!/usr/bin/env bash
# End-to-end check of a release against a real RabbitMQ.
#   tests/e2e.sh BIN_DIR
# BIN_DIR holds rmqdiag and rmqdiag-agent (an extracted Linux archive).
#
# The broker is a throw-away container started here (needs docker). To use a broker that already
# runs, set RMQ_EXTERNAL=1 together with RMQ_MGMT_URL, RMQ_AMQP_ADDR, RMQ_USER and RMQ_PASSWORD.
#   RMQ_IMAGE   image for the container (default rabbitmq:4.2-management)
#   SKIP_DR=1   skip the fault-injection checks (they need Linux and stress-ng)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: e2e.sh BIN_DIR}" && pwd)"
RMQ_IMAGE="${RMQ_IMAGE:-rabbitmq:4.2-management}"
work="$(mktemp -d)"
data="$work/data"
mkdir -p "$data"
agent_pids=()
container=""

cleanup() {
  for pid in "${agent_pids[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done
  pkill -x stress-ng 2>/dev/null
  [ -n "$container" ] && docker rm -fv "$container" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

rand() { python3 -I -c 'import secrets; print(secrets.token_hex(12))'; }
free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# run COMMAND...: captures the output in OUT and the exit code in RC.
run() {
  OUT="$("$@" 2>&1)"
  RC=$?
}

# --- the broker -------------------------------------------------------------
if [ "${RMQ_EXTERNAL:-}" = 1 ]; then
  mgmt_url="${RMQ_MGMT_URL:?RMQ_MGMT_URL}"
  amqp_addr="${RMQ_AMQP_ADDR:?RMQ_AMQP_ADDR}"
  prom_url="${RMQ_PROMETHEUS_URL:-$(python3 -I -c 'import sys, urllib.parse as u; p = u.urlparse(sys.argv[1]); print(f"{p.scheme}://{p.hostname}:15692")' "$mgmt_url")}"
  rmq_user="${RMQ_USER:?RMQ_USER}"
  rmq_pass="${RMQ_PASSWORD:?RMQ_PASSWORD}"
else
  command -v docker >/dev/null || { echo "docker is needed (or set RMQ_EXTERNAL=1)" >&2; exit 2; }
  rmq_user="rmqdiag-ci"
  rmq_pass="$(rand)"
  container="rmqdiag-e2e-$$"
  docker run -d --name "$container" -p 127.0.0.1::15672 -p 127.0.0.1::5672 -p 127.0.0.1::15692 \
    -e RABBITMQ_DEFAULT_USER="$rmq_user" -e RABBITMQ_DEFAULT_PASS="$rmq_pass" "$RMQ_IMAGE" >/dev/null || exit 2
  mgmt_url="http://$(docker port "$container" 15672/tcp | head -1)"
  amqp_addr="amqp://$(docker port "$container" 5672/tcp | head -1)"
  prom_url="http://$(docker port "$container" 15692/tcp | head -1)"
fi

api() { curl -fsS -u "$rmq_user:$rmq_pass" "$mgmt_url$1"; }

echo "== waiting for the broker at $mgmt_url"
ready=0
for _ in $(seq 1 90); do
  if api /api/nodes 2>/dev/null | python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)[0]["running"] else 1)' 2>/dev/null; then
    ready=1
    break
  fi
  sleep 2
done
[ "$ready" = 1 ] || { echo "the broker did not become ready" >&2; exit 2; }
echo "RabbitMQ $(api /api/overview | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["rabbitmq_version"])')"

# --- what this release can do ----------------------------------------------------------
# The checks follow the release: a feature is checked from the version that introduced it, so the
# weekly check of an older release does not fail on things it never had.
version="$("$bin/rmqdiag" version | awk '{print $2}')"
version="${version%-dev}"
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$version" | sort -V | head -1)" = "$1" ]; }
echo "release under test: $version"

# --- the agents ---------------------------------------------------------------
token="$(rand)"
export RMQDIAG_TOKEN="$token"
export RMQDIAG_PROBE_USER="$rmq_user" RMQDIAG_PROBE_PASSWORD="$rmq_pass"
host_flag=""
[ "$(uname -s)" = Linux ] || host_flag="--no-host-metrics"

# start_agent NAME FLAGS...: the address ends up in URL_<NAME>.
start_agent() {
  local name="$1" port
  shift
  port="$(free_port)"
  RMQDIAG_MGMT_USER="$rmq_user" RMQDIAG_MGMT_PASSWORD="$rmq_pass" \
    "$bin/rmqdiag-agent" --listen "127.0.0.1:$port" --mgmt-url "$mgmt_url" --data-dir "$data" $host_flag "$@" \
    >"$work/agent-$name.log" 2>&1 &
  agent_pids+=("$!")
  printf -v "URL_$name" '%s' "http://127.0.0.1:$port"
  for _ in $(seq 1 50); do
    curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  echo "agent $name did not start:" >&2
  cat "$work/agent-$name.log" >&2
  exit 2
}

hostname_re="^$(python3 -I -c 'import re,socket,sys; print(re.escape(socket.gethostname()))')\$"
prom_flag=""
version_ge 0.2.0 && prom_flag="--prometheus-url $prom_url"
# shellcheck disable=SC2086
start_agent ro $prom_flag
start_agent act --allow-actions
start_agent wrong --allow-actions --dr-mode --dr-host-pattern '^no-such-host$'
start_agent dr --allow-actions --dr-mode --dr-host-pattern "$hostname_re"
version_ge 0.2.0 && start_agent noprom --prometheus-url http://127.0.0.1:1

# --- the CLI against a read-only agent ----------------------------------------------
echo "== snapshot, status, analyze"
run "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap.json"
expect_eq "snapshot exits with 0" "$RC" "0"
expect_eq "the snapshot has one running node" "$(json_get "$work/snap.json" 'len([n for n in d["nodes"] if n["running"]])')" "1"
node="$(json_get "$work/snap.json" 'd["nodes"][0]["name"]')"
expect_contains "the snapshot names the RabbitMQ version" "$(json_get "$work/snap.json" 'd["cluster"]["rabbitmq_version"]')" "."

run "$bin/rmqdiag" status --agent "$URL_ro"
expect_eq "status exits with 0" "$RC" "0"
expect_contains "status shows the node" "$OUT" "$node"

run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
expect_eq "analyze --format json exits with 0" "$RC" "0"
check "analyze --format json prints valid JSON" python3 -I -c 'import json,sys; json.loads(sys.argv[1])' "$OUT"

run "$bin/rmqdiag" analyze --agent "$URL_ro" --html "$work/report.html"
expect_eq "analyze --html exits with 0" "$RC" "0"
check "the HTML report is one file without scripts" bash -c "grep -q '<html' '$work/report.html' && ! grep -qi '<script' '$work/report.html'"

run "$bin/rmqdiag" analyze --from "$work/snap.json"
expect_eq "analyze --from a saved snapshot works without a cluster" "$RC" "0"
run "$bin/rmqdiag" report --from "$work/snap.json"
expect_eq "report --from a snapshot exits with 0" "$RC" "0"
check "report --from writes an HTML file next to the input" test -s "$work/snap.html"

python3 -I - "$work/snap.json" "$work/down.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["nodes"][0]["running"] = False
json.dump(d, open(sys.argv[2], "w"))
PY
run "$bin/rmqdiag" analyze --from "$work/down.json" --fail-on critical
expect_eq "a stopped node is critical: --fail-on critical exits with 3" "$RC" "3"
run "$bin/rmqdiag" analyze --from "$work/snap.json" --fail-on critical
expect_eq "a healthy broker passes --fail-on critical" "$RC" "0"

echo "== metrics"
if version_ge 0.2.0; then
  # The agent scrapes in the background every 10 seconds: rates appear after the second scrape.
  have_rates=0
  for _ in $(seq 1 30); do
    "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-m.json" >/dev/null 2>&1
    if [ "$(json_get "$work/snap-m.json" 'len([m for m in d.get("metrics", []) if m.get("rates")])')" = 1 ]; then have_rates=1; break; fi
    sleep 2
  done
  expect_eq "the agent reports metrics with rates within a minute" "$have_rates" "1"
  expect_eq "metrics are collected for the node" "$(json_get "$work/snap-m.json" 'len(d["metrics"])')" "1"
  expect_eq "the node of the metrics is the node of the broker" "$(json_get "$work/snap-m.json" 'd["metrics"][0]["node"]')" "$node"
  expect_eq "there is no scrape error" "$(json_get "$work/snap-m.json" 'd["metrics"][0].get("error", "")')" ""
  check "counters carry the message totals" test "$(json_get "$work/snap-m.json" '"messages_received_total" in d["metrics"][0]["counters"]')" = True
  expect_eq "net_ticktime is the default 60 s" "$(json_get "$work/snap-m.json" 'd["metrics"][0]["gauges"]["erlang_net_ticktime_seconds"]')" "60"
  received_before="$(json_get "$work/snap-m.json" 'd["metrics"][0]["counters"]["messages_received_total"]')"
  run "$bin/rmqdiag" status --agent "$URL_ro"
  expect_contains "status shows the metrics" "$OUT" "METRICS"
  run "$bin/rmqdiag" analyze --agent "$URL_noprom" --format json
  expect_contains "a missing metrics plugin is a finding, not an error" "$OUT" "metrics-unavailable"
  expect_eq "a missing metrics plugin does not fail the agent" "$RC" "0"
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
  if contains "$OUT" unroutable-messages; then fail "a healthy broker has no unroutable-message finding"; else pass "a healthy broker has no unroutable-message finding"; fi
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --html "$work/report-m.html"
  check "the HTML report has the metrics table" grep -q "<h2>Metrics" "$work/report-m.html"
else
  skip "metrics (from 0.2.0)"
fi

echo "== watch"
if version_ge 0.2.0; then
  # Traffic through the management API shows in the broker's message counters like any publisher.
  # A transient queue that is not exclusive is a deprecated feature in use; RabbitMQ 4.3 denies it.
  transient=1
  curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"durable":false}' "$mgmt_url/api/queues/%2F/rmqdiag-watch" >/dev/null 2>&1 || {
    transient=0
    curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"durable":true}' "$mgmt_url/api/queues/%2F/rmqdiag-watch" >/dev/null
  }
  (
    for _ in $(seq 1 600); do
      curl -s -o /dev/null -u "$rmq_user:$rmq_pass" -X POST -H 'content-type: application/json' \
        -d '{"properties":{},"routing_key":"rmqdiag-watch","payload":"x","payload_encoding":"string"}' \
        "$mgmt_url/api/exchanges/%2F/amq.default/publish"
      sleep 0.05
    done
  ) &
  traffic_pid=$!
  run "$bin/rmqdiag" watch --agent "$URL_ro" --interval 2s --duration 14s --out "$work/watch.json" --html "$work/watch.html"
  kill "$traffic_pid" 2>/dev/null
  wait "$traffic_pid" 2>/dev/null
  expect_eq "watch exits with 0" "$RC" "0"
  expect_contains "watch prints the samples as they come" "$OUT" "PUBLISHED/S"
  expect_contains "watch says where the recording is" "$OUT" "Recording: $work/watch.json"
  expect_eq "the file is a recording" "$(json_get "$work/watch.json" 'd["kind"]')" "watch"
  check "the recording has the samples of 14 s at 2 s" test "$(json_get "$work/watch.json" 'len(d["samples"])')" -ge 6
  # The agent scrapes every 10 s: the first rates come with its next scrape, and a sample between two scrapes repeats the rate.
  check "the samples after the next scrape of the agent have rates" test "$(json_get "$work/watch.json" 'len([s for s in d["samples"][1:] if s.get("rates")])')" -ge 2
  expect_eq "the first sample has no rates, there is nothing to compare with" "$(json_get "$work/watch.json" '"rates" in d["samples"][0]')" "False"
  check "the published rate is measured" test "$(json_get "$work/watch.json" 'max(s["rates"]["published"] for s in d["samples"] if s.get("rates")) > 0')" = True
  check "the rates of the node are recorded" test "$(json_get "$work/watch.json" 'bool(d["samples"][-1]["nodes"][0].get("rates"))')" = True
  check "the fullest queue is recorded with its backlog" test "$(json_get "$work/watch.json" 'any(q["name"] == "/:rmqdiag-watch" and q["ready"] > 0 for s in d["samples"] for q in s.get("queues", []))')" = True
  check "the recording keeps the last snapshot" test "$(json_get "$work/watch.json" 'len(d["last"]["nodes"])')" -eq 1
  check "the HTML report has the charts" grep -q "Message rate, msg/s" "$work/watch.html"
  check "the HTML report has the summary" grep -q "Over the recording" "$work/watch.html"
  run "$bin/rmqdiag" report --from "$work/watch.json" --html "$work/watch-again.html"
  expect_eq "a recording can be turned into a report later" "$RC" "0"
  check "the report from the file is the same kind of page" grep -q "Over the recording" "$work/watch-again.html"

  run "$bin/rmqdiag" watch --agent "$URL_noprom" --interval 1s --duration 3s --out "$work/watch-noprom.json" --no-html
  expect_eq "watch works without the metrics plugin" "$RC" "0"
  expect_eq "without metrics the samples have no rates" "$(json_get "$work/watch-noprom.json" 'len([s for s in d["samples"] if s.get("rates")])')" "0"
  check "without metrics the gauges are still recorded" test "$(json_get "$work/watch-noprom.json" 'len([s for s in d["samples"] if "messages_ready" in s])')" -ge 3

  run "$bin/rmqdiag" watch --agent "$URL_ro" --interval 100ms
  expect_eq "an interval below 1 s is a usage error" "$RC" "2"
  run "$bin/rmqdiag" watch --agent "$URL_ro" --interval 10s --duration 3s
  expect_eq "a duration shorter than the interval is a usage error" "$RC" "2"
  run "$bin/rmqdiag" watch --agent "$URL_ro" --interval 1s --out "$work/no-such-dir/w.json"
  expect_eq "a destination that cannot be written stops the recording at once" "$RC" "1"

  "$bin/rmqdiag" watch --agent "$URL_ro" --interval 1s --duration 0 --out "$work/watch-int.json" --no-html >"$work/watch-int.out" 2>&1 &
  watch_pid=$!
  sleep 5
  kill -TERM "$watch_pid" 2>/dev/null
  wait "$watch_pid"
  expect_eq "stopping a recording is a normal exit" "$?" "0"
  expect_eq "a stopped recording says so" "$(json_get "$work/watch-int.json" 'd.get("interrupted")')" "True"
  check "a stopped recording keeps what it has" test "$(json_get "$work/watch-int.json" 'len(d["samples"])')" -ge 3
else
  skip "watch (from 0.2.0)"
fi

echo "== api fields: connections, versions, feature flags, memory"
if version_ge 0.2.1; then
  new_rules='connection-heartbeat-off connection-heartbeat-short connection-channels connection-flow erlang-versions rabbitmq-versions feature-flags feature-flags-experimental memory-breakdown queue-redeliveries basic-get consumer-capacity'
  rules_of() { python3 -I -c 'import json,sys; print(" ".join(sorted({f["rule_id"] for f in json.loads(sys.argv[1])})))' "$1"; }
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
  silent=1
  for r in $new_rules; do contains " $(rules_of "$OUT") " " $r " && { silent=0; echo "      unexpected: $r" >&2; }; done
  expect_eq "a quiet broker has none of the new findings" "$silent" "1"

  # What the snapshot carries about the broker itself.
  run "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-f.json"
  expect_eq "the node reports its RabbitMQ version" "$(json_get "$work/snap-f.json" 'd["nodes"][0]["rabbitmq_version"] == d["cluster"]["rabbitmq_version"]')" "True"
  expect_eq "the node reports net_ticktime" "$(json_get "$work/snap-f.json" 'd["nodes"][0]["net_ticktime"]')" "60"
  check "the node has a memory breakdown that adds up" test "$(json_get "$work/snap-f.json" 'd["nodes"][0]["memory_breakdown"]["total"] > 0 and {"binary", "code"} <= set(d["nodes"][0]["memory_breakdown"]["categories"])')" = True
  check "the Erlang version of the node is known (from the node or from its metrics)" test "$(json_get "$work/snap-m.json" 'bool(d["nodes"][0].get("erlang_version") or d["metrics"][0].get("erlang_version"))')" = True
  check "the feature flags are listed, some enabled" test "$(json_get "$work/snap-f.json" 'len(d["feature_flags"]) > 5 and any(f["state"] == "enabled" for f in d["feature_flags"])')" = True
  check "the deprecated features are listed with their phase" test "$(json_get "$work/snap-f.json" 'len(d["deprecated_features"]) >= 3 and all(f["phase"] for f in d["deprecated_features"])')" = True
  if version_ge 0.3.1; then
    check "the node sends the cluster as it sees it" test "$(json_get "$work/snap-f.json" '[(v["node"], v["running"]) for v in d.get("views", [])] == [(d["nodes"][0]["name"], [d["nodes"][0]["name"]])]')" = True
  fi
  run "$bin/rmqdiag" status --agent "$URL_ro"
  expect_contains "status has the versions column" "$OUT" "VERSION"
  expect_contains "status shows the Erlang version" "$OUT" ", Erlang "
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --html "$work/report-f.html"
  check "the report has the versions and the memory table" bash -c "grep -q '<th>Version</th>' '$work/report-f.html' && grep -q 'Memory by category' '$work/report-f.html'"

  # Live connections: no heartbeat and many channels; a heartbeat of 3 s. The management stats
  # lag by a few seconds, so wait until the channels show.
  amqp_hostport="${amqp_addr#amqp://}"
  python3 -I "$here/amqp_idle.py" "${amqp_hostport%%:*}" "${amqp_hostport##*:}" "$rmq_user" "$rmq_pass" e2e-no-heartbeat 0 40 120 >"$work/idle-1.log" 2>&1 &
  idle_a=$!
  python3 -I "$here/amqp_idle.py" "${amqp_hostport%%:*}" "${amqp_hostport##*:}" "$rmq_user" "$rmq_pass" e2e-short-heartbeat 3 1 120 >"$work/idle-2.log" 2>&1 &
  idle_b=$!
  agent_pids+=("$idle_a" "$idle_b")
  seen=0
  for _ in $(seq 1 30); do
    "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-c.json" >/dev/null 2>&1
    if [ "$(json_get "$work/snap-c.json" 'len([c for c in d.get("connections") or [] if c.get("client_connection_name") == "e2e-no-heartbeat" and c["channels"] >= 40])')" = 1 ]; then seen=1; break; fi
    sleep 2
  done
  expect_eq "the test connections and their channels show in the snapshot" "$seen" "1"
  expect_eq "a connection that asked for no heartbeat has heartbeat_s 0" "$(json_get "$work/snap-c.json" '[c["heartbeat_s"] for c in d["connections"] if c.get("client_connection_name") == "e2e-no-heartbeat"][0]')" "0"
  expect_eq "a connection that asked for 3 s has heartbeat_s 3" "$(json_get "$work/snap-c.json" '[c["heartbeat_s"] for c in d["connections"] if c.get("client_connection_name") == "e2e-short-heartbeat"][0]')" "3"
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
  check "no heartbeat is reported" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "connection-heartbeat-off" and "e2e-no-heartbeat" in json.dumps(f) for f in json.loads(sys.argv[1])))' "$OUT")" = True
  check "a short heartbeat is reported" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "connection-heartbeat-short" and "e2e-short-heartbeat" in json.dumps(f) for f in json.loads(sys.argv[1])))' "$OUT")" = True
  check "40 channels on one connection are reported" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "connection-channels" for f in json.loads(sys.argv[1])))' "$OUT")" = True
  kill "$idle_a" "$idle_b" 2>/dev/null
  wait "$idle_a" "$idle_b" 2>/dev/null

  # basic.get in a loop, on a queue whose message keeps coming back: the management API does exactly that.
  curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"durable":true}' "$mgmt_url/api/queues/%2F/rmqdiag-get" >/dev/null
  curl -fsS -u "$rmq_user:$rmq_pass" -X POST -H 'content-type: application/json' \
    -d '{"properties":{},"routing_key":"rmqdiag-get","payload":"x","payload_encoding":"string"}' "$mgmt_url/api/exchanges/%2F/amq.default/publish" >/dev/null
  get_pids=()
  for _ in 1 2 3; do
    (
      while :; do
        curl -s -o /dev/null -u "$rmq_user:$rmq_pass" -X POST -H 'content-type: application/json' \
          -d '{"count":1,"ackmode":"ack_requeue_true","encoding":"auto"}' "$mgmt_url/api/queues/%2F/rmqdiag-get/get"
      done
    ) &
    get_pids+=("$!")
  done
  agent_pids+=("${get_pids[@]}")
  # The rates of the management API are sampled every few seconds and jump between zero and the real value, so
  # each finding is looked for on its own over a minute.
  found_get=0
  found_redelivered=0
  for _ in $(seq 1 40); do
    run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
    python3 -I -c 'import json,sys; sys.exit(0 if any(f["rule_id"] == "basic-get" and f["subject"] == "/:rmqdiag-get" for f in json.loads(sys.argv[1])) else 1)' "$OUT" && found_get=1
    python3 -I -c 'import json,sys; sys.exit(0 if any(f["rule_id"] == "queue-redeliveries" and f["subject"] == "/:rmqdiag-get" for f in json.loads(sys.argv[1])) else 1)' "$OUT" && found_redelivered=1
    [ "$found_get$found_redelivered" = 11 ] && break
    sleep 1.5
  done
  kill "${get_pids[@]}" 2>/dev/null
  wait "${get_pids[@]}" 2>/dev/null
  expect_eq "basic.get in a loop is reported for the queue" "$found_get" "1"
  expect_eq "a message that keeps coming back is reported for the queue" "$found_redelivered" "1"

  # The transient queue of the watch run is a deprecated feature in use; RabbitMQ 3.13 does not detect it.
  rmq_version="$(api /api/overview | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["rabbitmq_version"])')"
  if [ "${rmq_version%%.*}" = 3 ]; then
    skip "deprecated features in use (RabbitMQ 3.13 does not detect them)"
  elif [ "$transient" = 0 ]; then
    skip "deprecated features in use (RabbitMQ $rmq_version denies a transient non-exclusive queue)"
  else
    run "$bin/rmqdiag" analyze --agent "$URL_ro" --format json
    check "a transient non-exclusive queue is a deprecated feature in use" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "deprecated-features" and f["subject"] == "transient_nonexcl_queues" for f in json.loads(sys.argv[1])))' "$OUT")" = True
  fi

  # What a live broker cannot be made to show here (a second node, a flag that is off, memory near the limit)
  # is checked on a saved snapshot: the analysis does not need a cluster.
  python3 -I - "$work/snap-f.json" "$work/patched.json" <<'PY'
import copy, json, sys
d = json.load(open(sys.argv[1]))
n0 = d["nodes"][0]
n0["rabbitmq_version"], n0["erlang_version"] = "4.2.9", "27.3.4"
n0["mem_limit"], n0["mem_used"] = 1000 << 20, 700 << 20
n0["memory_breakdown"] = {"strategy": "rss", "total": 700 << 20, "categories": {"binary": 500 << 20, "code": 50 << 20, "other_system": 40 << 20}}
n1 = copy.deepcopy(n0)
n1["name"], n1["rabbitmq_version"], n1["erlang_version"] = "rabbit@other-node", "4.3.0", "26.2.5"
n1["memory_breakdown"] = None
d["nodes"].append(n1)
d["feature_flags"] = [
    {"name": "rabbitmq_4.2.0", "state": "disabled", "stability": "stable", "desc": "Allows rolling upgrades to 4.2.x"},
    {"name": "some_experiment", "state": "enabled", "stability": "experimental"},
]
d["deprecated_features"] = [{"name": "global_qos", "phase": "permitted_by_default", "state": "permitted", "used": True}]
conn = {"name": "c", "vhost": "/", "user": "app", "peer_host": "10.0.0.5", "peer_port": 5000, "node": n0["name"], "state": "flow",
        "protocol": "AMQP 0-9-1", "channels": 1, "connected_at_ms": 0, "heartbeat_s": 30}
d["connections"] = [dict(conn, name="c%d" % i) for i in range(5)]
d["queues"] = [{"vhost": "/", "name": "slow", "type": "classic", "node": n0["name"], "state": "running", "messages_ready": 2000, "messages": 2000,
                "consumers": 2, "consumer_capacity": 0.2}]
json.dump(d, open(sys.argv[2], "w"))
PY
  run "$bin/rmqdiag" analyze --from "$work/patched.json" --format json --fail-on warning
  expect_eq "a snapshot with warnings fails --fail-on warning" "$RC" "3"
  patched_rules="$(rules_of "$OUT")"
  for r in memory-breakdown erlang-versions rabbitmq-versions feature-flags feature-flags-experimental deprecated-features connection-flow consumer-capacity; do
    expect_contains "the saved snapshot shows $r" " $patched_rules " " $r "
  done
  check "the memory finding names the biggest part" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "memory-breakdown" and "message payloads" in f["detail"] for f in json.loads(sys.argv[1])))' "$OUT")" = True
  check "the version findings catch both Erlang and RabbitMQ" test "$(python3 -I -c 'import json,sys; print(len([f for f in json.loads(sys.argv[1]) if f["rule_id"] in ("erlang-versions", "rabbitmq-versions")]))' "$OUT")" = 2
else
  skip "api fields (from 0.2.1)"
fi

echo "== health checks"
if version_ge 0.2.1; then
  run "$bin/rmqdiag" health --agent "$URL_ro"
  expect_eq "health on a healthy broker exits with 0" "$RC" "0"
  expect_contains "health names the node" "$OUT" "$node"
  expect_contains "health lists the checks by stage" "$OUT" "before stopping the node"
  expect_contains "health sums the nodes up" "$OUT" "Nodes: 1 ok, 0 failed, 0 could not be checked"

  run "$bin/rmqdiag" health --agent "$URL_ro" --format json --port 5672 --cert-days 60
  expect_eq "health --format json exits with 0" "$RC" "0"
  echo "$OUT" >"$work/health.json"
  expect_eq "the JSON has one node, the node of the broker" "$(json_get "$work/health.json" 'len(d) == 1 and d[0]["node"] == "'"$node"'"')" "True"
  check "no check failed or broke" test "$(json_get "$work/health.json" 'all(c["status"] in ("ok", "skipped") for c in d[0]["checks"])')" = True
  check "the quorum check is there and says it is safe" test "$(json_get "$work/health.json" '[c["status"] for c in d[0]["checks"] if c["id"] == "quorum-critical"] == ["ok"]')" = True
  check "the listener of the port asked for is checked" test "$(json_get "$work/health.json" '[c["status"] for c in d[0]["checks"] if c["id"] == "port-5672"] == ["ok"]')" = True
  check "the certificate window is the one asked for" test "$(json_get "$work/health.json" 'any("60 days" in c["title"] for c in d[0]["checks"])')" = True

  run "$bin/rmqdiag" health --agent "$URL_ro" --port 9999
  expect_eq "a port without a listener fails the check: exit code 3" "$RC" "3"
  expect_contains "the failure names the port" "$OUT" "9999"
  expect_contains "the failed check is marked" "$OUT" "FAILED"
  run "$bin/rmqdiag" health --agent "$URL_ro" --node "rabbit@no-such-node"
  expect_eq "an unknown node is a usage error" "$RC" "2"
  run "$bin/rmqdiag" health --agent "$URL_ro" --format yaml
  expect_eq "an unknown format is a usage error" "$RC" "2"
  run "$bin/rmqdiag" health --agent "$URL_noprom"
  expect_eq "the agent without the metrics plugin answers the health checks too" "$RC" "0"

  check "the agent endpoint refuses a request without a token" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' '$URL_ro/v1/healthchecks')\" = 401 ]"
  check "the agent endpoint answers with the token" bash -c "curl -fsS -H 'Authorization: Bearer $token' '$URL_ro/v1/healthchecks' | grep -q '\"checks\"'"
  check "the agent endpoint refuses nonsense" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer $token' '$URL_ro/v1/healthchecks?cert_days=0')\" = 400 ]"
else
  skip "health checks (from 0.2.1)"
fi

echo "== host network, listeners and links"
if version_ge 0.2.1 && [ "$(uname -s)" = Linux ]; then
  run "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-n.json"
  expect_eq "the snapshot is taken" "$RC" "0"
  check "the host has its TCP sockets by state" test "$(json_get "$work/snap-n.json" '"LISTEN" in d["hosts"][0]["tcp"]["states"] and "ESTABLISHED" in d["hosts"][0]["tcp"]["states"]')" = True
  check "the host has the kernel settings of the connections" test "$(json_get "$work/snap-n.json" 'd["hosts"][0]["sysctl"]["net.core.somaxconn"] > 0 and d["hosts"][0]["sysctl"]["net.ipv4.ip_local_port_range.max"] > d["hosts"][0]["sysctl"]["net.ipv4.ip_local_port_range.min"]')" = True
  check "the kernel counters of dropped connections are there" test "$(json_get "$work/snap-n.json" '"listen_overflows" in d["hosts"][0]["tcp"] and d["hosts"][0]["tcp"]["out_segs"] >= 0')" = True
  check "the node reports its AMQP listener with the backlog" test "$(json_get "$work/snap-n.json" '[l["port"] for l in d["nodes"][0]["listeners"] if l["protocol"] == "amqp" and l.get("backlog", 0) > 0] == [5672]')" = True
  check "a single node has no links to measure" test "$(json_get "$work/snap-n.json" 'len(d.get("links") or [])')" -eq 0
  run "$bin/rmqdiag" status --agent "$URL_ro"
  expect_contains "status shows the TCP sockets of the host" "$OUT" "TCP EST/TIME_WAIT/CLOSE_WAIT"
  expect_contains "status has the clock column" "$OUT" "CLOCK"
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --html "$work/report-n.html"
  check "the report has the TCP column" grep -q '<th>TCP</th>' "$work/report-n.html"

  # An agent that is told not to measure links is still a good agent.
  start_agent nolinks --link-interval 0
  run "$bin/rmqdiag" snapshot --agent "$URL_nolinks" -o "$work/snap-nl.json"
  expect_eq "an agent without link measurements gives a snapshot" "$RC" "0"

  # What one broker on one host cannot show is checked on a saved snapshot.
  python3 -I - "$work/snap-n.json" "$work/patched-n.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
h = d["hosts"][0]
h["hostname"] = "patched-host"
h["node"] = d["nodes"][0]["name"]
h["sysctl"].update({"net.core.somaxconn": 128, "net.ipv4.tcp_keepalive_time": 7200})
h["time_sync"] = {"synchronized": False, "max_error_ms": 16000}
h["tcp"].update({"ephemeral_time_wait": 20000, "listen_overflows": 30, "listen_drops": 12, "out_segs": 1000000, "retrans_segs": 60000})
h["tcp"]["states"]["CLOSE_WAIT"] = 4000
node = d["nodes"][0]
node["listeners"] = [{"protocol": "amqp", "port": 5672, "backlog": 128, "keepalive": True}]
a, b, c = node["name"], "rabbit@other-1", "rabbit@other-2"
d["links"] = [
    {"from": a, "to": b, "address": "other-1:25672", "samples": 5, "min_ms": 18, "median_ms": 20, "max_ms": 40, "at": "2026-01-01T00:00:00Z"},
    {"from": a, "to": c, "address": "other-2:25672", "samples": 2, "failed": 2, "error": "connection refused", "min_ms": 0, "median_ms": 0, "max_ms": 0, "at": "2026-01-01T00:00:00Z"},
    {"from": b, "to": a, "address": "x:25672", "samples": 5, "failed": 1, "min_ms": 0.2, "median_ms": 0.3, "max_ms": 0.9, "error": "i/o timeout", "at": "2026-01-01T00:00:00Z"},
]
json.dump(d, open(sys.argv[2], "w"))
PY
  run "$bin/rmqdiag" analyze --from "$work/patched-n.json" --format json --fail-on critical
  expect_eq "a node that cannot be reached is critical: exit code 3" "$RC" "3"
  patched_rules="$(python3 -I -c 'import json,sys; print(" ".join(sorted({f["rule_id"] for f in json.loads(sys.argv[1])})))' "$OUT")"
  for r in host-time-sync host-somaxconn host-listen-queue host-tcp-time-wait host-tcp-close-wait host-tcp-retransmits host-tcp-keepalive node-link-latency node-link-loss; do
    expect_contains "the saved snapshot shows $r" " $patched_rules " " $r "
  done
  check "the unreachable node is a critical finding naming both ends" test "$(python3 -I -c 'import json,sys; print(any(f["rule_id"] == "node-link-loss" and f["severity"] == "critical" and "other-2" in f["subject"] for f in json.loads(sys.argv[1])))' "$OUT")" = True
  run "$bin/rmqdiag" report --from "$work/patched-n.json" --html "$work/patched-n.html"
  check "the report of the snapshot has the links table" grep -q 'Links between the nodes' "$work/patched-n.html"
else
  skip "host network, listeners and links (from 0.2.1, on Linux)"
fi

echo "== applications and the broker, the nodes among themselves"
if version_ge 0.2.1; then
  hostport="${amqp_addr#amqp://}"
  for i in 0 1; do
    python3 -I "$here/amqp_idle.py" "${hostport%%:*}" "${hostport##*:}" "$rmq_user" "$rmq_pass" "e2e-app-$i" 30 2 90 >"$work/app-$i.log" 2>&1 &
    agent_pids+=("$!")
  done
  seen=0
  for _ in $(seq 1 30); do
    "$bin/rmqdiag" apps --agent "$URL_ro" --format json >"$work/apps.json" 2>/dev/null
    if [ "$(json_get "$work/apps.json" 'len([a for a in (d["report"]["apps"] or []) if a["name"] == "e2e-app" and a["connections"] == 2 and a["channels"] >= 4])')" = 1 ]; then seen=1; break; fi
    sleep 2
  done
  expect_eq "two instances of one application are one line, with their channels" "$seen" "1"
  check "the application has its user, its client and the node of its connections" test "$(json_get "$work/apps.json" '[a for a in d["report"]["apps"] if a["name"] == "e2e-app"][0]["user"] == "'"$rmq_user"'" and sum([a for a in d["report"]["apps"] if a["name"] == "e2e-app"][0]["nodes"].values()) == 2')" = True
  check "the exchanges that carried messages are listed (the default one took the publishes of the earlier checks)" test "$(json_get "$work/apps.json" 'any(e["name"] == "" and e["publish_in"] > 0 for e in d["report"]["exchanges"])')" = True
  run "$bin/rmqdiag" apps --agent "$URL_ro"
  expect_eq "apps exits with 0" "$RC" "0"
  expect_contains "apps names the application" "$OUT" "e2e-app"
  expect_contains "apps says what it can and cannot tell about publishers" "$OUT" "does not say which exchange"
  run "$bin/rmqdiag" apps --agent "$URL_ro" --by connection --format json
  echo "$OUT" >"$work/apps-conn.json"
  expect_eq "grouped by connection the instances are told apart" "$(json_get "$work/apps-conn.json" 'sorted(a["name"] for a in d["report"]["apps"] if a["name"].startswith("e2e-app-"))')" "['e2e-app-0', 'e2e-app-1']"
  run "$bin/rmqdiag" apps --agent "$URL_ro" --html "$work/apps.html"
  check "the apps page has the applications and no cluster nodes table" bash -c "grep -q 'Queues and who reads them\|Applications' '$work/apps.html' && ! grep -q '<h2>Cluster nodes' '$work/apps.html'"
  run "$bin/rmqdiag" apps --agent "$URL_ro" --by team
  expect_eq "an unknown grouping is a usage error" "$RC" "2"
  run "$bin/rmqdiag" analyze --agent "$URL_ro" --html "$work/analyze-apps.html"
  check "the general report has the short table of applications" grep -q 'rmqdiag apps' "$work/analyze-apps.html"
  run "$bin/rmqdiag" links --agent "$URL_ro"
  expect_eq "links exits with 0 on a single node" "$RC" "0"
  expect_contains "links lists the nodes" "$OUT" "$node"
  run "$bin/rmqdiag" links --agent "$URL_ro" --format json
  expect_eq "links --format json exits with 0" "$RC" "0"
  kill "${agent_pids[@]: -2}" 2>/dev/null

  # A consumer without a prefetch limit, a partition, a full distribution buffer: what one live node cannot show.
  python3 -I - "$work/snap-f.json" "$work/patched-apps.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
a, b = d["nodes"][0]["name"], "rabbit@other-1"
d["nodes"][0]["partitions"] = [b]
d["nodes"][0]["cluster_links"] = [{"peer": b, "send_bytes": 1, "recv_bytes": 1, "send_rate": 2048, "recv_rate": 1024}]
d["nodes"].append({"name": b, "running": True, "net_ticktime": 60, "mem_limit": 1 << 32})
conn = {"name": "audit-conn", "vhost": "/", "user": "audit", "peer_host": "10.0.0.9", "peer_port": 1, "node": a, "state": "running",
        "protocol": "AMQP 0-9-1", "channels": 1, "connected_at_ms": 0, "client_connection_name": "audit-reader", "heartbeat_s": 30}
d["connections"] = (d.get("connections") or []) + [conn]
d["channels"] = (d.get("channels") or []) + [{"name": "audit-conn (1)", "connection_name": "audit-conn", "vhost": "/", "user": "audit", "node": a, "state": "running", "messages_unacknowledged": 2000, "consumer_count": 1}]
d["consumers"] = (d.get("consumers") or []) + [{"vhost": "/", "queue": "audit.q", "channel_name": "audit-conn (1)", "connection_name": "audit-conn", "ack_required": True, "prefetch_count": 0, "active": True}]
d["queues"] = (d.get("queues") or []) + [{"vhost": "/", "name": "audit.q", "type": "quorum", "node": a, "state": "running", "messages_ready": 9, "messages": 9, "consumers": 1}]
d["links"] = [{"from": a, "to": b, "address": "other-1:25672", "samples": 5, "min_ms": 0.2, "median_ms": 0.3, "max_ms": 0.5, "at": "2026-01-01T00:00:00Z"}]
m = d.get("metrics") or [{"node": a, "scraped_at": "2026-01-01T00:00:00Z", "counters": {"x": 1}}]
m[0]["peers"] = {b: {"state": 2, "send_pend_bytes": 70 << 20, "node_queue_bytes": 80 << 20, "port_queue_bytes": 0, "dist_queue_len": 3}}
d["metrics"] = m
json.dump(d, open(sys.argv[2], "w"))
PY
  run "$bin/rmqdiag" apps --from "$work/patched-apps.json"
  expect_eq "apps reads a saved snapshot" "$RC" "0"
  expect_contains "a consumer that acks without a limit is marked" "$OUT" "! audit-reader"
  expect_contains "and it is a finding" "$OUT" "Consumers without a prefetch limit"
  expect_contains "the queue shows who reads it" "$OUT" "audit-reader x1"
  run "$bin/rmqdiag" links --from "$work/patched-apps.json"
  expect_eq "links reads a saved snapshot" "$RC" "0"
  expect_contains "the matrix shows the partition" "$OUT" "PARTITION"
  expect_contains "the matrix shows the state of the distribution link" "$OUT" "up_pending"
  expect_contains "the data waiting to be sent is a finding" "$OUT" "Data piles up on the way to another node"
  expect_contains "a link that is not up is a finding" "$OUT" "The connection between two nodes is not up"
  run "$bin/rmqdiag" analyze --from "$work/patched-apps.json" --format json
  patched_rules="$(python3 -I -c 'import json,sys; print(" ".join(sorted({f["rule_id"] for f in json.loads(sys.argv[1])})))' "$OUT")"
  for r in consumer-prefetch dist-buffer dist-link-state node-partition; do
    expect_contains "analyze finds $r in the saved snapshot" " $patched_rules " " $r "
  done
  run "$bin/rmqdiag" links --from "$work/patched-apps.json" --html "$work/links.html"
  check "the links page has the matrix and the partition" bash -c "grep -q 'Links between the nodes' '$work/links.html' && grep -q 'partition' '$work/links.html'"
else
  skip "applications and links (from 0.2.1)"
fi

echo "== the route of a message"
if version_ge 0.3.0; then
  # What the tool predicts is compared with where published messages really end up (route_check.py).
  if python3 -I "$here/route_check.py" "$mgmt_url" "$rmq_user" "$rmq_pass" "$bin/rmqdiag" "$URL_ro"; then
    pass "the predicted routes are the real ones (shovel, dead-lettering, alternate exchange, headers, hash, default exchange)"
  else
    fail "the predicted routes are the real ones"
  fi

  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --key order.created
  expect_eq "trace route exits with 0" "$RC" "0"
  expect_contains "the text names where the message enters" "$OUT" 'enters at exchange orders, routing key "order.created"'
  expect_contains "the tree shows the binding that matched" "$OUT" "[binding order.created] queue orders.new"
  expect_contains "the tree follows an exchange-to-exchange binding" "$OUT" "[binding #] exchange audit"
  expect_contains "the text says which queues the message reaches" "$OUT" "The message reaches"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange routing --key nothing --fail-on warning
  expect_eq "an unroutable message is a warning: exit code 3" "$RC" "3"
  expect_contains "the finding says that the message is dropped" "$OUT" "A message is dropped"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange events
  expect_contains "headers that were not given leave the step unknown" "$OUT" "queue events.q ?"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange events --header kind=invoice --header region=eu
  if contains "$OUT" "events.q ?"; then fail "with the headers given the step is decided"; else pass "with the headers given the step is decided"; fi

  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --key order.ttl --html "$work/route.html"
  expect_eq "trace route --html exits with 0" "$RC" "0"
  expect_contains "--html names the page" "$OUT" "HTML report: $work/route.html"
  check "the route page is one file without scripts" bash -c "grep -q '<title>Route of a message</title>' '$work/route.html' && ! grep -qi '<script' '$work/route.html'"
  check "the route page draws the dead-letter hop as a tree" bash -c "grep -q '<ul class=\"tree\">' '$work/route.html' && grep -q 'dead letter: expired' '$work/route.html' && grep -q 'orders.dead' '$work/route.html'"
  "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --key order.ttl --format json >"$work/route.json" 2>/dev/null
  run "$bin/rmqdiag" report --from "$work/route.json" --html "$work/route-again.html"
  expect_eq "report --from takes the JSON of trace route" "$RC" "0"
  check "and draws the same tree" grep -q 'dead letter: expired' "$work/route-again.html"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --key order.ttl --save "$work/topology.json"
  expect_eq "--save exits with 0" "$RC" "0"
  expect_contains "--save says where the topology went" "$OUT" "Topology: $work/topology.json"
  check "the topology is written" test -s "$work/topology.json"
  live="$("$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --key order.ttl 2>/dev/null)"
  offline="$("$bin/rmqdiag" trace route --from "$work/topology.json" --exchange orders --key order.ttl 2>/dev/null)"
  expect_eq "a saved topology gives the same route without a cluster" "$offline" "$live"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange no-such-exchange
  expect_eq "an unknown exchange is an error" "$RC" "1"
  expect_contains "the message names the exchanges that exist" "$OUT" "orders"
  run "$bin/rmqdiag" trace route --agent "$URL_ro"
  expect_eq "no starting point is a usage error" "$RC" "2"
  run "$bin/rmqdiag" trace route --agent "$URL_ro" --exchange orders --queue orders.new
  expect_eq "an exchange and a queue together are a usage error" "$RC" "2"
  check "the agent serves the topology only to a request with the token" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' '$URL_ro/v1/snapshot?scope=topology')\" = 401 ]"
  check "the topology has no password of a shovel or an upstream" bash -c "! curl -fsS -H 'Authorization: Bearer $token' '$URL_ro/v1/snapshot?scope=topology' | grep -q '$rmq_pass'"
else
  skip "the route of a message (from 0.3.0)"
fi

echo "== real messages through the firehose"
if version_ge 0.3.0; then
  # The agents of this run are not on the broker host (no rabbitmqctl there), so the firehose is switched
  # through the management API and the trace uses it as it finds it; the cluster job switches it with the agents.
  run "$bin/rmqdiag" trace live --agent "$URL_act" --probe-addrs "$amqp_addr" --duration 5s
  expect_eq "trace live without --execute exits with 0" "$RC" "0"
  expect_contains "the plan turns the firehose on, on the node" "$OUT" "Turn the firehose of vhost / on, on every node: $node"
  expect_contains "the dry run changes nothing" "$OUT" "nothing was changed"
  run "$bin/rmqdiag" trace live --agent "$URL_ro" --probe-addrs "$amqp_addr" --duration 5s
  expect_eq "an agent without actions cannot switch the firehose" "$RC" "1"
  expect_contains "the refusal names the flag" "$OUT" "--allow-actions"

  api_put() { curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d "$2" "$mgmt_url$1"; }
  api_post() { curl -fsS -u "$rmq_user:$rmq_pass" -X POST -H 'content-type: application/json' -d "$2" "$mgmt_url$1"; }
  api_put /api/vhosts/%2F '{"tracing":true}'
  "$bin/rmqdiag" trace live --agent "$URL_ro" --probe-addrs "$amqp_addr" --duration 8s --execute --html "$work/live.html" >"$work/live.txt" 2>&1 &
  live_pid=$!
  sleep 3
  api_post /api/exchanges/%2F/orders/publish '{"properties":{"message_id":"e2e-1"},"routing_key":"order.created","payload":"one","payload_encoding":"string"}' >/dev/null
  api_post /api/exchanges/%2F/routing/publish '{"properties":{"message_id":"e2e-2"},"routing_key":"nowhere","payload":"two","payload_encoding":"string"}' >/dev/null
  sleep 1
  api_post /api/exchanges/%2F/orders/publish '{"properties":{"message_id":"e2e-3"},"routing_key":"order.ttl","payload":"three","payload_encoding":"string"}' >/dev/null
  sleep 1
  api_post /api/queues/%2F/orders.all/get '{"count":10,"ackmode":"ack_requeue_false","encoding":"auto"}' >/dev/null
  sleep 1
  api_post /api/queues/%2F/orders.dead/get '{"count":10,"ackmode":"ack_requeue_false","encoding":"auto"}' >/dev/null
  wait "$live_pid"
  expect_eq "trace live --execute exits with 0" "$?" "0"
  OUT="$(cat "$work/live.txt")"
  expect_contains "a firehose that is already on is used and left on" "$OUT" "already on: it is used as it is and left on"
  expect_contains "the published message is seen with the queues the broker chose" "$OUT" 'published to orders, key "order.created"'
  expect_contains "the queues are the routed ones" "$OUT" "orders.new, orders.all"
  expect_contains "the shovel that moved it is named" "$OUT" "by shovel ship"
  expect_contains "the delivery from a queue is seen" "$OUT" "delivered from orders.all"
  expect_contains "a message no queue took is seen as dropped" "$OUT" "dropped, no queue took it"
  expect_contains "and is a finding" "$OUT" "Messages were dropped: no queue took them"
  if contains "$OUT" "routes the first publish to"; then fail "the configuration and the broker agree"; else pass "the configuration and the broker agree"; fi
  expect_contains "the history in the headers shows the dead-letter hop the firehose does not copy" "$OUT" "dead-lettered from queue orders.ttl (expired)"
  check "the live page shows the messages, the drop and the dead-letter hop" bash -c "grep -q 'e2e-1' '$work/live.html' && grep -q 'dropped, no queue took it' '$work/live.html' && grep -q 'dead-lettered from queue orders.ttl (expired)' '$work/live.html'"
  check "the live page has no scripts" bash -c "! grep -qi '<script' '$work/live.html'"
  check "the firehose is still on: it was not ours" test "$(api /api/vhosts/%2F | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tracing"])')" = True
  api_put /api/vhosts/%2F '{"tracing":false}'

  echo "== the head of a queue and the past of its messages"
  api_post /api/exchanges/%2F/orders/publish '{"properties":{"message_id":"e2e-4"},"routing_key":"order.ttl","payload":"four","payload_encoding":"string"}' >/dev/null
  sleep 3
  run "$bin/rmqdiag" trace message --agent "$URL_ro" --probe-addrs "$amqp_addr" --queue orders.dead
  expect_eq "trace message without --execute exits with 0" "$RC" "0"
  expect_contains "and reads nothing" "$OUT" "nothing was read"
  run "$bin/rmqdiag" trace message --agent "$URL_ro" --probe-addrs "$amqp_addr" --queue orders.dead --execute --html "$work/message.html"
  expect_eq "trace message --execute exits with 0" "$RC" "0"
  check "the page of the queue head shows the message and its death" bash -c "grep -q 'e2e-4' '$work/message.html' && grep -q 'dead-lettered from queue orders.ttl (expired)' '$work/message.html'"
  expect_contains "the message is found at the head of the queue" "$OUT" "message e2e-4"
  expect_contains "its x-death says where it expired" "$OUT" "dead-lettered from queue orders.ttl (expired), it had come through exchange orders with key order.ttl"
  expect_contains "the queue is said to hold dead letters" "$OUT" "Messages in the queue were dead-lettered"
  # The queue statistics lag by seconds: read the queue again instead.
  run "$bin/rmqdiag" trace message --agent "$URL_ro" --probe-addrs "$amqp_addr" --queue orders.dead --execute --format json
  expect_eq "the message is back at the head of the queue" "$(echo "$OUT" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["messages"][0]["message_id"])')" "e2e-4"
  check "the JSON names the death" test "$(echo "$OUT" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["messages"][0]["history"]["deaths"][0]["reason"])')" = expired
  api_put /api/queues/%2F/e2e.qq '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' >/dev/null
  run "$bin/rmqdiag" trace message --agent "$URL_ro" --probe-addrs "$amqp_addr" --queue e2e.qq --execute
  expect_eq "a quorum queue is not read" "$RC" "1"
  expect_contains "the refusal says why" "$OUT" "delivery limit"
else
  skip "real messages through the firehose and the past of messages (from 0.3.0)"
fi

echo "== probe messages"
if version_ge 0.3.0; then
  run "$bin/rmqdiag" trace probe --agent "$URL_act" --probe-addrs "$amqp_addr" --exchange orders --key order.created
  expect_eq "trace probe without --execute exits with 0" "$RC" "0"
  expect_contains "the plan says who gets the probe" "$OUT" "The configuration routes the probe to"
  expect_contains "the plan names the shovel that moves it on" "$OUT" "orders.new: shovel ship moves it on"
  expect_contains "and nothing is published" "$OUT" "nothing was published"
  run "$bin/rmqdiag" trace probe --agent "$URL_ro" --probe-addrs "$amqp_addr" --exchange orders --key order.created --count 2 --expire 30s --no-firehose --execute
  expect_eq "probes without the firehose exit with 0" "$RC" "0"
  expect_eq "the broker confirms both probes" "$(grep -c 'confirmed by the broker in' <<<"$OUT")" "2"
  run "$bin/rmqdiag" trace probe --agent "$URL_ro" --probe-addrs "$amqp_addr" --exchange routing --key nowhere --no-firehose --execute --fail-on warning
  expect_eq "a probe no queue takes fails --fail-on warning" "$RC" "3"
  expect_contains "the broker returned it" "$OUT" "RETURNED: 312 NO_ROUTE"
  expect_contains "and that is a finding" "$OUT" "The broker returned the probe: no queue takes it"
  # With the firehose, switched through the management API as above.
  curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"tracing":true}' "$mgmt_url/api/vhosts/%2F" >/dev/null
  run "$bin/rmqdiag" trace probe --agent "$URL_ro" --probe-addrs "$amqp_addr" --exchange orders --key order.created --expire 30s --wait 4s --execute --format json --html "$work/probe.html"
  expect_eq "a probe with the firehose exits with 0" "$RC" "0"
  # stderr names the page; the JSON is the rest.
  echo "$OUT" | grep -v '^HTML report: ' >"$work/probe.json"
  check "the probe page shows the confirm and the shovel" bash -c "grep -q '<span class=\"chip ok\">confirmed</span>' '$work/probe.html' && grep -q 'shovel ship' '$work/probe.html'"
  run "$bin/rmqdiag" report --from "$work/probe.json" --html "$work/probe-again.html"
  check "report --from takes the JSON of trace probe" grep -q '<title>Probe messages</title>' "$work/probe-again.html"
  check "the probe was confirmed" test "$(json_get "$work/probe.json" 'd["sends"][0]["confirmed"]')" = True
  check "the firehose saw the queues the broker chose for the probe" test "$(json_get "$work/probe.json" 'sorted(d["messages"][0]["events"][0]["routed_queues"])')" = "['audit.q', 'orders.all', 'orders.new']"
  check "the shovel that moved the probe on is named" test "$(json_get "$work/probe.json" 'any(e.get("by") == "shovel ship" for e in d["messages"][0]["events"])')" = True
  check "the probe carries its marks" test "$(json_get "$work/probe.json" 'd["messages"][0]["events"][0]["headers"]["x-rmqdiag-probe"]')" = 1
  curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"tracing":false}' "$mgmt_url/api/vhosts/%2F" >/dev/null
else
  skip "probe messages (from 0.3.0)"
fi

echo "== federation and shovels"
if version_ge 0.3.0; then
  # route_check.py left a running link (fed.events from the vhost fedup) and the shovel ship.
  run "$bin/rmqdiag" federation --agent "$URL_ro"
  expect_eq "federation on a healthy setup exits with 0" "$RC" "0"
  expect_contains "the running link is listed" "$OUT" "fed.events"
  expect_contains "the shovel is listed with its source" "$OUT" "queue orders.new"
  expect_contains "the queue a downstream drains is listed" "$OUT" "UPSTREAM QUEUES"
  fed_put() { curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d "$2" "$mgmt_url$1" >/dev/null; }
  fed_put /api/parameters/federation-upstream/%2F/broken '{"value":{"uri":"amqp://nobody:wrong@localhost/fedup"}}'
  fed_put /api/exchanges/%2F/fed.broken '{"type":"fanout","durable":true}'
  fed_put /api/policies/%2F/fedb '{"pattern":"^fed\\.broken$","apply-to":"exchanges","priority":5,"definition":{"federation-upstream":"broken"}}'
  fed_put /api/exchanges/%2F/fed.typo '{"type":"fanout","durable":true}'
  fed_put /api/policies/%2F/fedt '{"pattern":"^fed\\.typo$","apply-to":"exchanges","priority":5,"definition":{"federation-upstream":"no-such-upstream"}}'
  for _ in $(seq 1 20); do
    api /api/federation-links | grep -q '"fed.broken"' && break
    sleep 1
  done
  run "$bin/rmqdiag" federation --agent "$URL_ro" --fail-on warning --html "$work/federation.html"
  check "the federation page shows the broken link, the policy without a link and the shovel" bash -c "grep -q 'ACCESS_REFUSED' '$work/federation.html' && grep -q 'fed.typo' '$work/federation.html' && grep -q 'queue orders.new' '$work/federation.html'"
  check "the federation page has no password of the upstream" bash -c "! grep -q 'wrong' '$work/federation.html'"
  expect_eq "a broken link fails --fail-on warning" "$RC" "3"
  expect_contains "the link that is down is a finding" "$OUT" "A federation link is not running — fed.broken ← broken"
  expect_contains "the error of the link is shown" "$OUT" "ACCESS_REFUSED"
  expect_contains "a policy without a link is a finding" "$OUT" "A federation policy applies but there is no link — fed.typo"
  if contains "$OUT" "wrong"; then fail "the password of the upstream URI does not appear"; else pass "the password of the upstream URI does not appear"; fi
  run_json_out="$("$bin/rmqdiag" federation --agent "$URL_ro" --format json 2>/dev/null)"
  check "the JSON lists the link without a link as unlinked" test "$(echo "$run_json_out" | python3 -I -c 'import json,sys; print([u["name"] for u in json.load(sys.stdin)["unlinked"]])')" = "['fed.typo']"
  curl -fsS -u "$rmq_user:$rmq_pass" -X DELETE "$mgmt_url/api/policies/%2F/fedb" >/dev/null
  curl -fsS -u "$rmq_user:$rmq_pass" -X DELETE "$mgmt_url/api/policies/%2F/fedt" >/dev/null
else
  skip "federation and shovels (from 0.3.0)"
fi

echo "== settings of shovels and federation upstreams"
if version_ge 0.9.0; then
  put() { curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d "$2" "$mgmt_url$1" >/dev/null; }
  del() { curl -fsS -u "$rmq_user:$rmq_pass" -X DELETE "$mgmt_url$1" >/dev/null 2>&1; }
  up_pass="$(rand)"
  put /api/queues/%2F/e2e.loose '{"durable":true}'
  put /api/parameters/federation-upstream/%2F/fast "{\"value\":{\"uri\":\"amqp://nobody:$up_pass@localhost/fedup\",\"ack-mode\":\"on-publish\"}}"
  put /api/parameters/shovel/%2F/loose '{"value":{"src-uri":"amqp://","src-queue":"e2e.loose","dest-uri":"amqp://","dest-queue":"e2e.loose.out","ack-mode":"no-ack"}}'
  amqp_hostport="${amqp_addr#amqp://}"
  python3 -I "$here/amqp_idle.py" "${amqp_hostport%%:*}" "${amqp_hostport##*:}" "$rmq_user" "$rmq_pass" e2e-loose 30 1 60 e2e.loose >"$work/loose.log" 2>&1 &
  agent_pids+=("$!")
  shared=0
  for _ in $(seq 1 30); do
    if api /api/queues/%2F/e2e.loose | python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("consumers") == 2 else 1)' 2>/dev/null; then shared=1; break; fi
    sleep 1
  done
  expect_eq "the shovel and a client both consume from the queue" "$shared" "1"
  run "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-params.json"
  expect_eq "snapshot with shovels and upstreams exits with 0" "$RC" "0"
  expect_eq "the snapshot has the ack-mode of the upstream and of the shovel" \
    "$(json_get "$work/snap-params.json" '[u["ack_mode"] for u in d["federation_upstreams"] if u["name"] == "fast"], [x["ack_mode"] for x in d["shovel_definitions"] if x["name"] == "loose"]')" \
    "(['on-publish'], ['no-ack'])"
  check "the snapshot has no password of an upstream" bash -c "! grep -q '$up_pass' '$work/snap-params.json'"
  run_json_out="$("$bin/rmqdiag" analyze --from "$work/snap-params.json" --format json 2>/dev/null)"
  echo "$run_json_out" >"$work/analyze-params.json"
  findings_of() { json_get "$work/analyze-params.json" '[(f["severity"], f["subject"]) for f in d if f["rule_id"] == "'"$1"'"]'; }
  expect_eq "an upstream with on-publish is a warning" "$(findings_of federation-ack-mode)" "[('warning', '/:fast')]"
  expect_eq "a shovel with no-ack is a warning" "$(findings_of shovel-ack-mode)" "[('warning', '/:loose')]"
  expect_eq "a shovel that shares its queue with a client is a note" "$(findings_of shovel-shared-queue)" "[('info', '/:e2e.loose')]"
  del /api/parameters/shovel/%2F/loose
  del /api/parameters/federation-upstream/%2F/fast
  del /api/queues/%2F/e2e.loose
  del /api/queues/%2F/e2e.loose.out
else
  skip "settings of shovels and federation upstreams (from 0.9.0)"
fi

echo "== bench"
if version_ge 0.4.0; then
  bench_queues() { api '/api/queues/%2F?columns=name' | python3 -I -c 'import json,sys; print(len([q for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag-bench-")]))'; }
  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --rates 200,400 --step 5s --warmup 1s
  expect_eq "bench without --execute exits with 0" "$RC" "0"
  expect_contains "the plan shows the steps" "$OUT" "200, 400 msg/s"
  expect_contains "and nothing is sent" "$OUT" "Without --execute nothing is sent."
  expect_eq "the plan declares no queue" "$(bench_queues)" "0"
  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --queues 0
  expect_eq "a bench without queues is a usage error" "$RC" "2"

  "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --rates 200,400 --step 5s --warmup 1s --execute \
    --format json --html "$work/bench.html" >"$work/bench.json" 2>"$work/bench.txt"
  expect_eq "a bench exits with 0" "$?" "0"
  check "the bench prints the steps" grep -q '^STEP ' "$work/bench.txt"
  check "every step passed" grep -q 'Every step passed' "$work/bench.txt"
  check "the JSON is a bench" test "$(json_get "$work/bench.json" 'd["kind"]')" = bench
  expect_eq "the cluster sustained the last rate" "$(json_get "$work/bench.json" 'd["capacity"]')" "400"
  expect_eq "the broker side names the node that led the queue" "$(json_get "$work/bench.json" 'sum(n["bench_leaders"] for n in d["steps"][0]["broker"]["nodes"])')" "1"
  expect_eq "the confirms were measured" "$(json_get "$work/bench.json" 'all(s["confirm_ms"]["p99"] > 0 for s in d["steps"])')" "True"
  expect_eq "the queues of the bench are deleted" "$(bench_queues)" "0"
  check "the bench page is one file without scripts" bash -c "grep -q '<title>Load test</title>' '$work/bench.html' && ! grep -qi '<script' '$work/bench.html'"
  check "the bench page has no password" bash -c "! grep -qF '$rmq_pass' '$work/bench.html' '$work/bench.json' '$work/bench.txt'"
  run "$bin/rmqdiag" report --from "$work/bench.json" --html "$work/bench-again.html"
  check "report --from takes the JSON of a bench" grep -q 'Rate by step' "$work/bench-again.html"

  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --rates 200 --step 5s --warmup 1s --max-p99 1us --expect-rate 200 --execute
  expect_eq "a step above --max-p99 fails, and --expect-rate exits with 3" "$RC" "3"
  expect_contains "the failed step is named" "$OUT" "Step 1 (200 msg/s) failed"
  expect_contains "with a likely limit" "$OUT" "Likely limit:"
  expect_eq "the queues of a failed bench are deleted too" "$(bench_queues)" "0"

  raft() { curl -s -H "Authorization: Bearer $token" "$1/v1/raft?vhost=%2F&queue=e2e.qq"; }
  check "the agent reads the Raft state of a quorum queue" test "$(raft "$URL_ro" | python3 -I -c 'import json,sys; print([q["queue"] for q in json.load(sys.stdin)["queues"]])')" = "['e2e.qq']"
  check "an agent whose metrics endpoint does not answer says so" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer $token' '$URL_noprom/v1/raft?vhost=%2F&queue=e2e.qq')\" = 503 ]"
else
  skip "bench (from 0.4.0)"
fi
if version_ge 0.5.0; then
  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --replicas 3 --type classic
  expect_eq "replicas of a classic queue are a usage error" "$RC" "2"
  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --replicas 1,3 --expect-rate 100
  expect_eq "--expect-rate with several numbers of replicas is a usage error" "$RC" "2"
  run "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --replicas 1,3 --execute
  expect_eq "more replicas than running nodes are refused" "$RC" "1"
  expect_contains "the refusal counts the nodes" "$OUT" "3 replicas need 3 running nodes, the cluster has 1"
  expect_eq "and nothing is declared" "$(bench_queues)" "0"
  "$bin/rmqdiag" bench --agent "$URL_ro" --probe-addrs "$amqp_addr" --replicas 1 --rates 200 --step 5s --warmup 1s --execute --format json >"$work/bench-r1.json" 2>/dev/null
  expect_eq "a bench with one number of replicas is one run" "$(json_get "$work/bench-r1.json" 'd["kind"], d["spec"]["replicas"]')" "('bench', 1)"
  expect_eq "the agent saw the queue with one replica" "$(json_get "$work/bench-r1.json" 'd["steps"][0]["broker"]["replicas"]')" "1"
  expect_eq "its queues are deleted" "$(bench_queues)" "0"
  check "the agent reads the distribution links of its node" test "$(curl -s -H "Authorization: Bearer $token" "$URL_ro/v1/dist" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["node"].startswith("rabbit@"))')" = True
  check "an agent whose metrics endpoint does not answer says so" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer $token' '$URL_noprom/v1/dist')\" = 503 ]"
else
  skip "bench --replicas (from 0.5.0)"
fi

echo "== fault tolerance"
if version_ge 0.6.0; then
  run "$bin/rmqdiag" tolerance --agent "$URL_ro"
  expect_eq "tolerance of one node exits with 0" "$RC" "0"
  expect_contains "it counts the node" "$OUT" "FAULT TOLERANCE: 1 node, 1 running"
  run "$bin/rmqdiag" tolerance --from "$work/snap.json" --without rabbit@nowhere
  expect_eq "a node that is not in the cluster is a usage error" "$RC" "2"
  "$bin/rmqdiag" tolerance --from "$work/snap.json" --format json --html "$work/tolerance.html" >"$work/tolerance.json" 2>/dev/null
  expect_eq "the JSON names its kind, the node and what its loss does" "$(json_get "$work/tolerance.json" 'd["kind"], len(d["nodes"]), len(d["if_one_stops"])')" "('tolerance', 1, 1)"
  khepri="$(json_get "$work/snap.json" 'any(f["name"] == "khepri_db" and f["state"] == "enabled" for f in d.get("feature_flags") or []) or tuple(int(x) for x in d["cluster"]["rabbitmq_version"].split(".")[:2]) >= (4, 3)')"
  if [ "$khepri" = True ]; then store=khepri; want_rc=3; else store=mnesia; want_rc=0; fi
  expect_eq "the metadata store is the one the broker uses" "$(json_get "$work/tolerance.json" 'd["metadata"]["store"]')" "$store"
  run "$bin/rmqdiag" tolerance --from "$work/snap.json" --expect 1
  expect_eq "--expect 1 fails on one node only where the metadata needs a majority" "$RC" "$want_rc"
  check "the page is one file without scripts" bash -c "grep -q 'If one node stops' '$work/tolerance.html' && ! grep -qi '<script' '$work/tolerance.html'"
  run "$bin/rmqdiag" report --from "$work/tolerance.json" --html "$work/tolerance-again.html"
  check "report --from takes the JSON of tolerance" grep -q 'If one node stops' "$work/tolerance-again.html"
else
  skip "tolerance (from 0.6.0)"
fi

echo "== layouts"
if version_ge 0.7.0; then
  expect_eq "one node has no set of nodes to count" "$(json_get "$work/tolerance.json" 'd["if_any_stop"]')" "[]"
  run "$bin/rmqdiag" layout --agent "$URL_ro"
  expect_eq "layout of one node exits with 0" "$RC" "0"
  expect_contains "it starts from the node as it is" "$OUT" "LAYOUTS of the workload of 1 node"
  "$bin/rmqdiag" layout --from "$work/snap.json" --nodes 3,5 --replicas 3 --format json --html "$work/layout.html" >"$work/layout.json" 2>/dev/null
  expect_eq "the JSON names its kind and has the node as it is and two layouts" "$(json_get "$work/layout.json" 'd["kind"], [(l["nodes"], l.get("now", False)) for l in d["layouts"]]')" "('layout', [(1, True), (3, False), (5, False)])"
  expect_eq "the metadata is counted as the broker keeps it" "$(json_get "$work/layout.json" 'd["metadata"]')" "$store"
  expect_eq "--khepri counts it as Khepri" "$("$bin/rmqdiag" layout --from "$work/snap.json" --khepri --format json 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["metadata"])')" "khepri"
  run "$bin/rmqdiag" layout --from "$work/snap.json" --nodes 0
  expect_eq "a number of nodes out of range is a usage error" "$RC" "2"
  check "the page is one file without scripts" bash -c "grep -q 'The most on one node' '$work/layout.html' && ! grep -qi '<script' '$work/layout.html'"
  run "$bin/rmqdiag" report --from "$work/layout.json" --html "$work/layout-again.html"
  check "report --from takes the JSON of layout" grep -q 'The most on one node' "$work/layout-again.html"
else
  skip "layout (from 0.7.0)"
fi

echo "== the Erlang VM and the metadata store"
if version_ge 0.8.0; then
  khepri="$(json_get "$work/snap.json" 'any(f["name"] == "khepri_db" and f["state"] == "enabled" for f in d.get("feature_flags") or []) or tuple(int(x) for x in d["cluster"]["rabbitmq_version"].split(".")[:2]) >= (4, 3)')"
  if [ "$khepri" = True ]; then store=khepri; else store=mnesia; fi
  "$bin/rmqdiag" runtime --agent "$URL_ro" --format json >"$work/runtime.json" 2>/dev/null
  expect_eq "runtime exits with 0" "$?" "0"
  expect_eq "it names the store the broker uses" "$(json_get "$work/runtime.json" 'd["report"]["metadata_store"]')" "$store"
  check "the schedulers come from the metrics" test "$(json_get "$work/runtime.json" '0 < d["report"]["nodes"][0]["schedulers_online"] <= d["report"]["nodes"][0]["schedulers"]')" = True
  expect_eq "an agent in another container sees no Erlang VM" "$(json_get "$work/runtime.json" '"vm" in d["report"]["nodes"][0]')" "False"
  if [ "$store" = khepri ]; then
    check "the Khepri member of the node has a term and applies what it commits" test \
      "$(json_get "$work/runtime.json" 'd["report"]["nodes"][0]["metadata_raft"]["term"] >= 1 and d["report"]["nodes"][0].get("metadata_lag", 0) == 0')" = True
  else
    expect_eq "on Mnesia the idle Khepri is not reported" "$(json_get "$work/runtime.json" '"metadata_raft" in d["report"]["nodes"][0]')" "False"
  fi
  # The flags of a node whose RABBITMQ_SERVER_ERL_ARGS replaced the defaults, under a quota of one CPU.
  python3 -I - "$work/snap.json" "$work/runtime-patched.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
a = d["nodes"][0]["name"]
d["hosts"] = [{"hostname": "h", "node": a, "cpus": 4, "beam": {"pid": 1, "cpu_quota": 1, "cpus_allowed": 4,
    "flags": [{"name": "+S", "value": "4:4"}, {"name": "+sbwt", "value": "medium"}]}}]
d["metrics"] = [{"node": a, "scraped_at": "2026-01-01T00:00:00Z", "counters": {"x": 1},
    "gauges": {"vm_schedulers": 4, "vm_schedulers_online": 4, "vm_logical_processors_available": 4}}]
json.dump(d, open(sys.argv[2], "w"))
PY
  run "$bin/rmqdiag" runtime --from "$work/runtime-patched.json" --html "$work/runtime.html"
  expect_eq "runtime reads a saved snapshot" "$RC" "0"
  expect_contains "it shows the flags of the process" "$OUT" "+S 4:4 +sbwt medium"
  expect_contains "the lost defaults are a finding" "$OUT" "The Erlang VM runs without the RabbitMQ defaults"
  expect_contains "schedulers above the quota are a finding" "$OUT" "More Erlang schedulers than CPUs"
  expect_contains "busy waiting is a finding" "$OUT" "Erlang schedulers spin while idle"
  check "the page has the VM and the store and no scripts" bash -c "grep -q 'Emulator flags' '$work/runtime.html' && grep -q 'Metadata store' '$work/runtime.html' && ! grep -qi '<script' '$work/runtime.html'"
else
  skip "runtime (from 0.8.0)"
fi

echo "== the load by scheduler and CPU"
if version_ge 0.8.1; then
  # The VM compacted its load on the first schedulers, bound to CPUs 0 and 1; CPU 4 is not the node's.
  python3 -I - "$work/snap.json" "$work/runtime-cores.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
a = d["nodes"][0]["name"]
flags = [{"name": n, "value": v} for n, v in [("+P", "1048576"), ("+t", "5000000"), ("+stbt", "db"), ("+zdbbl", "128000"), ("+sbwt", "none"), ("+sbwtdcpu", "none"), ("+sbwtdio", "none")]]
d["hosts"] = [{"hostname": "h", "node": a, "cpus": 5, "cpu_window_ms": 25000,
    "cores": [{"id": i, "busy_pct": b, "softirq_pct": 1} for i, b in enumerate([72, 41, 4, 3, 99])],
    "beam": {"pid": 1, "cpus_allowed": 4, "cpu_set": [0, 1, 2, 3], "flags": flags,
        "schedulers": [{"id": i + 1, "busy_pct": b, "cpu": i} for i, b in enumerate([70, 38, 2, 1])]}}]
json.dump(d, open(sys.argv[2], "w"))
EOF
  run "$bin/rmqdiag" runtime --from "$work/runtime-cores.json" --html "$work/runtime-cores.html"
  expect_eq "runtime reads it" "$RC" "0"
  expect_contains "it shows the busy share of every scheduler" "$OUT" "schedulers  1:70 2:38 3:2 4:1"
  expect_contains "and of the CPUs of the node only" "$OUT" "CPUs        0:72 1:41 2:4 3:3"
  expect_contains "compaction on bound schedulers is a finding" "$OUT" "The CPUs of the node are loaded unevenly"
  expect_contains "it names the cause" "$OUT" "compaction of load"
  run "$bin/rmqdiag" runtime --from "$work/runtime-cores.json" --format json
  expect_eq "the advice spreads the load" "$(printf '%s' "$OUT" | python3 -I -c 'import json,sys; print(["+sub true" in f["hint"] for f in json.load(sys.stdin)["findings"] if f["rule_id"] == "runtime-cores-uneven"])')" "[True]"
  check "the page shows the load" grep -q '1:70 2:38 3:2 4:1' "$work/runtime-cores.html"
else
  skip "the load by scheduler and CPU (from 0.8.1)"
fi

echo "== problems users report"
if version_ge 0.10.0; then
  if RMQ_MGMT_URL="$mgmt_url" RMQ_AMQP_ADDR="$amqp_addr" RMQ_USER="$rmq_user" RMQ_PASSWORD="$rmq_pass" RMQ_AGENT_URL="$URL_ro" \
    bash "$here/problems.sh" "$bin"; then
    pass "the reported problems are found, and following the advice solves them"
  else
    fail "the reported problems are found, and following the advice solves them"
  fi
else
  skip "problems users report (from 0.10.0)"
fi

echo "== authentication"
RMQDIAG_TOKEN="not-the-token" run "$bin/rmqdiag" status --agent "$URL_ro"
expect_eq "a wrong token is refused" "$RC" "1"
expect_contains "the refusal mentions the token" "$OUT" "token"
check "the agent refuses a request without a token" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' '$URL_ro/v1/info')\" = 401 ]"

echo "== scenarios: list and dry run"
run "$bin/rmqdiag" scenario list
expect_eq "scenario list is the documented list" "$(awk 'NR>1{print $1}' <<<"$OUT" | sort | tr '\n' ' ')" "$(sort "$here/expected-scenarios.txt" | tr '\n' ' ')"
run "$bin/rmqdiag" scenario run queue-overflow --agent "$URL_ro" --probe-addrs "$amqp_addr"
expect_eq "a dry run exits with 0" "$RC" "0"
expect_eq "a dry run leaves no probe queue behind" "$(api /api/queues | python3 -I -c 'import json,sys; print(len([q for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag.probe")]))')" "0"

echo "== scenarios: the application probe on a real broker"
run "$bin/rmqdiag" scenario run queue-overflow --agent "$URL_ro" --probe-addrs "$amqp_addr" --set max_length=50 --set rate=100 \
  --hold 6s --settle 6s --interval 2s --execute --json "$work/qo.json" --html "$work/qo.html"
expect_eq "queue-overflow (reject-publish) exits with 0" "$RC" "0"
check "queue-overflow: the broker rejected publishes" test "$(json_get "$work/qo.json" 'd["probe"]["rejected"]')" -gt 0
check "queue-overflow: the finding says so" test "$(json_get "$work/qo.json" 'len([f for f in d["findings"] if f["rule_id"]=="scenario-queue-overflow/publishers-rejected"])')" -eq 1
expect_eq "queue-overflow: every step succeeded" "$(json_get "$work/qo.json" 'all(s["ok"] for s in d["steps"])')" "True"
check "queue-overflow: the HTML report exists" test -s "$work/qo.html"
if version_ge 0.2.0; then
  check "queue-overflow: the samples of the run carry the message rates" test "$(json_get "$work/qo.json" 'len([s for s in d["samples"] if s.get("rates")])')" -ge 1
  check "queue-overflow: the report draws the rates of the broker's counters" grep -q "Message rate, msg/s" "$work/qo.html"
fi
expect_eq "the probe queue is deleted afterwards" "$(api /api/queues | python3 -I -c 'import json,sys; print(len([q for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag.probe")]))')" "0"

run "$bin/rmqdiag" scenario run queue-overflow --agent "$URL_ro" --probe-addrs "$amqp_addr" --set max_length=50 --set rate=100 --set overflow=drop-head \
  --hold 6s --settle 6s --interval 2s --execute --json "$work/qd.json"
expect_eq "queue-overflow (drop-head) exits with 0" "$RC" "0"
check "queue-overflow (drop-head): evicted messages are counted as lost" test "$(json_get "$work/qd.json" 'd["probe"]["lost"]')" -gt 0
check "queue-overflow (drop-head): the finding says so" test "$(json_get "$work/qd.json" 'len([f for f in d["findings"] if f["rule_id"]=="scenario-queue-overflow/messages-dropped"])')" -eq 1

run "$bin/rmqdiag" scenario run slow-consumer --agent "$URL_ro" --probe-addrs "$amqp_addr" --set delay=300ms --set rate=40 \
  --hold 8s --settle 8s --interval 2s --execute --json "$work/sc.json"
expect_eq "slow-consumer exits with 0" "$RC" "0"
check "slow-consumer: the backlog is reported" test "$(json_get "$work/sc.json" 'len([f for f in d["findings"] if f["rule_id"]=="scenario-slow-consumer/backlog-built"])')" -eq 1
check "slow-consumer: the probe measured traffic" test "$(json_get "$work/sc.json" 'd["probe"]["confirmed"]')" -gt 50
expect_eq "slow-consumer: nothing is lost" "$(json_get "$work/sc.json" 'd["probe"]["lost"]')" "0"

if version_ge 0.2.0; then
  "$bin/rmqdiag" snapshot --agent "$URL_ro" -o "$work/snap-after.json" >/dev/null 2>&1
  received_after="$(json_get "$work/snap-after.json" 'd["metrics"][0]["counters"]["messages_received_total"]')"
  check "the published-message counter grew during the probe scenarios" python3 -I -c "import sys; sys.exit(0 if float('$received_after') > float('$received_before') + 100 else 1)"
fi

echo "== fault injection is guarded"
run "$bin/rmqdiag" scenario run cpu-stress --agent "$URL_ro" --node "$node"
expect_eq "a read-only agent refuses a fault scenario" "$RC" "1"
expect_contains "the refusal points at --allow-actions" "$OUT" "allow-actions"
run "$bin/rmqdiag" scenario run cpu-stress --agent "$URL_act" --node "$node"
expect_eq "an agent without --dr-mode refuses a fault scenario" "$RC" "1"
expect_contains "the refusal points at --dr-mode" "$OUT" "dr-mode"
run "$bin/rmqdiag" scenario run cpu-stress --agent "$URL_wrong" --node "$node"
expect_eq "an agent whose host does not match the pattern refuses" "$RC" "1"
expect_contains "the refusal points at the host pattern" "$OUT" "dr-host-pattern"

run "$bin/rmqdiag" dr run --agent "$URL_dr" --rounds 2 --seed 7 --scenarios cpu-stress,disk-stress
first="$OUT"
expect_eq "dr run without --execute exits with 0" "$RC" "0"
expect_contains "dr run prints the seed" "$first" "seed 7"
run "$bin/rmqdiag" dr run --agent "$URL_dr" --rounds 2 --seed 7 --scenarios cpu-stress,disk-stress
expect_eq "the same seed gives the same schedule" "$OUT" "$first"

echo "== fault injection on a real host"
if [ "${SKIP_DR:-}" = 1 ] || [ "$(uname -s)" != Linux ] || ! command -v stress-ng >/dev/null 2>&1; then
  skip "fault injection (needs Linux and stress-ng)"
else
  run "$bin/rmqdiag" scenario run cpu-stress --agent "$URL_dr" --node "$node" --set workers=1 --set load_pct=30 \
    --hold 6s --settle 6s --interval 2s --execute --json "$work/cpu.json"
  expect_eq "cpu-stress exits with 0" "$RC" "0"
  expect_eq "cpu-stress: inject and recover both succeeded" "$(json_get "$work/cpu.json" '[(s["phase"], s["ok"]) for s in d["steps"] if s["phase"] in ("inject","recover")]')" "[('inject', True), ('recover', True)]"
  check "cpu-stress: no stress-ng is left running" bash -c '! pgrep -x stress-ng'
  run "$bin/rmqdiag" dr status --agent "$URL_dr"
  expect_eq "dr status exits with 0" "$RC" "0"
  if contains "$OUT" cpu-stress; then fail "dr status shows no injected faults (got: $OUT)"; else pass "dr status shows no injected faults"; fi

  run "$bin/rmqdiag" scenario run disk-stress --agent "$URL_dr" --node "$node" --set workers=1 --set bytes=64m \
    --hold 6s --settle 4s --interval 2s --execute --json "$work/disk.json"
  expect_eq "disk-stress exits with 0" "$RC" "0"
  check "disk-stress: the test files are removed" bash -c "[ ! -e '$data/rmqdiag-stress' ]"
  check "disk-stress: no stress-ng is left running" bash -c '! pgrep -x stress-ng'

  # The dead-man switch: the CLI is gone, the agent removes the fault itself after the TTL.
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d '{"ttl_seconds":4,"params":{"workers":"1","load_pct":"20"}}' "$URL_dr/v1/actions/cpu-stress")"
  expect_eq "a fault is injected by the API" "$code" "200"
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $token" "$URL_dr/v1/actions/cpu-stress")"
  expect_eq "the same fault cannot be injected twice" "$code" "409"
  check "the fault is listed" bash -c "curl -fsS -H 'Authorization: Bearer $token' '$URL_dr/v1/faults' | grep -q cpu-stress"
  sleep 8
  check "the TTL removed the fault by itself" bash -c "[ \"\$(curl -fsS -H 'Authorization: Bearer $token' '$URL_dr/v1/faults')\" = '[]' ] && ! pgrep -x stress-ng"

  curl -s -o /dev/null -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d '{"ttl_seconds":600,"params":{"workers":"1","load_pct":"20"}}' "$URL_dr/v1/actions/cpu-stress"
  run "$bin/rmqdiag" dr abort --agent "$URL_dr"
  expect_eq "dr abort exits with 0" "$RC" "0"
  check "dr abort removed the fault" bash -c "[ \"\$(curl -fsS -H 'Authorization: Bearer $token' '$URL_dr/v1/faults')\" = '[]' ] && ! pgrep -x stress-ng"
fi

finish
