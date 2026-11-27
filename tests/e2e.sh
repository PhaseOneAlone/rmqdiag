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
  [ -n "$container" ] && docker rm -f "$container" >/dev/null 2>&1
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
  curl -fsS -u "$rmq_user:$rmq_pass" -X PUT -H 'content-type: application/json' -d '{"durable":false}' "$mgmt_url/api/queues/%2F/rmqdiag-watch" >/dev/null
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
