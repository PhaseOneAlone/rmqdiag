# Scenarios

Every scenario follows the same lifecycle (see [How it works](../README.md#how-it-works)): preflight checks, baseline snapshot, **inject**, **hold**, **recover**, **settle**, analysis, report. A scenario only defines what to inject, how to undo it and what to expect; the runner owns the lifecycle and always runs the recovery step.

Defaults: `--hold 60s`, `--settle 120s`, `--interval 5s`. Without `--execute` nothing changes: the plan is printed and the preconditions are checked.

- [Reading the diagrams](#reading-the-diagrams)
- [Common preconditions and findings](#common-preconditions-and-findings)
- Maintenance: [`node-drain-revive`](#node-drain-revive), [`rolling-restart`](#rolling-restart)
- Node loss: [`node-stop`](#node-stop), [`node-kill`](#node-kill)
- Network: [`net-partition`](#net-partition), [`net-degrade`](#net-degrade), [`cluster-split`](#cluster-split)
- Queues: [`master-loss-unsynced`](#master-loss-unsynced), [`slow-consumer`](#slow-consumer), [`queue-overflow`](#queue-overflow)
- Resources and alarms: [`disk-stress`](#disk-stress), [`cpu-stress`](#cpu-stress), [`disk-alarm`](#disk-alarm), [`memory-alarm`](#memory-alarm)
- Clients: [`connection-storm`](#connection-storm)

## Reading the diagrams

| Participant | Meaning |
|---|---|
| `rmqdiag` | the CLI on the operator machine |
| `Agents` | the agents on all nodes: every snapshot goes to all of them (see [Collecting a snapshot](../README.md#collecting-a-snapshot)) |
| `Agent` | the agent on the node the scenario works on |
| `Node` | the RabbitMQ node (or its host) behind that agent |
| `Probe` | the application probe inside the CLI (see [The probe](../README.md#the-probe-the-applications-point-of-view)) |

`loop ... for --hold` means one snapshot every `--interval` during the hold. The baseline snapshot, the report and the recommendations are the same in every scenario and are drawn only where they matter.

## Common preconditions and findings

**Fault scenarios** (`node-stop`, `node-kill`, `net-partition`, `net-degrade`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`) refuse to start when:

- the node is not found in the cluster or is not running;
- some node is in drain mode or has a memory or disk alarm;
- the action removes a node (`node-stop`, `node-kill`, `net-partition`) and the rest would lose the quorum, unless `--set allow_quorum_loss=true`;
- the action removes a node and RabbitMQ's own health check `node-is-quorum-critical` (or, before 4.0, `node-is-mirror-sync-critical`) says that the node is the one a queue depends on, unless `--set allow_quorum_loss=true`; `rolling-restart` asks the same about every node (see [`rmqdiag health`](../README.md#health-checks-health));
- the agent of the node does not allow the action (no `--allow-actions`, no `--dr-mode`, or the host name does not match `--dr-host-pattern`);
- the host lacks a required tool (`systemctl`, `iptables`, `tc`, `stress-ng`);
- the agents did not report host addresses (needed by the network scenarios: agents are required on all nodes).

**Findings** that all fault scenarios can produce, besides the analyzer's own findings (node down, alarms, partitions, queues not running, ...) for the hold and settle phases:

| Finding | Severity | When |
|---|---|---|
| Could not inject the fault | critical | the inject step failed; the remaining checks are uninformative |
| Could not remove the fault | critical | the revert step failed; check `rmqdiag dr status` and run `rmqdiag dr abort` |
| The node did not return to the cluster | critical | at the end of the settle phase the node is not running |
| The cluster stayed split | critical | a partition is still reported at the end |
| The alarm remained | critical | an alarm is still active at the end |
| Clients did not reconnect / some consumers did not return | warning | connections or consumers at the end of the hold are below 80% of the baseline (`node-stop`, `node-kill`, `connection-storm` only) |
| Clients were affected during the fault | info, warning from 30 s | connections or consumers dipped by 5% (at least 2) below the baseline; the finding gives depth and duration |
| Consumers did not recover | warning | consumers at the end are below 90% of the baseline |
| The queue backlog grew | warning | ready messages at the end exceed the baseline by more than 1000 |
| Clients did not return to the node | warning | the node had at least 4 connections before and less than half of them at the end (`node-stop`, `node-kill`, `connection-storm` only) |

**Charts.** The report of every scenario draws what happened over time: connections, consumers and messages in queues, and the message rates. With the `rabbitmq_prometheus` plugin the rates come from the broker's own counters (published, delivered, acknowledged and redelivered messages, the published rate per node, connection and channel churn), computed between two samples; without it the report draws the publish and delivery rates of the management API. Over a longer time and without a fault: [`rmqdiag watch`](../README.md#recording-over-time-watch).

Each scenario below lists only what is specific to it.

## `node-drain-revive`

Planned maintenance of one node: `rabbitmq-upgrade drain` (maintenance mode) and `revive`. Shows how clients, consumers and queue leaders survive maintenance, and whether they come back.

```bash
rmqdiag scenario run node-drain-revive --node rabbit@rmq-02 --execute --hold 2m --settle 3m --html drain.html
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot
    CLI->>A: check that drain and revive are allowed
    CLI->>A: POST /v1/actions/drain
    A->>N: rabbitmq-upgrade drain
    Note over N: maintenance mode: client connections are closed,<br/>queue leaders move to other nodes
    N-->>A: exit code 0
    A-->>CLI: result
    loop every --interval for --hold
        CLI->>AG: snapshot (the draining node does not answer its management API, the data comes from other agents)
    end
    CLI->>A: POST /v1/actions/revive
    A->>N: rabbitmq-upgrade revive
    Note over N: the node accepts clients again
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
    Note over CLI: compare before and after, report
```

**Preconditions.** The node is running; at least two nodes are running; no alarms; no node in drain; the agent allows `drain` and `revive` (`--allow-actions` is enough, `--dr-mode` is not needed).

**Rollback.** `revive` always runs, also on a `drain` error and on `Ctrl+C`; while the agent is busy with the previous action the call is retried.

**Checks.**

| Finding | Severity | When |
|---|---|---|
| The drain command failed / The node did not enter drain mode | critical | the command failed, or the API never showed `being_drained` |
| Client connections remained on the node after drain | warning | the node still has connections at the end of the hold |
| Clients did not reconnect / Some consumers did not return | warning | below 80% of the baseline at the end of the hold |
| Clients were affected during the drain | info, warning from 30 s | the dip of connections and consumers, with depth and duration |
| Some snapshots could not be collected | warning | failed samples during the hold (gaps in the charts) |
| The revive command failed / The node is not running after revive / The node stayed in drain mode | critical | the node did not return to service |
| Clients did not return to the node after revive | warning | less than half of the node's connections are back |
| Queue leaders did not return to the node | warning | the node had leaders before and has none after |
| Consumers did not recover, The queue backlog grew | warning | see the common table |

## `rolling-restart`

A cluster upgrade done the way the RabbitMQ upgrade guide describes it: node by node, drain, stop, start, revive, and before the next node is touched the wait `rabbitmq-upgrade await_online_quorum_plus_one` (before RabbitMQ 4.0, with mirrored classic queues, also `await_online_synchronized_mirror`) and RabbitMQ's own check that the next node is safe to stop; after the last node `rabbitmq-queues rebalance all` puts the queue leaders back in balance. Shows whether clients and queues survive the whole cycle and whether the load comes back evenly. Pass `--node all`; agents with `--dr-mode` are required on every node.

```bash
rmqdiag scenario run rolling-restart --node all --execute --hold 30s --set pause=30s --settle 3m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent (current node)
    participant N as Current node

    CLI->>AG: baseline snapshot, preconditions
    loop for every node, sorted by name
        CLI->>A: POST /v1/actions/drain
        A->>N: rabbitmq-upgrade drain
        CLI->>A: POST /v1/actions/node-stop (method, ttl)
        A->>N: systemctl stop rabbitmq-server (or rabbitmqctl stop_app)
        Note over CLI,N: the node stays down for --hold
        CLI->>A: POST /v1/actions/node-stop/revert
        A->>N: systemctl start rabbitmq-server (or start_app)
        loop until the node is running again, at most 10 min
            CLI->>AG: snapshot
        end
        CLI->>A: POST /v1/actions/revive
        A->>N: rabbitmq-upgrade revive
        Note over CLI,N: pause (--set pause, 30 s)
        CLI->>A: POST /v1/actions/await-quorum (timeout_seconds)
        A->>N: rabbitmq-upgrade await_online_quorum_plus_one
        CLI->>AG: health checks of the next node, until it is safe to stop
        Note over CLI,N: if the queues do not recover within --set await_timeout, the cycle stops here
    end
    CLI->>A: POST /v1/actions/rebalance (type) on the last node
    A->>N: rabbitmq-queues rebalance all
    Note over CLI,AG: recovery step: make sure every node is started and revived
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--hold`: how long each node stays stopped. `--set method=service|app` (default `service`; `app` is `rabbitmqctl stop_app`). `--set pause=30s`: pause after each node. `--set nodes_limit=N`: restart only the first N nodes by name. `--set await_quorum=true|false` (default `true`): the wait after each node. `--set await_timeout=5m` (1 second to 9 minutes): how long the wait may take; when it is over the cycle stops and the next node stays as it is. `--set rebalance=all|quorum|stream|classic|none` (default `all`; `classic` exists only before 4.0, `none` skips the step). `--set allow_quorum_loss=true` also skips the waits: a queue with two replicas is at its minimum all the time, so waiting for more would never end.

**Preconditions.** `--node all`; every node is running, none is in drain, no alarms; stopping one node keeps the quorum; every agent allows `drain`, `revive` and `node-stop`, and, unless the steps are switched off, knows `await-quorum` and `rebalance` (agents of earlier versions do not: update them or pass `--set await_quorum=false --set rebalance=none`); `pause`, `nodes_limit`, `await_timeout` and `rebalance` are valid.

**Rollback.** On any error or `Ctrl+C` the recovery step starts every node that was stopped and revives every node.

**Output.** The step output has one line per node with the time of the wait, and after the last node the leaders of the replicated queues (quorum queues, streams and, before 4.0, mirrored classic queues) by node: before the cycle, after the cycle and, from the answer of RabbitMQ, after the rebalance.

**Checks.**

| Finding | Severity | When |
|---|---|---|
| Rolling restart was interrupted | critical | the cycle stopped on an error; the step output shows the node and the command |
| The cycle stopped: the queues did not regain their quorum | critical | `await_online_quorum_plus_one` (or RabbitMQ's check of the next node) did not pass within `await_timeout`; the next node was not touched |
| The queue leaders were not rebalanced after the cycle | warning | all nodes were restarted, but `rabbitmq-queues rebalance` failed |
| Clients were affected during the restart | info, warning from 30 s | connections or consumers dipped during the cycle |
| There was not a single consumer in the cluster | warning | at least one snapshot had zero consumers |
| The rollback did not bring all the nodes back / The node did not return to a working state | critical | a node is stopped or still draining at the end |
| After the restart the clients are distributed unevenly | warning | one node carries at least 1.8 times the average number of connections (with 6 or more in total) |
| Consumers did not recover | warning | below 90% of the baseline |

## `node-stop`

Orderly loss of one node. Shows whether the cluster notices it, whether clients move to the other nodes, and whether the node and the clients come back.

```bash
rmqdiag scenario run node-stop --node rabbit@rmq-02 --execute --hold 2m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot, preconditions
    CLI->>A: POST /v1/actions/node-stop (method, ttl)
    A->>N: systemctl stop rabbitmq-server (method=app: rabbitmqctl stop_app)
    Note over A: fault recorded, TTL timer started
    Note over N: queues fail over, clients reconnect to the other nodes
    loop every --interval for --hold
        CLI->>AG: snapshot (the node must be reported as not running)
    end
    CLI->>A: POST /v1/actions/node-stop/revert
    A->>N: systemctl start rabbitmq-server (method=app: start_app)
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--set method=service|app` (default `service`), `--set allow_quorum_loss=true`.

**Checks.** The common table, plus: **The cluster did not notice the loss of the node** (warning): in no snapshot was the node marked as stopped (the fault had no effect or the snapshots are too sparse).

## `node-kill`

A crash instead of an orderly stop: the RabbitMQ process is killed with `SIGKILL`. Clients see dropped TCP connections, queues recover from an unclean state.

```bash
rmqdiag scenario run node-kill --node rabbit@rmq-02 --execute --hold 2m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot, preconditions
    CLI->>A: POST /v1/actions/node-kill (ttl)
    A->>N: pkill -KILL -x beam.smp
    Note over A: fault recorded, TTL timer started
    Note over N: no orderly shutdown: connections drop,<br/>queues and leaders are re-elected
    loop every --interval for --hold
        CLI->>AG: snapshot
    end
    CLI->>A: POST /v1/actions/node-kill/revert
    A->>N: systemctl start rabbitmq-server
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Needs.** `systemctl` on the host. **Checks.** The same as `node-stop`, including "The cluster did not notice the loss of the node".

## `net-partition`

One node loses the network to the rest of the cluster (the cluster ports only; clients can still reach the node). Shows how the cluster detects and heals a partition.

```bash
rmqdiag scenario run net-partition --node rabbit@rmq-02 --execute --hold 3m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot, host addresses from /v1/info
    CLI->>A: POST /v1/actions/net-partition (peers, ports, ttl)
    A->>N: iptables -I INPUT and OUTPUT: DROP to and from every other node,<br/>ports 4369 and 25672, both directions
    Note over A: rules carry the comment rmqdiag-dr,<br/>fault recorded, TTL timer started
    Note over N: after net_ticktime (60 s by default)<br/>the peers are considered down
    loop every --interval for --hold
        CLI->>AG: snapshot (partition, nodes and queues not running)
    end
    CLI->>A: POST /v1/actions/net-partition/revert
    A->>N: iptables -D (the same rules)
    Note over N: the cluster reconnects; before RabbitMQ 4.3<br/>cluster_partition_handling decides what happens next
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--set ports=4369,25672`, `--set allow_quorum_loss=true`. **Needs.** `iptables`, agents on all nodes (their addresses are the peers).

**Checks.** The common table, plus: **The cluster did not notice the network partition** (warning): no node reported a partition or an unreachable peer (increase `--hold`: detection takes about `net_ticktime`).

## `net-degrade`

Delay and packet loss on the traffic from one node to the others. Shows how the cluster and the queues behave on a bad network without losing the nodes completely.

```bash
rmqdiag scenario run net-degrade --node rabbit@rmq-02 --set delay_ms=300 --set loss_pct=2 --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot, host addresses from /v1/info
    CLI->>A: POST /v1/actions/net-degrade (peers, delay_ms, jitter_ms, loss_pct, ttl)
    A->>N: tc qdisc replace dev IFACE root handle 1: prio
    A->>N: tc qdisc add ... netem delay and loss on band 3
    A->>N: tc filter add ... match ip dst PEER/32, once per other node
    Note over N: only the traffic from this host to the other nodes is slowed down
    loop every --interval for --hold
        CLI->>AG: snapshot
    end
    CLI->>A: POST /v1/actions/net-degrade/revert
    A->>N: tc qdisc del dev IFACE root
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--set delay_ms=200`, `--set jitter_ms=20`, `--set loss_pct=0` (at least delay or loss must be set), `--set iface=NAME` (default: the interface of the default route). **Needs.** `tc` (iproute2), agents on all nodes. **Checks.** The common table; this scenario removes no node, so the quorum rule does not apply.

## `cluster-split`

A network split between several nodes at once. With two of three nodes cut off from each other, mirrored classic queues promote mirrors on both sides, stop for lack of a synchronised mirror and keep timing out after the network is back; quorum queues keep the majority side. The scenario measures how long the recovery takes.

```bash
# a link between rmq-01 and rmq-02 is cut, rmq-03 still sees both
rmqdiag scenario run cluster-split --node rabbit@rmq-01 --set also=rabbit@rmq-02 --execute --hold 3m --settle 5m
# every chosen node is cut off from all the others
rmqdiag scenario run cluster-split --node rabbit@rmq-01 --set also=rabbit@rmq-02 --set mode=isolate --set allow_quorum_loss=true --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A1 as Agent (first node)
    participant A2 as Agent (second node)

    CLI->>AG: baseline snapshot, preconditions
    CLI->>A1: POST /v1/actions/net-partition (peers, ports, ttl)
    Note over A1: mode=link: peers are the other chosen nodes<br/>mode=isolate: peers are all other nodes
    CLI->>A2: POST /v1/actions/net-partition (peers, ports, ttl)
    Note over A1,A2: iptables DROP on 4369 and 25672, both directions
    loop every --interval for --hold
        CLI->>AG: snapshot (partition, paused nodes, queues not running)
    end
    CLI->>A1: POST /v1/actions/net-partition/revert
    CLI->>A2: POST /v1/actions/net-partition/revert
    Note over CLI,A2: the nodes come from the agents, not from a snapshot:<br/>cut-off nodes are missing from the snapshot during the split
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
    Note over CLI: time to full recovery: all nodes running,<br/>no partition, no queue down
```

**Parameters.** `--node`, `--set also=node[,node...]` (default: the next node by name), `--set mode=link|isolate` (default `link`: only the links between the chosen nodes are cut and the other nodes still see everybody, so `pause_minority` does not protect), `--set allow_quorum_loss=true` (required for `isolate`: every node ends up in the minority).

**Preconditions.** All nodes are running, none in drain, no alarms; the agents of all chosen nodes allow `net-partition` and have `iptables`.

**Checks.** The common table (without the quorum rule), plus:

| Finding | Severity | When |
|---|---|---|
| During the split queues and nodes dropped out of service | warning | queues or nodes were not running during the hold; the peak is given |
| The cluster and the queues recovered by themselves | info | after the revert all nodes run, no partition, no queue down; **time to full recovery** is given |
| The cluster recovered slowly | warning | the same, but it took more than 60 s |
| The cluster did not recover by itself | critical | not whole by the end of the settle phase; manual action is needed |

## `master-loss-unsynced`

A queue master is lost while its replica lags behind. A classic mirrored queue with `ha-sync-mode=manual` and `ha-promote-on-shutdown=when-synced` stops everywhere and answers with timeouts until the master node returns; a quorum queue keeps its majority and elects a new leader.

```bash
rmqdiag scenario run master-loss-unsynced --probe-addrs amqp://rmq-01:5672,rmq-02:5672,rmq-03:5672/vhost \
    --set queue_type=classic --execute --hold 2m --settle 3m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant PR as Probe
    participant AG as Agents
    participant AR as Agent (replica node)
    participant AM as Agent (master node)

    CLI->>PR: start publisher and consumer on a test queue
    CLI->>AG: baseline snapshot
    CLI->>PR: pause the consumer
    Note over PR: backlog builds up for backlog_wait (20 s)
    CLI->>AG: snapshot: which node is the master, which is the replica
    CLI->>AR: POST /v1/actions/node-stop (method=service, ttl)
    Note over AR: the replica node stays down for replica_down (10 s)
    CLI->>AR: POST /v1/actions/node-stop/revert
    Note over AR: the replica returns behind the master, wait replica_wait (20 s)
    CLI->>AG: snapshot: messages, synchronised mirrors
    CLI->>AM: POST /v1/actions/node-stop (the master node, ttl)
    loop every --interval for --hold
        CLI->>AG: snapshot (is the queue running?)
    end
    Note over PR: during the hold the publisher stalls or gets nack,<br/>the consumer receives nothing: all of it is recorded
    CLI->>PR: resume the consumer
    CLI->>AM: POST /v1/actions/node-stop/revert
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
    CLI->>PR: stop, count losses
```

**Parameters.** `--set queue_type=quorum|classic` (default `quorum`; for `classic` an `ha-mode` policy must give the queue a mirror, otherwise the run stops with a message), `--set rate=100` (messages per second), `--set backlog_wait=20s`, `--set replica_down=10s`, `--set replica_wait=20s`. No `--node`: the nodes are found from the probe queue.

**Preconditions.** A probe (`--probe-addrs`); at least three nodes, all running; no alarms or drain; every agent allows `node-stop` (`--dr-mode`).

**Rollback.** The consumer is resumed and every node stopped by the scenario is started.

**Checks.**

| Finding | Severity | When |
|---|---|---|
| Could not run the preparation or stop the master | critical | the inject step failed |
| The queue became unavailable when its master was stopped | critical | a publish stall of 20 s or more, nack, or a queue not running; the numbers are given |
| The queue survived the stop of the master | info | publishing and consuming continued on another node |
| Confirmed messages did not reach the consumer | critical | the probe counted lost messages |
| The queue did not return to a working state after the node started | critical | the probe queue is still broken at the end |

## `slow-consumer`

A consumer that is slower than the publisher. The probe consumer spends a fixed time on every message while publishing goes on at the normal rate. Shows how the queue grows and how long it takes to drain. The cluster itself is not touched; agents are used for snapshots only.

```bash
rmqdiag scenario run slow-consumer --probe-addrs amqp://rmq-01:5672/vhost --set delay=200ms --set rate=50 --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant PR as Probe
    participant Q as Test queue
    participant AG as Agents

    CLI->>PR: start publisher and consumer
    PR->>Q: publish at --set rate messages per second
    CLI->>AG: baseline snapshot
    CLI->>PR: slow the consumer down: delay per message
    Note over Q: publishing outpaces consumption,<br/>ready and unacked messages and queue memory grow
    loop every --interval for --hold
        CLI->>AG: snapshot (queue length, unacked, memory)
    end
    CLI->>PR: consumer back to normal speed
    Note over Q: the backlog drains
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
    CLI->>PR: stop and delete the test queue
```

**Parameters.** `--set delay=200ms`, `--set rate=50`, `--set queue_type=quorum|classic`. **Checks.** **The queue grew because of the slow consumer** (info): ready, unacked and queue memory at the end of the hold; **The queue did not drain after the consumer sped up** (warning): more than 100 ready messages at the end (increase `--settle` or check prefetch and the number of consumers).

## `queue-overflow`

A queue that reaches `x-max-length` because nobody consumes. Shows what the publisher sees: with `reject-publish` a `basic.nack`, with `drop-head` an ordinary confirm while the oldest messages are silently evicted.

```bash
rmqdiag scenario run queue-overflow --probe-addrs amqp://rmq-01:5672/vhost \
    --set max_length=1000 --set overflow=reject-publish --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant PR as Probe
    participant Q as Test queue

    CLI->>PR: start, the queue is declared with x-max-length and x-overflow
    CLI->>PR: pause the consumer
    loop for --hold
        PR->>Q: publish (confirm mode)
        alt overflow=reject-publish and the queue is full
            Q-->>PR: nack
            Note over PR: counted as rejected
        else overflow=drop-head and the queue is full
            Q-->>PR: ack
            Note over Q: the oldest message is evicted,<br/>the publisher does not know (counted as lost)
        else the queue is not full
            Q-->>PR: ack
        end
    end
    CLI->>PR: resume the consumer
    Note over Q: the queue drains during --settle
    CLI->>PR: stop and delete the test queue
```

**Parameters.** `--set max_length=1000`, `--set overflow=reject-publish|drop-head`, `--set rate=100`, `--set queue_type=quorum|classic`.

**Checks.**

| Finding | Severity | When |
|---|---|---|
| The broker rejected publishes to a full queue | warning | `reject-publish`: an application that ignores confirms loses these messages silently |
| The full queue silently dropped messages | warning | `drop-head`: evicted messages were confirmed to the publisher |
| The queue did not reach the limit | info | neither rejections nor evictions (lower `max_length`, raise `--hold` or `rate`) |
| The queue did not empty after the consumer returned | warning | more than 100 ready messages at the end |

## `disk-stress`

A slow data disk: `stress-ng` writes to the broker's data disk. Shows how the broker and quorum queues (which fsync every write) handle it.

```bash
rmqdiag scenario run disk-stress --node rabbit@rmq-02 --set workers=2 --set bytes=1g --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot (fsync time, iowait)
    CLI->>A: POST /v1/actions/disk-stress (workers, bytes, ttl)
    A->>N: mkdir DATA_DIR/rmqdiag-stress
    A->>N: stress-ng --hdd WORKERS --hdd-bytes SIZE --timeout 1h (background)
    Note over N: the disk is busy: fsync time and iowait grow
    loop every --interval for --hold
        CLI->>AG: snapshot
    end
    CLI->>A: POST /v1/actions/disk-stress/revert
    A->>N: stop stress-ng, remove DATA_DIR/rmqdiag-stress
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--set workers=2` (1 to 16), `--set bytes=512m`. The agent writes only inside its `--data-dir`. **Needs.** `stress-ng`.

**Checks.** The common table, plus: **The disk load noticeably slowed the broker** (warning): fsync time at least 20 ms and 4 times the baseline, or iowait of 20% or more (check the disk IOPS headroom and the publisher confirms policy of the applications).

## `cpu-stress`

CPU starvation of a broker host.

```bash
rmqdiag scenario run cpu-stress --node rabbit@rmq-02 --set load_pct=100 --execute
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot (CPU, load)
    CLI->>A: POST /v1/actions/cpu-stress (workers, load_pct, ttl)
    A->>N: stress-ng --cpu WORKERS --cpu-load PCT --timeout 1h (background)
    Note over N: the processors are busy, the broker competes for CPU
    loop every --interval for --hold
        CLI->>AG: snapshot
    end
    CLI->>A: POST /v1/actions/cpu-stress/revert
    A->>N: stop stress-ng
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Parameters.** `--set workers=0` (0: one worker per CPU), `--set load_pct=100` (1 to 100). **Needs.** `stress-ng`. **Checks.** The common table, plus: **The host CPU was almost fully busy** (info): the CPU peak reached 90% (the load had an effect).

## `disk-alarm`

The free-disk alarm: the limit is raised above the real free space, the broker raises the alarm and blocks publishers. Shows how applications behave when publishing is blocked.

```bash
rmqdiag scenario run disk-alarm --node rabbit@rmq-02 --execute --hold 2m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot (free disk space, current limit)
    CLI->>A: POST /v1/actions/disk-alarm (limit = free space + 1 GiB, restore = current limit, ttl)
    A->>N: rabbitmqctl set_disk_free_limit LIMIT
    Note over N: disk alarm: publishing connections are blocked
    loop every --interval for --hold
        CLI->>AG: snapshot (alarm, blocked connections)
    end
    CLI->>A: POST /v1/actions/disk-alarm/revert
    A->>N: rabbitmqctl set_disk_free_limit ORIGINAL_LIMIT
    Note over N: the alarm clears, publishers are unblocked
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Checks.** The common table, plus: **The alarm did not trigger** (warning): no alarm in any snapshot (check the action output and the RabbitMQ version); **There was an alarm, but no blocked connections are visible** (info): the broker blocks only publishers, nobody published during the hold; **The alarm remained** (critical, in the common table).

## `memory-alarm`

The memory alarm: the high watermark is lowered below the real usage.

```bash
rmqdiag scenario run memory-alarm --node rabbit@rmq-02 --execute --hold 2m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node

    CLI->>AG: baseline snapshot (memory limit)
    CLI->>A: POST /v1/actions/memory-alarm (limit = 1 MiB absolute, restore = current limit, ttl)
    A->>N: rabbitmqctl set_vm_memory_high_watermark absolute 1048576
    Note over N: memory alarm: publishing connections are blocked
    loop every --interval for --hold
        CLI->>AG: snapshot (alarm, blocked connections)
    end
    CLI->>A: POST /v1/actions/memory-alarm/revert
    A->>N: rabbitmqctl set_vm_memory_high_watermark absolute ORIGINAL_LIMIT
    Note over N: the alarm clears, publishers are unblocked
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Checks.** The same as `disk-alarm`.

## `connection-storm`

All client connections of one node are dropped at once. Shows how fast and how evenly the clients reconnect, and whether they come back to that node. There is nothing to undo: the recovery step is empty and the settle phase shows whether the clients came back on their own.

```bash
rmqdiag scenario run connection-storm --node rabbit@rmq-02 --execute --settle 3m
```

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant AG as Agents
    participant A as Agent
    participant N as Node
    participant C as Client applications

    CLI->>AG: baseline snapshot (connections per node)
    CLI->>A: POST /v1/actions/close-connections (node)
    A->>N: rabbitmqctl close_all_connections "rmqdiag dr: connection storm"
    N--xC: connections closed
    C->>N: reconnect, on this node or on the others
    loop every --interval for --hold
        CLI->>AG: snapshot (connections and consumers)
    end
    Note over CLI,A: no revert: nothing to undo
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
```

**Checks.** The common table; the interesting findings are **Clients did not reconnect**, **Some consumers did not return**, **Clients were affected during the fault** (the depth and duration of the dip) and **Clients did not return to the node** (long-lived connections stayed on the other nodes).
