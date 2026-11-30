#!/usr/bin/env python3
"""The route of a message, against a real broker: what `rmqdiag trace route` predicts is compared with where
a published message really ends up. Standard library only.

    route_check.py MGMT_URL USER PASSWORD RMQDIAG_BIN AGENT_URL

Builds a small broker through the management API (topic, direct, headers, fanout, hash and default exchanges,
an alternate exchange, a queue with a TTL and a dead-letter exchange, a shovel, a federated exchange), publishes one
message per case, waits, takes every message out of every queue and checks that
  - every queue that got the message is on the predicted route,
  - for the cases the configuration decides, the route and the queues that hold the message are the same,
  - "unroutable" is predicted exactly when the broker says the message was not routed.
Prints one line per check: "ok    ..." or "FAIL  ...". Exit code 1 if something failed.
"""
import base64
import json
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

MGMT, USER, PASSWORD, CLI, AGENT = sys.argv[1:6]
AUTH = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
failed = 0


def report(ok, text, detail=""):
    global failed
    if ok:
        print(f"ok    {text}")
    else:
        failed += 1
        print(f"FAIL  {text}", file=sys.stderr)
        if detail:
            print(f"      {detail}", file=sys.stderr)


def call(method, path, body=None, tolerate=False):
    req = urllib.request.Request(MGMT + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": AUTH, "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            text = r.read().decode()
            return json.loads(text) if text else None
    except urllib.error.HTTPError as e:
        if tolerate:
            return {"_error": e.code, "_body": e.read().decode()[:200]}
        raise


def put(path, body):
    res = call("PUT", path, body, tolerate=True)
    return not (isinstance(res, dict) and "_error" in res)


def trace(*args, fmt="json"):
    cmd = [CLI, "trace", "route", "--agent", AGENT, "--format", fmt] + list(args)
    out = subprocess.run(cmd, capture_output=True, text=True)
    return out.returncode, out.stdout, out.stderr


V = "%2F"
exchanges = [("orders", "topic", {"alternate-exchange": "unrouted"}), ("orders.dlx", "fanout", {}), ("audit", "fanout", {}),
             ("routing", "direct", {}), ("events", "headers", {}), ("unrouted", "fanout", {}),
             ("orders2", "topic", {"alternate-exchange": "unrouted"})]
for name, typ, args in exchanges:
    put(f"/api/exchanges/{V}/{name}", {"type": typ, "durable": True, "arguments": args})
have_hash = put(f"/api/exchanges/{V}/hash", {"type": "x-consistent-hash", "durable": True, "arguments": {}})
for name, args in [("orders.new", {}), ("orders.all", {}), ("orders.dead", {}), ("audit.q", {}), ("unrouted.q", {}), ("events.q", {}),
                   ("orders.ttl", {"x-message-ttl": 1000, "x-dead-letter-exchange": "orders.dlx"}),
                   ("orders.plain", {"x-message-ttl": 60000}), ("orders2.q", {}), ("hash.1", {}), ("hash.2", {})]:
    put(f"/api/queues/{V}/{name}", {"durable": True, "arguments": args})


def bind(src, dst, kind, key, args=None):
    call("POST", f"/api/bindings/{V}/e/{src}/{kind}/{dst}", {"routing_key": key, "arguments": args or {}})


bind("orders", "orders.new", "q", "order.created")
bind("orders", "orders.all", "q", "order.#")
bind("orders", "orders.ttl", "q", "order.ttl")
bind("orders", "orders.plain", "q", "order.plain")
bind("orders", "audit", "e", "#")
bind("orders.dlx", "orders.dead", "q", "")
bind("audit", "audit.q", "q", "")
bind("unrouted", "unrouted.q", "q", "")
bind("routing", "orders.new", "q", "go")
bind("events", "events.q", "q", "", {"x-match": "all", "kind": "invoice", "region": "eu"})
bind("orders2", "orders2.q", "q", "a.b")
if have_hash:
    bind("hash", "hash.1", "q", "10")
    bind("hash", "hash.2", "q", "10")
src = "amqp://" + urllib.parse.quote(USER) + ":" + urllib.parse.quote(PASSWORD) + "@" + urllib.parse.urlparse(MGMT).hostname
have_shovel = put(f"/api/parameters/shovel/{V}/ship", {"value": {
    "src-protocol": "amqp091", "src-uri": src, "src-queue": "orders.new",
    "dest-protocol": "amqp091", "dest-uri": src, "dest-exchange": "audit", "dest-exchange-key": "shipped"}})
# A federated exchange: the upstream is another vhost of the same broker.
have_fed = False
if put("/api/vhosts/fedup", {}):
    call("PUT", f"/api/permissions/fedup/{urllib.parse.quote(USER)}", {"configure": ".*", "write": ".*", "read": ".*"})
    have_fed = put(f"/api/parameters/federation-upstream/{V}/up1", {"value": {"uri": src + "/fedup", "ack-mode": "on-confirm"}})
    if have_fed:
        put(f"/api/exchanges/{V}/fed.events", {"type": "fanout", "durable": True, "arguments": {}})
        put(f"/api/exchanges/fedup/fed.events", {"type": "fanout", "durable": True, "arguments": {}})
        put(f"/api/queues/{V}/fed.q", {"durable": True, "arguments": {}})
        bind("fed.events", "fed.q", "q", "")
        have_fed = put(f"/api/policies/{V}/fed", {"pattern": "^fed\\.", "apply-to": "exchanges", "definition": {"federation-upstream-set": "all"}})

if have_shovel:
    for _ in range(40):
        shovels = call("GET", "/api/shovels", tolerate=True)
        if isinstance(shovels, list) and any(s["name"] == "ship" and s["state"] == "running" for s in shovels):
            break
        time.sleep(1)
if have_fed:
    for _ in range(40):
        links = call("GET", "/api/federation-links", tolerate=True)
        if isinstance(links, list) and any(l["exchange"] == "fed.events" and l["status"] == "running" for l in links):
            break
        time.sleep(1)


def drain():
    got = {}
    names = [q["name"] for q in call("GET", f"/api/queues/{V}")]
    for name in names:
        while True:
            msgs = call("POST", f"/api/queues/{V}/{urllib.parse.quote(name)}/get", {"count": 100, "ackmode": "ack_requeue_false", "encoding": "auto"})
            if not msgs:
                break
            for m in msgs:
                got.setdefault(m["payload"], set()).add(name)
    return got


# name, exchange, key, headers, decided by the configuration, needs
CASES = [
    ("topic exchange, exchange to exchange, shovel", "orders", "order.created", {}, True, "shovel"),
    ("topic exchange, queue with a TTL and a dead-letter exchange", "orders", "order.ttl", {}, False, None),
    ("direct exchange, equal key", "routing", "go", {}, True, "shovel"),
    ("direct exchange, no binding for the key", "routing", "stop", {}, True, None),
    ("headers exchange, both headers", "events", "", {"kind": "invoice", "region": "eu"}, True, None),
    ("headers exchange, one header short", "events", "", {"kind": "invoice"}, True, None),
    ("hash exchange", "hash", "abc", {}, False, "hash"),
    ("default exchange, the queue named like the key", "", "audit.q", {}, True, None),
    ("alternate exchange takes what nothing matches", "orders2", "x", {}, True, None),
    ("topic exchange, own binding", "orders2", "a.b", {}, True, None),
]
CASES = [c for c in CASES if c[5] is None or {"shovel": have_shovel, "hash": have_hash}[c[5]]]

drain()
routed = {}
for i, (_, ex, key, headers, _, _) in enumerate(CASES):
    path = f"/api/exchanges/{V}/" + (urllib.parse.quote(ex) if ex else "amq.default") + "/publish"
    res = call("POST", path, {"properties": {"headers": headers}, "routing_key": key, "payload": f"case-{i}", "payload_encoding": "string"})
    routed[i] = res["routed"]
time.sleep(4)  # the shovel moves its messages, the TTL of one second runs out
actual = drain()
# A queue that a shovel reads passes the message on: it does not hold it.
shovel_sources = {"orders.new"} if have_shovel else set()

for i, (name, ex, key, headers, decided, _) in enumerate(CASES):
    args = ["--exchange", ex, "--key", key] + [x for k, v in headers.items() for x in ("--header", f"{k}={v}")]
    rc, out, err = trace(*args)
    if rc != 0:
        report(False, f"{name}: the route is traced", err.strip())
        continue
    route = json.loads(out)
    predicted = set(route["queues"])
    real = actual.get(f"case-{i}", set())
    report(real <= predicted, f"{name}: every queue that got the message is on the route",
           f"really in {sorted(real)}, predicted {sorted(predicted)}")
    if decided:
        holders = predicted - shovel_sources
        report(real == holders, f"{name}: the route and the queues that hold the message are the same",
               f"really in {sorted(real)}, predicted {sorted(holders)}")
        unroutable = any(f["rule_id"] == "route-unroutable" for f in route["findings"])
        report(unroutable == (not routed[i]), f"{name}: unroutable is predicted when the broker says so",
               f"broker routed={routed[i]}, predicted unroutable={unroutable}")

# The hash exchange hands the message to one queue: both are possible, one is chosen.
if have_hash:
    idx = [i for i, c in enumerate(CASES) if c[1] == "hash"][0]
    report(len(actual.get(f"case-{idx}", set())) == 1, "hash exchange: the message went to exactly one queue")
    rc, out, _ = trace("--exchange", "hash", "--key", "abc")
    steps = {}

    def walk(s):
        steps[s["name"]] = s
        for n in s.get("next") or []:
            walk(n)

    walk(json.loads(out)["root"])
    report(steps.get("hash.1", {}).get("confidence") == "unknown" and steps.get("hash.2", {}).get("confidence") == "unknown",
           "hash exchange: both queues are marked as unknown")

if have_fed:
    rc, out, err = trace("--exchange", "fed.events")
    text = json.dumps(json.loads(out)["root"]) if rc == 0 else err
    report("federated from upstream up1" in text and "link running" in text, "a federated exchange names its upstream and the state of the link", text[:300])

rc, out, err = trace("--queue", "orders.ttl", "--key", "order.ttl")
route = json.loads(out) if rc == 0 else {}
report("orders.dead" in route.get("queues", []), "from a queue: the dead-letter exchange leads on to orders.dead", err.strip())
rc, out, err = trace("--exchange", "orders", "--key", "order.plain")
route = json.loads(out) if rc == 0 else {"findings": []}
report(any(f["rule_id"] == "route-no-dead-letter" and f["subject"] == "orders.plain" for f in route["findings"]),
       "a queue with a TTL and no dead-letter exchange is a finding")

sys.exit(1 if failed else 0)
