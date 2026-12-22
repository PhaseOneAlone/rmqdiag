#!/usr/bin/env bash
# The checks that need a cluster. Started by local-docker-cluster.sh inside a container next to the brokers.
#   tests/cluster-e2e.sh BIN_DIR up|down
# up: all nodes run; split: one node (SPLIT_NODE) is cut off from the others by the network;
# down: one node (STOPPED_NODE) has been stopped.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"

bin="$(cd "${1:?usage: cluster-e2e.sh BIN_DIR up|split|down}" && pwd)"
phase="${2:?usage: cluster-e2e.sh BIN_DIR up|split|down}"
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
    "$bin/rmqdiag-agent" --listen "127.0.0.1:$port" --mgmt-url "$url" --prometheus-url "${url%:15672}:15692" --allow-actions --dr-mode --dr-host-pattern "$hostname_re" \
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
  expect_eq "a healthy network has no link findings" "$(python3 -I -c 'import json,sys; print([f["rule_id"] for f in json.loads(sys.argv[1]) if f["rule_id"].startswith("node-link")])' "$OUT")" "[]"

  echo "== the nodes among themselves"
  # A quorum queue replicates to the other nodes: publishing to it puts traffic on the links between them,
  # and the rates of the management API have something to show.
  api -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' "${urls[0]}/api/queues/%2F/rmqdiag-traffic" >/dev/null
  (
    for _ in $(seq 1 200); do
      curl -s -o /dev/null -u "$rmq_user:$rmq_pass" -X POST -H 'content-type: application/json' \
        -d '{"properties":{},"routing_key":"rmqdiag-traffic","payload":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx","payload_encoding":"string"}' \
        "${urls[0]}/api/exchanges/%2F/amq.default/publish"
      sleep 0.05
    done
  ) &
  agent_pids+=("$!")
  sleep 8
  run_json "$bin/rmqdiag" links "${agent_args[@]}" --format json
  echo "$OUT" >"$work/links.json"
  expect_eq "links has a row for every ordered pair of nodes" "$(json_get "$work/links.json" 'len(d["report"]["links"])')" "6"
  check "every pair has its round trip measured" test "$(json_get "$work/links.json" 'all(l.get("rtt") and l["rtt"]["samples"] >= 3 and l["rtt"].get("failed", 0) == 0 for l in d["report"]["links"])')" = True
  check "every pair has exchanged bytes over its cluster link" test "$(json_get "$work/links.json" 'all(l["send_bytes"] > 0 and l["recv_bytes"] > 0 for l in d["report"]["links"])')" = True
  check "the Erlang VM of every node reports its links as up" test "$(json_get "$work/links.json" 'all(l.get("dist") and l["dist"]["state"] == 3 for l in d["report"]["links"])')" = True
  check "no node reports a partition" test "$(json_get "$work/links.json" 'all(not l.get("partition") for l in d["report"]["links"])')" = True
  check "the nodes agree on net_ticktime" test "$(json_get "$work/links.json" 'len({n["net_ticktime"] for n in d["report"]["nodes"]}) == 1')" = True
  expect_eq "a healthy cluster has no finding about its links" "$(json_get "$work/links.json" '[(f["rule_id"], f["subject"]) for f in d["findings"]]')" "[]"
  run "$bin/rmqdiag" links "${agent_args[@]}" --html "$work/links.html"
  check "the page of the links is written" grep -q 'Links between the nodes' "$work/links.html"

  echo "== applications on different nodes"
  i=0
  for url in "${urls[@]:0:2}"; do
    hostport="${url#http://}"
    python3 -I "$here/amqp_idle.py" "${hostport%%:*}" 5672 "$rmq_user" "$rmq_pass" "e2e-svc-$i" 30 2 60 >"$work/svc-$i.log" 2>&1 &
    agent_pids+=("$!")
    i=$((i + 1))
  done
  seen=0
  for _ in $(seq 1 30); do
    run_json "$bin/rmqdiag" apps "${agent_args[@]}" --format json
    echo "$OUT" >"$work/apps.json"
    if [ "$(json_get "$work/apps.json" 'len([a for a in (d["report"]["apps"] or []) if a["name"] == "e2e-svc" and a["connections"] == 2 and len(a["nodes"]) == 2])')" = 1 ]; then seen=1; break; fi
    sleep 2
  done
  expect_eq "one application whose two instances connect to two different nodes" "$seen" "1"
  run "$bin/rmqdiag" apps "${agent_args[@]}"
  expect_contains "the text shows the connections per node" "$OUT" "rmqcl-"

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

  if version_ge 0.6.0; then
    run_json "$bin/rmqdiag" tolerance "${agent_args[@]}" --format json
    expect_eq "tolerance of a healthy cluster exits with 0" "$RC" "0"
    echo "$OUT" >"$work/tolerance.json"
    expect_eq "no node may stop: the queue has two members and needs both" "$(json_get "$work/tolerance.json" 'd["may_stop"], "/:rmqdiag-pair" in d["limits"]')" "(0, True)"
    # stops_of NODE: what stops with the node
    stops_of() { json_get "$work/tolerance.json" '[i["stop"] for i in d["if_one_stops"] if i["nodes"] == ["'"$1"'"]][0]'; }
    expect_eq "a member takes the queue with it" "$(stops_of "$member_a")" "['/:rmqdiag-pair']"
    expect_eq "the node without a replica takes nothing" "$(stops_of "$outsider")" "[]"
    check "the agents read the Raft state of the queue" test "$(json_get "$work/tolerance.json" '(d.get("lag") or {}).get("read", 0)')" -ge 1
    run "$bin/rmqdiag" tolerance "${agent_args[@]}" --without "$member_a,$outsider"
    expect_contains "--without counts the queue among what stops" "$(grep '^Replicated queues that stop:' <<<"$OUT")" "/:rmqdiag-pair"
    run "$bin/rmqdiag" tolerance "${agent_args[@]}" --expect 1
    expect_eq "--expect 1 fails while a queue needs both of its members" "$RC" "3"
  fi

  if version_ge 0.8.0; then
    echo "== the Erlang VM and the metadata store"
    run_json "$bin/rmqdiag" runtime "${agent_args[@]}" --format json
    expect_eq "runtime exits with 0" "$RC" "0"
    echo "$OUT" >"$work/runtime.json"
    check "every node reports its schedulers" test "$(json_get "$work/runtime.json" 'len(d["report"]["nodes"]) == 3 and all(n.get("schedulers_online", 0) >= 1 for n in d["report"]["nodes"])')" = True
    if [ "$(json_get "$work/runtime.json" 'd["report"]["metadata_store"]')" = khepri ]; then
      expect_eq "the three Khepri members share one term" "$(json_get "$work/runtime.json" 'len({n["metadata_raft"]["term"] for n in d["report"]["nodes"]})')" "1"
    fi
    expect_eq "no member of the metadata store is behind" "$(json_get "$work/runtime.json" '[f["subject"] for f in d["findings"] if f["rule_id"] == "metadata-raft-behind"]')" "[]"
  fi

  if version_ge 0.7.0; then
    echo "== any set of nodes, federation and layouts"
    expect_eq "every set of one and of two nodes is counted" "$(json_get "$work/tolerance.json" '[(a["stop"], a["sets"], a["counted"]) for a in d["if_any_stop"]]')" "[(1, 3, True), (2, 3, True)]"
    expect_eq "any two nodes stop the queue of two members" "$(json_get "$work/tolerance.json" 'd["if_any_stop"][1]["sets_with_stop"]')" "3"
    # A federated exchange that takes its messages from another virtual host of the same cluster.
    fed_host="${urls[1]#http://}"
    fed_host="${fed_host%:15672}"
    api -X PUT -H 'content-type: application/json' "${urls[0]}/api/vhosts/rmqdiag-fedup" >/dev/null
    api -X PUT -H 'content-type: application/json' -d '{"configure":".*","write":".*","read":".*"}' "${urls[0]}/api/permissions/rmqdiag-fedup/$rmq_user" >/dev/null
    for vh in %2F rmqdiag-fedup; do
      api -X PUT -H 'content-type: application/json' -d '{"type":"topic","durable":true}' "${urls[0]}/api/exchanges/$vh/rmqdiag-fed.x" >/dev/null
    done
    api -X PUT -H 'content-type: application/json' -d "{\"value\":{\"uri\":\"amqp://$rmq_user:$rmq_pass@$fed_host/rmqdiag-fedup\"}}" \
      "${urls[0]}/api/parameters/federation-upstream/%2F/rmqdiag-self" >/dev/null
    api -X PUT -H 'content-type: application/json' -d '{"pattern":"^rmqdiag-fed\\.","apply-to":"exchanges","definition":{"federation-upstream":"rmqdiag-self"}}' \
      "${urls[0]}/api/policies/%2F/rmqdiag-fed" >/dev/null
    fed_up=0
    for _ in $(seq 1 30); do
      if api "${urls[0]}/api/queues/rmqdiag-fedup" 2>/dev/null | grep -q '"federation: rmqdiag-fed.x'; then fed_up=1; break; fi
      sleep 1
    done
    expect_eq "the federation link declares its upstream queue" "$fed_up" "1"
    run_json "$bin/rmqdiag" tolerance "${agent_args[@]}" --format json
    echo "$OUT" >"$work/tolerance-fed.json"
    expect_eq "one node runs the link and one holds the upstream queue" "$(json_get "$work/tolerance-fed.json" 'sum(i["federation_links"] for i in d["if_one_stops"]), sum(i["upstream_drop_count"] for i in d["if_one_stops"])')" "(1, 1)"
    expect_eq "the classic upstream queue is a finding" "$(json_get "$work/tolerance-fed.json" 'len([f for f in d["findings"] if f["rule_id"] == "federation-upstream-classic"])')" "1"
    want_name="$(json_get "$work/tolerance-fed.json" 'int(d.get("cluster", "") in [n["name"] for n in d["nodes"]])')"
    expect_eq "a cluster named after a node is a finding where it runs federation links" "$(json_get "$work/tolerance-fed.json" 'len([f for f in d["findings"] if f["rule_id"] == "cluster-name-default"])')" "$want_name"
    if version_ge 0.9.0; then
      run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
      echo "$OUT" >"$work/analyze-fed.json"
      expect_eq "the upstream queue without a limit is a note" "$(json_get "$work/analyze-fed.json" '[f["severity"] for f in d if f["rule_id"] == "federation-upstream-unbounded"]')" "['info']"
    fi
    run "$bin/rmqdiag" tolerance "${agent_args[@]}"
    expect_contains "the table counts the links and the upstream queues of each node" "$OUT" "FEDERATION LINKS MOVE"
    run_json "$bin/rmqdiag" layout "${agent_args[@]}" --nodes 3,5 --replicas 3 --format json
    expect_eq "layout of the cluster exits with 0" "$RC" "0"
    echo "$OUT" >"$work/layout.json"
    expect_eq "the cluster as it is and two layouts" "$(json_get "$work/layout.json" '[(l["nodes"], l.get("now", False)) for l in d["layouts"]]')" "[(3, True), (3, False), (5, False)]"
    expect_eq "the workload counts the link and the upstream queue" "$(json_get "$work/layout.json" 'd["workload"]["federation_links"], d["workload"]["upstream_queues_classic"]')" "(1, 1)"
    expect_eq "three replicas on five nodes let any one stop" "$(json_get "$work/layout.json" 'd["layouts"][2]["may_stop"], d["layouts"][2]["copies"]')" "(1, 3)"
    api -X DELETE "${urls[0]}/api/policies/%2F/rmqdiag-fed" >/dev/null
    api -X DELETE "${urls[0]}/api/parameters/federation-upstream/%2F/rmqdiag-self" >/dev/null
    api -X DELETE "${urls[0]}/api/exchanges/%2F/rmqdiag-fed.x" >/dev/null
    api -X DELETE "${urls[0]}/api/vhosts/rmqdiag-fedup" >/dev/null
  fi

  if version_ge 0.9.0; then
    echo "== mirrored queues and net_ticktime"
    broker="$(api "${urls[0]}/api/overview" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["rabbitmq_version"])')"
    if [ "${broker%%.*}" -lt 4 ]; then
      api -X PUT -H 'content-type: application/json' -d '{"pattern":"^rmqdiag-mirrored$","apply-to":"queues","definition":{"ha-mode":"exactly","ha-params":2}}' \
        "${urls[0]}/api/policies/%2F/rmqdiag-ha" >/dev/null
      api -X PUT -H 'content-type: application/json' -d '{"durable":true}' "${urls[0]}/api/queues/%2F/rmqdiag-mirrored" >/dev/null
      mirrored=0
      for _ in $(seq 1 30); do
        if api "${urls[0]}/api/queues/%2F/rmqdiag-mirrored" | python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("slave_nodes") else 1)' 2>/dev/null; then mirrored=1; break; fi
        sleep 1
      done
      expect_eq "the queue gets a mirror" "$mirrored" "1"
      run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
      echo "$OUT" >"$work/analyze-ha.json"
      want="[]"
      if [ "$(json_get "$work/links.json" 'max(n["net_ticktime"] for n in d["report"]["nodes"]) >= 30')" = True ]; then want="['info']"; fi
      expect_eq "mirrored queues fail over after net_ticktime (a note from 30 s)" "$(json_get "$work/analyze-ha.json" '[f["severity"] for f in d if f["rule_id"] == "net-ticktime-failover"]')" "$want"
      api -X DELETE "${urls[0]}/api/queues/%2F/rmqdiag-mirrored" >/dev/null
      api -X DELETE "${urls[0]}/api/policies/%2F/rmqdiag-ha" >/dev/null
    else
      skip "mirrored queues and net_ticktime (RabbitMQ $broker has no mirroring)"
    fi
  fi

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
  if version_ge 0.6.0; then
    run "$bin/rmqdiag" tolerance "${agent_args[@]}" --expect 1
    expect_eq "without the queue any node may stop again" "$RC" "0"
  fi

  if version_ge 0.5.0; then
    echo "== the cost of replicas"
    amqp_addrs=""
    for u in "${urls[@]}"; do h="${u#*://}"; amqp_addrs+="${h%%:*}:5672,"; done
    amqp_addrs="${amqp_addrs%,}"
    bench_queues() { api "${urls[0]}/api/queues/%2F?columns=name" | python3 -I -c 'import json,sys; print(len([q for q in json.load(sys.stdin) if q["name"].startswith("rmqdiag-bench-")]))'; }
    RMQDIAG_PROBE_USER="$rmq_user" RMQDIAG_PROBE_PASSWORD="$rmq_pass" run "$bin/rmqdiag" bench "${agent_args[@]}" --probe-addrs "$amqp_addrs" --replicas 3,5 --execute
    expect_eq "more replicas than running nodes are refused" "$RC" "1"
    expect_contains "the refusal counts the nodes" "$OUT" "5 replicas need 5 running nodes, the cluster has 3"
    RMQDIAG_PROBE_USER="$rmq_user" RMQDIAG_PROBE_PASSWORD="$rmq_pass" "$bin/rmqdiag" bench "${agent_args[@]}" --probe-addrs "$amqp_addrs" \
      --queues 3 --producers 3 --consumers 3 --replicas 1,3 --rates 100,200 --step 8s --warmup 3s --execute --format json --html "$work/replicas.html" \
      >"$work/replicas.json" 2>"$work/replicas.txt"
    expect_eq "a comparison of replicas exits with 0" "$?" "0"
    expect_eq "the JSON is a comparison with one run for each number of replicas" "$(json_get "$work/replicas.json" 'd["kind"], [r["spec"]["replicas"] for r in d["runs"]]')" "('bench-compare', [1, 3])"
    expect_eq "the agents saw the replicas the queues had" "$(json_get "$work/replicas.json" '[k["seen"] for k in d["costs"]]')" "[1, 3]"
    expect_eq "the leaders spread over the nodes" "$(json_get "$work/replicas.json" 'sorted(n["bench_leaders"] for n in d["runs"][1]["steps"][-1]["broker"]["nodes"])')" "[1, 1, 1]"
    expect_eq "with three replicas every node holds a replica of every queue" "$(json_get "$work/replicas.json" 'sorted(n["bench_members"] for n in d["runs"][1]["steps"][-1]["broker"]["nodes"])')" "[3, 3, 3]"
    check "the runs compare at a rate both carried" test "$(json_get "$work/replicas.json" 'd["at_rate"] in (100, 200)')" = True
    check "two more replicas send at least a message more between the nodes per message" test "$(json_get "$work/replicas.json" 'd["costs"][1]["inter_node_bytes_per_msg"] - d["costs"][0].get("inter_node_bytes_per_msg", 0) > 1024')" = True
    check "the text ends with the cost of the replicas" grep -q '^Cost of the replicas against 1' "$work/replicas.txt"
    check "the comparison page is one file without scripts" bash -c "grep -q 'The cost of the replicas' '$work/replicas.html' && ! grep -qi '<script' '$work/replicas.html'"
    expect_eq "the queues of both runs are deleted" "$(bench_queues)" "0"
    dist_ok=1
    for a in "${agent_args[@]}"; do
      [ "$a" = --agent ] && continue
      [ "$(curl -s -H "Authorization: Bearer $RMQDIAG_TOKEN" "$a/v1/dist" | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)["peers"]))')" = 2 ] || dist_ok=0
    done
    expect_eq "every agent reads the links of its node to the two others" "$dist_ok" "1"
    run "$bin/rmqdiag" report --from "$work/replicas.json" --html "$work/replicas-again.html"
    check "report --from takes the JSON of a comparison" grep -q 'Sustained · 1 replica' "$work/replicas-again.html"
  fi

  # What the second phase needs: a queue with a replica on every node, so that the two nodes that stay
  # depend on each other once the third is stopped (a quorum queue exists in every RabbitMQ version).
  api -X PUT -H 'content-type: application/json' -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' "${urls[0]}/api/queues/%2F/rmqdiag-trio" >/dev/null
  all_online=0
  for _ in $(seq 1 30); do
    if [ "$(api "${urls[0]}/api/queues/%2F/rmqdiag-trio" | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin).get("online") or []))')" = 3 ]; then all_online=1; break; fi
    sleep 1
  done
  expect_eq "the queue with a replica on every node has all of them online" "$all_online" "1"
elif [ "$phase" = split ]; then
  echo "== a node cut off from the others by the network"
  cut="${SPLIT_NODE:?SPLIT_NODE}"
  if version_ge 0.3.1; then
    # The nodes notice within net_ticktime (60 s by default).
    found=0
    for _ in $(seq 1 40); do
      run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
      echo "$OUT" >"$work/split.json"
      if [ "$(json_get "$work/split.json" 'len([f for f in d if f["rule_id"] == "node-partition"])')" = 1 ]; then found=1; break; fi
      sleep 3
    done
    expect_eq "the split is one finding" "$found" "1"
    expect_eq "its subject is the side without a majority" "$(json_get "$work/split.json" '[f["subject"] for f in d if f["rule_id"] == "node-partition"][0]')" "$cut"
    expect_eq "the evidence names both sides" "$(json_get "$work/split.json" 'sorted(e["label"] for f in d if f["rule_id"] == "node-partition" for e in f["evidence"])')" "['side with the majority', 'side without a majority']"
    if contains "$OUT" '"node-down"'; then fail "a node cut off by the network is not down"; else pass "a node cut off by the network is not down"; fi
    # The agent of the cut-off node goes first: its broker sees the others stopped, so the view of the cluster comes from the majority.
    reversed=()
    for ((i = ${#agent_args[@]} - 2; i >= 0; i -= 2)); do reversed+=("${agent_args[i]}" "${agent_args[i + 1]}"); done
    run "$bin/rmqdiag" status "${reversed[@]}"
    expect_contains "status shows the node as cut off" "$OUT" "CUT OFF"
    expect_eq "with the agent of the cut-off node first, the two others run" "$(grep -cE '^rabbit@[^ ]+ .*  running  ' <<<"$OUT")" "2"
  else
    skip "a split seen in the views of the nodes (from 0.3.1)"
  fi
else
  echo "== the nodes among themselves with a node down"
  run "$bin/rmqdiag" links "${agent_args[@]}"
  expect_contains "the stopped node is shown as not running" "$OUT" "NOT RUNNING"
  expect_eq "links does not fail because a node is down" "$RC" "0"

  echo "== links with a node down"
  run_json "$bin/rmqdiag" snapshot "${agent_args[@]}"
  echo "$OUT" >"$work/snap-links.json"
  check "a node that is stopped is not measured: its links are not reported as lost" test "$(json_get "$work/snap-links.json" 'all(l["to"] != "'"${STOPPED_NODE:?STOPPED_NODE}"'" or l.get("failed", 0) == 0 for l in d.get("links", []))')" = True
  check "the nodes that run still see each other" test "$(json_get "$work/snap-links.json" 'len([l for l in d.get("links", []) if l["to"] != "'"$STOPPED_NODE"'" and l.get("failed", 0) == 0])')" -ge 2
  run_json "$bin/rmqdiag" analyze "${agent_args[@]}" --format json
  if contains "$OUT" node-link-loss; then fail "a stopped node is not a lost link"; else pass "a stopped node is not a lost link"; fi
  if version_ge 0.3.1; then
    if contains "$OUT" node-partition; then fail "a stopped node is not a partition"; else pass "a stopped node is not a partition"; fi
  fi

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

  if version_ge 0.6.0; then
    echo "== fault tolerance with a node down"
    run_json "$bin/rmqdiag" tolerance "${agent_args[@]}" --format json
    expect_eq "tolerance does not fail because a node is down" "$RC" "0"
    echo "$OUT" >"$work/tolerance-down.json"
    expect_eq "the queue keeps two of its three members and may lose none" "$(json_get "$work/tolerance-down.json" '[(len(q["up"]), len(q["members"]), q["may_stop"]) for q in d["queues"] if q["name"] == "rmqdiag-trio"][0]')" "(2, 3, 0)"
    expect_eq "the stopped node is said to be stopped" "$(json_get "$work/tolerance-down.json" '[i.get("already_stopped", False) for i in d["if_one_stops"] if i["nodes"] == ["'"$stopped"'"]][0]')" "True"
    expect_eq "a survivor takes the queue with it" "$(json_get "$work/tolerance-down.json" '"/:rmqdiag-trio" in [i["stop"] for i in d["if_one_stops"] if i["nodes"] == ["'"$survivor"'"]][0]')" "True"
    expect_eq "the finding says the queue has no margin" "$(json_get "$work/tolerance-down.json" 'len([f for f in d["findings"] if f["rule_id"] == "queue-no-margin"])')" "1"
    want_meta=0
    [ "$(json_get "$work/tolerance-down.json" 'd["metadata"]["store"]')" = khepri ] && want_meta=1
    expect_eq "the metadata has no margin where it is in Khepri" "$(json_get "$work/tolerance-down.json" 'len([f for f in d["findings"] if f["rule_id"] == "metadata-majority"])')" "$want_meta"
  fi
fi

finish
