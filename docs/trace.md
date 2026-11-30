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

`inferred` is the normal case: the configuration says so. `unknown` is a step the configuration does not decide: the bindings of a headers exchange asked without headers, the queues of a hash exchange, everything after a shovel that leaves the cluster. Both the text (`?`) and the JSON (`confidence`) show it. A third level, `confirmed`, is for steps that were seen, with a trace or a probe message; it is not produced yet.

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

## Not covered

The route is the one the configuration allows, not the one a message took: the consumers of a queue and what they do with the message (a consumer that publishes elsewhere) are not part of it. Which queue a hash exchange chooses depends on the message. Another broker is a place where the route ends. Following a real message, with timings, is the subject of the next stages of this release (see [the roadmap](../README.md#changelog)).
