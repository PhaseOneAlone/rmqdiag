#!/usr/bin/env bash
# The problems RabbitMQ users report most: each is reproduced on a live broker, has to be found with advice, and has
# to go away once the advice is followed. Started by e2e.sh.
#   tests/problems.sh BIN_DIR
# Needs: RMQ_MGMT_URL, RMQ_AMQP_ADDR, RMQ_USER, RMQ_PASSWORD, RMQ_AGENT_URL, RMQDIAG_TOKEN; the broker has the
# shovel plugin.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: problems.sh BIN_DIR}" && pwd)"
mgmt_url="${RMQ_MGMT_URL:?RMQ_MGMT_URL}"
hostport="${RMQ_AMQP_ADDR:?RMQ_AMQP_ADDR}"
hostport="${hostport#amqp://}"
rmq_user="${RMQ_USER:?RMQ_USER}"
rmq_pass="${RMQ_PASSWORD:?RMQ_PASSWORD}"
agent="${RMQ_AGENT_URL:?RMQ_AGENT_URL}"
: "${RMQDIAG_TOKEN:?RMQDIAG_TOKEN}"
work="$(mktemp -d)"
pids=()

call() { curl -fsS -u "$rmq_user:$rmq_pass" -H 'content-type: application/json' -X "$1" "$mgmt_url/api/$2" ${3:+-d "$3"}; }
put() { call PUT "$1" "$2" >/dev/null || fail "PUT $1"; }
stop_load() {
  for pid in "${pids[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null; done
  pids=()
}
queues=(stuck lost lost.reject autoack nodlx atleast strategy nolimit pinned forever large prio dead src dst)
cleanup() {
  stop_load
  for q in "${queues[@]}"; do call DELETE "queues/%2F/p.$q" >/dev/null 2>&1; done
  for x in dlx typo; do call DELETE "exchanges/%2F/p.$x" >/dev/null 2>&1; done
  for p in strategy nolimit forever; do call DELETE "policies/%2F/p.$p" >/dev/null 2>&1; done
  call DELETE parameters/shovel/%2F/p.shovel >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# load NAME MODE QUEUE OPTIONS...: a client in the background, once it runs.
load() {
  local log="$work/$1.log"
  python3 -I "$here/amqp_load.py" "${hostport%%:*}" "${hostport##*:}" "$rmq_user" "$rmq_pass" "$@" >"$log" 2>&1 &
  pids+=("$!")
  for _ in $(seq 1 100); do
    grep -q ready "$log" && return 0
    sleep 0.1
  done
  fail "client $1 did not start: $(tail -1 "$log")"
}

# found RULE TEXT: a finding of the rule mentions the text.
found() {
  python3 -I - "$work/findings.json" "$1" "$2" <<'PY'
import json, sys
path, rule, text = sys.argv[1:]
hits = [f for f in json.load(open(path)) if f["rule_id"] == rule and text in json.dumps([f["subject"], f.get("evidence")])]
sys.exit(0 if hits else 1)
PY
}

# analyze_until found|gone "RULE TEXT"...: analyzes until every pair is as wanted (at most 4 minutes: by default the broker
# sends stuck dead letters again only after 3), then reports each.
analyze_until() {
  local want="$1" pair ok
  shift
  for _ in $(seq 1 120); do
    "$bin/rmqdiag" analyze --agent "$agent" --format json --html "$work/report.html" >"$work/findings.json" 2>"$work/analyze.err"
    ok=1
    for pair in "$@"; do
      if found "${pair%% *}" "${pair#* }"; then [ "$want" = found ] || ok=0; else [ "$want" = gone ] || ok=0; fi
    done
    [ "$ok" = 1 ] && break
    sleep 2
  done
  for pair in "$@"; do
    if found "${pair%% *}" "${pair#* }"; then
      if [ "$want" = found ]; then pass "found: $pair"; else fail "still there: $pair"; fi
    elif [ "$want" = found ]; then fail "not found: $pair"; else pass "gone after the advice: $pair"; fi
  done
}

broker="$(call GET overview | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["rabbitmq_version"])')"
older_than() { [ "$broker" != "$1" ] && [ "$(printf '%s\n%s\n' "$1" "$broker" | sort -V | head -1)" = "$broker" ]; }

put exchanges/%2F/p.dlx '{"type":"fanout","durable":true}'
queue() { put "queues/%2F/p.$1" "{\"durable\":true,\"arguments\":{$2}}"; }
quorum='"x-queue-type":"quorum"'
queue stuck ''
queue lost '"x-max-length":10'
queue lost.reject ''
queue autoack ''
queue nodlx '"x-dead-letter-exchange":"p.typo"'
queue atleast "$quorum"',"x-delivery-limit":20,"x-overflow":"reject-publish","x-dead-letter-exchange":"p.dlx","x-dead-letter-strategy":"at-least-once"'
queue strategy "$quorum"',"x-delivery-limit":20,"x-dead-letter-exchange":"p.dlx","x-dead-letter-strategy":"at-least-once"'
queue nolimit "$quorum"',"x-delivery-limit":-1'
queue pinned "$quorum"',"x-delivery-limit":20'
queue forever '"x-queue-type":"stream"'
queue large ''
queue prio '"x-max-priority":100'
secret="$(python3 -I -c 'import secrets; print(secrets.token_hex(12))')"
shovel() { put parameters/shovel/%2F/p.shovel "{\"value\":{\"src-uri\":\"amqp://\",\"src-queue\":\"p.src\",\"dest-uri\":\"$1\",\"dest-queue\":\"p.dst\",\"reconnect-delay\":2}}"; }
shovel "amqp://nobody:$secret@127.0.0.1:1"

load p-stuck consume p.stuck --prefetch 10 --answer none --seconds 300
load p-stuck-pub publish p.stuck --count 300 --confirm
load p-full publish p.lost --count 100 --confirm
load p-reject consume p.lost.reject --answer reject --seconds 300
load p-nowait publish p.lost.reject --rate 20 --seconds 300
load p-autoack consume p.autoack --auto-ack --seconds 300
load p-dead consume p.atleast --answer reject --seconds 300
load p-dead-pub publish p.atleast --count 200 --confirm
load p-large publish p.large --count 12 --size 1100000 --confirm
load p-channels channels - --rate 40 --seconds 300
load p-queues queues - --rate 20 --seconds 300
problems=(
  "consumers-stuck p.stuck" "messages-lost rejected by a consumer" "messages-lost p.lost" "consumer-auto-ack p.autoack"
  "publisher-no-confirms p-nowait" "dead-letter-exchange-missing p.nodlx" "dead-letters-stuck p.atleast"
  "dead-letter-strategy p.strategy" "quorum-delivery-limit p.nolimit" "stream-no-retention p.forever"
  "large-messages p.large" "priority-levels p.prio" "shovel-not-running p.shovel" "channel-churn channels opened"
  "queue-churn queues created"
)
if older_than 4.3.0; then
  load p-pinned consume p.pinned --hold 1 --prefetch 500 --seconds 300
  load p-pinned-pub publish p.pinned --count 100000 --size 10
  problems+=("quorum-log-pinned p.pinned" "rabbitmq-unsupported $broker")
fi
analyze_until found "${problems[@]}"

advice="$(python3 -I - "$work/findings.json" <<'PY'
import json, sys
own = ("collection-errors", "metrics-unavailable")
print(sorted({f["rule_id"] for f in json.load(open(sys.argv[1])) if f["rule_id"] not in own and not (f.get("hint") and f.get("docs", "").startswith("https://www.rabbitmq.com/"))}))
PY
)"
expect_eq "every finding says what to do and links the guide" "$advice" "[]"
check "the HTML report lists the steps and links the guide" bash -c "grep -q '<ol><li>' '$work/report.html' && grep -q '<a href=\"https://www.rabbitmq.com/docs/' '$work/report.html'"
check "no password of the shovel in the findings and the report" bash -c "! grep -q '$secret' '$work/findings.json' '$work/report.html'"
expect_contains "the text output lists the steps" "$("$bin/rmqdiag" analyze --agent "$agent" 2>&1)" "      1. "

# Now what the advice says.
policy() { put "policies/%2F/p.$1" "{\"pattern\":\"^p\\\\.$1\$\",\"apply-to\":\"queues\",\"definition\":$2}"; }
stop_load
put exchanges/%2F/p.typo '{"type":"fanout","durable":true}'
queue dead ''
call POST bindings/%2F/e/p.dlx/q/p.dead '{}' >/dev/null
policy strategy '{"overflow":"reject-publish"}'
policy nolimit '{"delivery-limit":20}'
policy forever '{"max-age":"7D","max-length-bytes":20000000000}'
shovel "amqp://"
solved=(
  "consumers-stuck p.stuck" "dead-letter-exchange-missing p.nodlx" "dead-letters-stuck p.atleast" "dead-letter-strategy p.strategy"
  "quorum-delivery-limit p.nolimit" "stream-no-retention p.forever" "shovel-not-running p.shovel" "channel-churn channels opened"
  "queue-churn queues created"
)
if older_than 4.3.0; then
  load p-pinned-ack consume p.pinned --seconds 60
  solved+=("quorum-log-pinned p.pinned")
fi
analyze_until gone "${solved[@]}"
expect_eq "the dead letters arrived in the queue that was bound" "$(call GET queues/%2F/p.dead | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["messages"])')" "200"

finish
