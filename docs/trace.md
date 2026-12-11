# The route of a message

`rmqdiag trace route` answers "where does this message go, and where can it get lost?" from the routing configuration of the broker. This page says what it reads, what it models, how sure each step is, and what it cannot say.

```bash
rmqdiag trace route --config rmqdiag.json --exchange orders --key order.created
```

```
Route of a message that enters at exchange orders, routing key "order.created", vhost /

exchange orders  (type topic)
├─ [binding #] exchange audit  (type fanout)
│  └─ [binding (no key)] queue audit.q  (classic queue, 1 consumer)
├─ [binding order.#] queue orders.all  (classic queue, 2 consumers)
└─ [binding order.created] queue orders.new  (classic queue, no consumers)
   └─ [shovel reads the queue] shovel ship  (dynamic shovel, running)
      └─ [shovel ship] exchange audit  (type fanout)
         └─ [binding (no key)] queue audit.q  (shown above)

The message reaches 3 queues: audit.q, orders.all, orders.new
```

Each line is a place on the path. The part in brackets is how the message came there: a binding with its key, `alternate exchange`, `dead letter: expired, rejected`, `shovel NAME`, `default exchange`. A place that was already shown is not expanded again (`shown above`).

## Where the data comes from

The agent has a new area, `topology`, read on demand by the commands that follow a message (it is not part of `rmqdiag snapshot`: a large broker has many thousands of bindings). It uses endpoints that the `monitoring` tag may read: exchanges, bindings, queues with their arguments and effective policy, policies, `/api/shovels` and `/api/federation-links`. The shovel and federation parameters need the `policymaker` tag and carry the passwords of their URIs, so they are not read: the URIs in the topology are the ones the management API shows, without passwords. A broker without the shovel or federation plugins simply has none. An agent of an earlier version does not know the area and is reported as such.

## What is modelled

| Part | How it is followed |
|---|---|
| Default exchange | the queue named like the routing key |
| `direct` | a binding whose key equals the routing key |
| `fanout`, `x-recent-history` | every binding |
| `topic` | `*` is one word, `#` is any number of words, none included; an empty key has no words |
| `headers` | `x-match` `all`, `any`, `all-with-x`, `any-with-x`; an argument without a value only asks that the header is there |
| `x-delayed-message` | routed as the type in `x-delayed-type`, with a note about the delay |
| `x-consistent-hash`, `x-modulus-hash`, `x-random`, `x-local-random` | the message goes to one of the bound queues: all are shown, as `unknown` |
| other plugin exchange types | every binding, as `unknown` |
| Exchange to exchange | followed; a loop is found and ends the branch (`route-loop`) |
| Alternate exchange | taken when nothing matches; from the policy, which wins, or from the argument |
| Dead-lettering | the exchange and the routing key from the effective policy (which wins) or the arguments; without a routing key of its own the message keeps its key. The reasons shown are the ones that are configured: `expired` (a TTL on the queue), `maxlen` (a length limit with `drop-head` or `reject-publish-dlx`), `delivery_limit` (a quorum queue: the limit, or the default of 20 on RabbitMQ 4), and `rejected` (a consumer that rejects without requeue is always possible) |
| Shovels | a shovel that reads a queue or an exchange continues the path to its destination exchange (with its own key, if it has one) or queue; the vhost comes from the URI. A destination on another broker ends the tree with an `unknown` step |
| Federation | an exchange or a queue that a link feeds says so, with the state of the link |

A message that is held back by a TTL given to the message itself (not to the queue) cannot be seen in the configuration; the message properties are not modelled.

## How sure a step is

`inferred` is the normal case: the configuration says so. `unknown` is a step the configuration does not decide: the bindings of a headers exchange asked without headers, the queues of a hash exchange, everything after a shovel that leaves the cluster. Both the text (`?`) and the JSON (`confidence`) show it. A third level, `confirmed`, is for steps that were seen: `trace live` and `trace probe` produce it.

## Findings

| Finding | Severity | When |
|---|---|---|
| A message is dropped: no queue takes it (`route-unroutable`) | warning | nothing matches on an exchange that has no alternate exchange; the publisher gets the message back only if it sets `mandatory` |
| The dead-letter exchange of a queue does not exist (`route-dead-letter-exchange-missing`) | warning | the messages the queue gives up on are dropped |
| Messages leave a queue without a trace (`route-no-dead-letter`) | info | a TTL, a length limit or a delivery limit and no dead-letter exchange |
| The route goes round in a circle (`route-loop`) | warning | the same exchange is reached again with the same key |
| A shovel on the route is not running (`route-shovel-not-running`) | warning | its state is not `running` |
| A federation link on the route is not running (`route-federation-link`) | warning | the link of an exchange or a queue on the route is down |
| A queue on the route is not running (`route-queue-down`) | critical | the state of the queue is `down`, `crashed`, `minority`, `stopped` or `terminated` |
| The route ends in a queue nobody reads (`route-no-consumer`) | info | no consumers, no shovel, no dead-letter exchange |

## Checked against a real broker

The release checks build a broker through the management API (topic, direct, headers, fanout, hash and default exchanges, an alternate exchange, a queue with a TTL and a dead-letter exchange, a shovel, a federated exchange), publish a message per case, take every message out of every queue and compare. The queues that got the message are always on the predicted route, for the cases the configuration decides they are the same, and "unroutable" is predicted exactly when the broker says the message was not routed. This runs on RabbitMQ 4.2 and 3.13.

## Real messages: `trace live`

`rmqdiag trace route` says what the configuration allows; `rmqdiag trace live` shows what real messages did. It turns RabbitMQ's [firehose](https://www.rabbitmq.com/docs/firehose) of a vhost on for every node, reads the copies it makes for a while, turns it off and puts the copies together per message.

```bash
rmqdiag trace live --config rmqdiag.json --probe-addrs rmq-01:5672 --duration 30s            # checks and the plan only
rmqdiag trace live --config rmqdiag.json --probe-addrs rmq-01:5672 --duration 30s --execute
rmqdiag trace live --config rmqdiag.json --probe-addrs rmq-01:5672 --exchange orders --format json --execute
```

```
message order-1 (2 bytes)
  +0ms      published to orders, key "order.created", by user app on rabbit@rmq-01  → orders.new, orders.all, audit.q
  +0ms      delivered from orders.new to 10.0.0.5:37788 -> 10.0.0.1:5672 on rabbit@rmq-01
  +0ms      published to audit, key "shipped", by shovel ship on rabbit@rmq-01  → audit.q
  +1025ms   delivered from orders.all to 10.0.0.6:41000 -> 10.0.0.2:5672 on rabbit@rmq-02
  still in: audit.q (not delivered while the trace ran)

message lost-1 (2 bytes)
  +0ms      published to routing, key "stop", by user app on rabbit@rmq-01  dropped, no queue took it
```

Every line was seen, so every step is `confirmed`. A publish copy carries the exchange, the routing key, the user, the node and the queues the broker put the message into (an empty list means it was dropped); a deliver copy carries the queue, the consumer connection and whether it was a redelivery. Copies are put together by the message id, or by the body when there is none (so messages with the same body and no id are one). A publish that follows a delivery from a queue a shovel reads, to the exchange the shovel delivers to, is named after the shovel. The first publish of every message is compared with what `trace route` predicts; a difference is a finding.

How it is switched. The firehose is per node and per vhost, so every agent turns it on for its own node (`rabbitmqctl trace_on -p VHOST`, the agent action `trace-on`, which needs only `--allow-actions`). The action is kept like a fault: it has a time limit (the duration plus two minutes) after which the agent turns the firehose off by itself if rmqdiag is gone, `rmqdiag dr status` lists it and `rmqdiag dr abort` removes it. rmqdiag binds its queue to `amq.rabbitmq.trace` before the firehose goes on, turns it off on every node at the end, also on an error or Ctrl+C, and leaves alone a firehose that was already on. The copies are read over AMQP with the probe credentials (`$RMQDIAG_PROBE_USER`, `$RMQDIAG_PROBE_PASSWORD`: read and configure permission on the vhost). Without `--execute` only the checks and the plan run; a node without an agent is refused, because the messages that pass there would not be seen.

The cost. While it is on, every message published or delivered in the vhost is copied once more. Keep it short (`--duration`, at most 10 minutes) and bounded (`--max-events`, 10000 by default; reaching it is the finding `trace-truncated`).

What it does not see. The firehose does not copy dead-lettering: an expired or rejected message appears again only when it is delivered from the dead-letter queue (`trace route` shows where it goes). A message that stays in a queue has no copy after its publish (it is listed as "still in"). Acknowledgements are not copied.

| Finding | Severity | When |
|---|---|---|
| Messages were dropped: no queue took them (`trace-unroutable`) | warning | a publish copy with no routed queue |
| The broker routed a message other than the configuration says (`trace-route-differs`) | warning | the routed queues of the first publish differ from the prediction of `trace route` (bindings changed meanwhile, or an exchange type the tool does not model) |
| Messages were delivered again (`trace-redelivered`) | info | deliver copies marked as redeliveries |
| The trace stopped at its limit of copies (`trace-truncated`) | info | `--max-events` was reached before `--duration` |

Checked on a live RabbitMQ 4.2 and 3.13: a published message with its routed queues, a shovel that moves it on, a dropped message, a headers exchange, a delivery by `basic.get`, Ctrl+C (the firehose goes off) and a killed rmqdiag (the agent turned the firehose off when the time limit ran out). The cluster job publishes through one node, takes the message through another and finds both copies; the end-to-end run reads a firehose that was already on and leaves it on.

## The past of a message: `trace message`

A message that was dead-lettered or moved by a shovel carries its past in its headers. `rmqdiag trace message` reads the head of a queue and tells it:

```bash
rmqdiag trace message --config rmqdiag.json --probe-addrs rmq-01:5672 --queue orders.dead            # checks only
rmqdiag trace message --config rmqdiag.json --probe-addrs rmq-01:5672 --queue orders.dead --execute
```

```
1. message order-7, 120 bytes, published to (default) with key "ship.out"
   dead-lettered from queue orders.ttl (expired), it had come through exchange orders with key order.ttl, last at 2026-12-11T13:06:57Z
   moved by shovel ship2 from orders.dead to ship.out, at 2026-12-11T13:06:57Z
```

| Header | What it says |
|---|---|
| `x-death` | every queue that gave the message up: the queue, the reason (`expired`, `maxlen`, `rejected`, `delivery_limit`), the exchange and routing keys it had come with, how many times, and when last |
| `x-first-death-*`, `x-last-death-*` | the queue, reason and exchange of the first and the last death |
| `x-shovelled`, `x-shovelled-timestamp` | the shovels that moved it and when; only shovels with `add-forward-headers` (and `add-timestamp-header`) write them. Only the hosts of the shovel URIs are kept |
| `x-delivery-count` | how many times a quorum queue delivered it before |

Up to `--count` messages (10 by default, at most 100) are read with `basic.get` without an acknowledgement and put back with one `basic.nack` with requeue, so they keep their order; the bodies are not shown. Putting a message back marks it redelivered. A quorum queue counts every return as a delivery, and a message that reaches the delivery limit is dead-lettered or dropped (checked on 4.2: four reads of a queue with a limit of three lost the message), so quorum queues are refused; streams are not read either. The probe credentials need read permission on the queue. Findings: `message-dead-lettered` (info: how many of the messages read are dead letters, from which queue and why) and `message-dead-letter-loop` (warning: a message that died three times or more in the same queue for the same reason).

`trace live` reads the same headers from the copies of the firehose: a message delivered from a dead-letter queue shows where it died, which is the hop the firehose itself does not copy, and the queue it died in is no longer listed as holding it.

## Probe messages: `trace probe`

`rmqdiag trace probe` publishes probe messages and follows them. It answers "does a message with this key get through, and how fast" without waiting for real traffic.

```bash
rmqdiag trace probe --config rmqdiag.json --probe-addrs rmq-01:5672 --exchange orders --key order.created              # checks and the plan
rmqdiag trace probe --config rmqdiag.json --probe-addrs rmq-01:5672 --exchange orders --key order.created --execute
rmqdiag trace probe --config rmqdiag.json --probe-addrs rmq-01:5672 --exchange routing --key stop --no-firehose --execute
```

```
probe rmqdiag-probe-ce9b22b4-1: confirmed by the broker in 2.4 ms
  first copy seen +2ms after the publish
message rmqdiag-probe-ce9b22b4-1 (13 bytes)
  +0ms      published to orders, key "order.created", by user probe on rabbit@rmq-01  → orders.new, orders.all, audit.q
  +0ms      delivered from orders.new to 10.0.0.5:56158 -> 10.0.0.1:5672 on rabbit@rmq-01
  +1ms      published to audit, key "shipped", by shovel ship on rabbit@rmq-01  → audit.q
  still in: audit.q, orders.all (not delivered while the trace ran)

probe rmqdiag-probe-014689be-1: confirmed in 2.3 ms, and RETURNED: 312 NO_ROUTE
```

Each probe is published with publisher confirms and `mandatory`: the broker says how long it took to take the message (or refuses it), and sends back one that no queue takes. With the firehose on (switched by the agents as in `trace live`, or used as it is when it is already on) the copies show the queues the broker put the probe into, which consumer got it from which queue and how long after the publish, and where a shovel took it next; the copy of a dead-lettered probe that is delivered again shows its death. `--no-firehose` publishes without it: only the confirms and the returns.

A probe is a real message: the consumers of the queues it reaches get it like any other. The plan, shown before anything is sent, lists these queues and who gets the probe there (a consumer, a shovel, or nobody). The probe carries the message id `rmqdiag-probe-<run>-<n>`, the header `x-rmqdiag-probe`, the app id `rmqdiag` and the body `--payload`, so that an application can recognise and skip it, and it expires after `--expire` (5 minutes by default) so that it does not stay in a queue nobody reads; an expired probe is dead-lettered like any message. Up to 10 probes per run (`--count`), followed for `--wait` (10 seconds by default, at most 2 minutes). The probe credentials need write permission on the exchange.

| Finding | Severity | When |
|---|---|---|
| The broker refused the probe (`probe-nacked`) | critical | a negative confirm: a queue full with `reject-publish`, a queue that is down |
| The broker did not confirm the probe (`probe-not-confirmed`) | critical | no confirm within 5 seconds: an alarm, or a queue that does not answer |
| The broker returned the probe: no queue takes it (`probe-returned`) | warning | `basic.return` with `NO_ROUTE` |
| A queue with consumers did not deliver the probe (`probe-not-delivered`) | info | the probe is still in a queue that has consumers when `--wait` is over: a backlog in front of it, or slow consumers |
| The probe reached its consumer late (`probe-slow-delivery`) | info | one second or more from the publish to the delivery |
| The broker routed a message other than the configuration says (`trace-route-differs`) | warning | as in `trace live` |

Checked on a live RabbitMQ 4.2 and 3.13: a probe routed to three queues and moved on by a shovel, a returned probe (`312 NO_ROUTE`), probes without the firehose. The cluster job follows a probe with the firehose switched on and off by the agents on three nodes; the end-to-end run checks the plan, the confirms, the return and the copies of a probe.

## Federation and shovels: `federation`

`rmqdiag federation` shows how the cluster exchanges messages with other clusters, from the same topology as `trace route`:

```bash
rmqdiag federation --config rmqdiag.json
rmqdiag federation --config rmqdiag.json --format json --fail-on warning
```

- **Federation links**: the exchanges and queues of this cluster that take messages from upstreams, with the upstream, its exchange or queue, host and vhost (RabbitMQ shows the URI without the password), the state of the link, its error, and the messages in flight on its channel.
- **Federated by a policy, but without a link**: an exchange or a queue that a policy with `federation-upstream` or `federation-upstream-set` applies to, and for which the plugin runs no link. That is what a misspelled upstream name looks like: no error anywhere, just nothing arriving.
- **Upstream queues**: when this cluster is the upstream of others, a federated exchange downstream keeps a queue here (`federation: EXCHANGE -> NODE:VHOST:EXCHANGE`, argument `x-internal-purpose: federation`). Its ready messages are the backlog of that downstream, and a queue without a consumer means that the link on the downstream side is down. This backlog cannot be seen from the downstream.
- **Shovels**: state, blocked status, source and destination (hosts only), messages forwarded and pending, and the ready messages of a source queue of this cluster.

| Finding | Severity | When |
|---|---|---|
| A federation link is not running (`federation-link-down`) | warning | the state of the link is not `running`; the error of RabbitMQ is quoted (`ACCESS_REFUSED`: the credentials of the upstream URI) |
| A federation policy applies but there is no link (`federation-no-link`) | warning | the policy names an upstream or set that does not exist, or the plugin is off |
| A downstream cluster does not take its messages / is behind (`federation-backlog`) | warning | an upstream queue with messages and no consumer, or with 1000 messages or more |
| A shovel is not running (`shovel-not-running`) | warning | its state is not `running` (RabbitMQ lists a failing shovel as `starting` or `terminated` with a reason, and without its source and destination) |
| A shovel is held back by its destination (`shovel-blocked`) | warning | blocked status `blocked` or `flow` |
| A shovel is behind (`shovel-backlog`) | warning | its source queue of this cluster holds 1000 messages or more |

Checked on a live RabbitMQ 4.2 and 3.13 with a running and a refused upstream, a policy that names an upstream that does not exist, a federated queue, the upstream queue of a federated exchange and a shovel that cannot connect.

## HTML pages

`trace route`, `trace live`, `trace message`, `trace probe` and `federation` also write their result as a self-contained HTML page with `--html FILE` (no scripts and no external resources, so it can be attached to a ticket): the route as a tree, the copies of each message in time order, the head of a queue, the probes with their confirms. `rmqdiag report --from` makes the same page from their `--format json` output. The commands that need `--execute` write the page only when they run with it.

## Not covered

The route is the one the configuration allows, not the one a message took: the consumers of a queue and what they do with the message (a consumer that publishes elsewhere) are not part of it. Which queue a hash exchange chooses depends on the message. Another broker is a place where the route ends. Following real messages is `trace live`.
