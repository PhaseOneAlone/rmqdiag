# rmqdiag — RabbitMQ diagnostics

The tool checks how a RabbitMQ cluster works and how applications use it, runs degradation scenarios (for example `drain`/`revive` of a node) and builds a report of what happened.

- **`rmqdiag`** — the CLI, the main tool: collects data, finds problems, runs scenarios, builds HTML reports.
- **`rmqdiag-agent`** — an agent on every RabbitMQ host: gives the CLI a snapshot of the broker (management API) and of the host (CPU, iowait, load, memory, disk) and, with `--allow-actions`, runs allowlisted actions (`drain`, `revive`, `await-quorum`, `rebalance`, `trace-on`).

The architecture, the life of a scenario and the safety model are described in [How it works](#how-it-works); every scenario has its own sequence diagram in [docs/scenarios.md](docs/scenarios.md).

Tested on RabbitMQ 4.4, 4.3, 4.2 (quorum queues) and 3.13 (mirrored classic queues), three-node clusters. Not tested in Kubernetes: the management API endpoints are the same, but `drain`/`revive` must run where `rabbitmq-upgrade` is available.

## How it works

```mermaid
flowchart TB
    subgraph OP["Operator machine"]
        direction TB
        CLI["rmqdiag CLI<br/>status, analyze, snapshot, watch,<br/>scenario, dr, report"]
        PRB["Probe (part of the CLI)<br/>publisher with confirms,<br/>consumer with acks"]
        OUT["Output<br/>text, JSON,<br/>single-file HTML report"]
        CLI --- PRB
        CLI --> OUT
    end

    subgraph AGS["Agents: one on every RabbitMQ host"]
        direction TB
        AG1["rmqdiag-agent :9419<br/>on host 1"]
        AG2["rmqdiag-agent :9419<br/>on hosts 2 .. N"]
    end

    subgraph CL["RabbitMQ cluster"]
        direction TB
        N1[("node 1")]
        N2[("nodes 2 .. N")]
        N1 <-->|"cluster traffic<br/>epmd 4369, distribution 25672"| N2
    end

    CLI -->|"HTTP + bearer token<br/>GET snapshot, POST actions,<br/>GET and DELETE faults"| AGS
    AGS -->|"each agent serves the node on its own host:<br/>management API :15672 (read-only user), metrics :15692,<br/>/proc and disk, allowlisted commands: rabbitmq-upgrade, rabbitmq-queues,<br/>rabbitmqctl, systemctl, iptables, tc, stress-ng"| CL
    PRB -->|"AMQP :5672<br/>like an ordinary application"| CL
```

The CLI talks to RabbitMQ only through the agents (the management API on the agent's own host), except for the **probe**, which connects over AMQP like an ordinary application. The agent never runs anything the client sends: the CLI names an action from a fixed list and passes validated parameters.

| Agent endpoint | Purpose |
|---|---|
| `GET /healthz` | liveness, no token needed |
| `GET /v1/info` | node name, host name, host addresses, available actions and tools, injected faults |
| `GET /v1/snapshot?scope=all\|broker\|host\|metrics\|network\|view` | broker state (management API: overview, nodes, queues, connections, channels, consumers, federation links, shovels, federation-upstream and shovel parameters without their URIs, listeners, feature flags), host state (`/proc`: CPU, iowait, load, memory, TCP sockets by state, kernel settings of the connections; the clock from the kernel; disk), the round trip time to the other nodes (`network`), the nodes the node sees running (`view`) and metrics (the `rabbitmq_prometheus` plugin: counters, gauges and rates over the last 30 seconds) |
| `GET /v1/healthchecks?cert_days=N&port=P` | the RabbitMQ health checks of the node of the agent (alarms, listeners, virtual hosts, certificates, quorum and mirror safety) |
| `GET /v1/dist` | the bytes the node has sent to and received from each other node over the Erlang distribution, read when asked (`rabbitmq_prometheus`) |
| `GET /v1/raft?vhost=V&queue=Q` | the Raft state of named quorum queues on the node (commit latency and indexes, from the detailed view of the `rabbitmq_prometheus` plugin) |
| `POST /v1/actions/NAME` | run an allowlisted action (`drain`, `revive`, `node-stop`, `net-partition`, ...) |
| `POST /v1/actions/NAME/revert` | undo a fault |
| `GET /v1/faults`, `DELETE /v1/faults` | list injected faults, remove all of them |

### Collecting a snapshot

Every `status`, `analyze` and `snapshot` call, and every sample during a scenario, works like this:

```mermaid
sequenceDiagram
    participant CLI as rmqdiag
    participant A1 as Agent 1
    participant A2 as Agent 2
    participant M as Management API of node 1

    par every agent, in parallel
        CLI->>A1: GET /v1/snapshot?scope=host
        A1-->>CLI: CPU, iowait, load, memory, disk
    and
        CLI->>A2: GET /v1/snapshot?scope=host
        A2-->>CLI: CPU, iowait, load, memory, disk
    end
    par every agent, in parallel
        CLI->>A1: GET /v1/snapshot?scope=metrics
        A1-->>CLI: counters, gauges, rates (from the background scrapes of :15692)
    and
        CLI->>A2: GET /v1/snapshot?scope=metrics
        A2-->>CLI: counters, gauges, rates
    end
    CLI->>A1: GET /v1/snapshot?scope=broker
    A1->>M: overview, nodes, queues, connections, channels, consumers, federation
    M-->>A1: JSON
    A1-->>CLI: cluster, nodes, queues, connections, consumers
    Note over CLI,A2: The agent that served the broker view last time is asked first.<br/>If its node does not answer (maintenance, stopped), the next agent is asked.<br/>The result is one merged snapshot.
```

The analyzer turns a snapshot into findings (rules in `analyzer.DefaultRules`), each with evidence and a "what to do" hint.

### Life of a scenario

```mermaid
sequenceDiagram
    actor Op as Operator
    participant CLI as rmqdiag
    participant AG as Agents
    participant PR as Probe

    Op->>CLI: scenario run NAME --execute
    Note over CLI,AG: Preflight. Nothing is changed yet.
    CLI->>AG: baseline snapshot
    CLI->>CLI: check preconditions of the scenario
    opt --probe-addrs is given
        CLI->>PR: start publisher and consumer on a temporary queue
        CLI->>AG: second baseline snapshot (now includes the probe traffic)
    end
    Note over CLI,AG: Phase inject
    CLI->>AG: inject the fault (action and TTL)
    Note over CLI,AG: Phase hold
    loop every --interval for --hold
        CLI->>AG: snapshot
    end
    Note over CLI,AG: Phase recover. Always runs: after an error, after Ctrl+C.
    CLI->>AG: revert the fault
    Note over CLI,AG: Phase settle
    loop every --interval for --settle
        CLI->>AG: snapshot
    end
    CLI->>PR: stop, collect stalls, losses, duplicates
    CLI->>CLI: analyzer on the hold and settle snapshots, scenario checks, recommendations
    CLI-->>Op: text, JSON run record, HTML report
```

```mermaid
stateDiagram-v2
    [*] --> before: preflight passed
    before --> inject
    inject --> hold: injected
    inject --> recover: injection failed
    hold --> recover: hold elapsed, error or Ctrl+C
    recover --> settle: reverted
    recover --> analyze: revert failed or interrupted
    settle --> analyze
    analyze --> [*]: report
```

`before`, `hold` and `settle` are the three columns of the "before / end of hold / end of observation" table in the report; every sample taken in between feeds the time charts. The recovery phase runs on a context detached from `Ctrl+C` and is limited to 10 minutes. If it fails, the command exits with an error and the run record still contains everything collected.

### Recording over time

```mermaid
sequenceDiagram
    actor Op as Operator
    participant CLI as rmqdiag watch
    participant AG as Agents
    participant F as Recording (JSON file)

    Op->>CLI: watch --interval 10s --duration 30m
    loop every --interval until --duration is over or Ctrl+C
        CLI->>AG: snapshot (broker, host, metrics), as in "Collecting a snapshot"
        AG-->>CLI: one merged snapshot
        CLI->>CLI: sample = gauges + rates<br/>(growth of the counters since the previous sample,<br/>divided by the time between the scrapes)
        CLI->>F: rewrite the file (after the first sample, then less and less often)
        CLI-->>Op: one line per sample
    end
    CLI->>CLI: analyzer on the last snapshot
    CLI->>F: final write
    CLI-->>Op: min / average / max, findings, HTML report with charts
```

A snapshot that fails (an agent does not answer in time) becomes a sample with an error and a gap in the charts; the recording goes on.

### What stops a fault from staying on a host

A request to run an action (`POST /v1/actions/NAME`) passes these checks in this order:

| # | Check | Rejected with |
|---|---|---|
| 1 | a valid bearer token (when the agent has a token) | 401 |
| 2 | actions are enabled (`--allow-actions`) | 403 |
| 3 | `NAME` is in the fixed allowlist | 404 |
| 4 | destructive actions only: `--dr-mode` is on and the host name matches `--dr-host-pattern` | 403 |
| 5 | the TTL is at most 1 hour | 400 |
| 6 | the same fault is not already injected and no other action is running | 409 |
| 7 | the parameters are valid (numbers in range, IP addresses, ports, enums) | 400 |

An accepted fault is recorded in the agent's table and lives until one of three things happens:

```mermaid
flowchart LR
    INJ["inject: run the fixed steps"] --> REC["fault recorded,<br/>TTL timer started"]
    REC -->|"the CLI sends revert"| DONE["revert steps run,<br/>fault removed"]
    REC -->|"rmqdiag dr abort"| DONE
    REC -->|"TTL expires, the CLI is gone"| DONE
    DONE -->|"revert failed"| KEEP["the fault stays on record,<br/>is retried every minute,<br/>shows in dr status"]
```

- **Token.** A shared secret in `Authorization: Bearer`, compared in constant time. Without a token the agent listens on `127.0.0.1` only.
- **Allowlist.** Actions are off by default (`--allow-actions`). The list is fixed, parameters are validated (numbers in range, IP addresses, ports, enums), root commands go through the `sudo -n` allowlist `deploy/rmqdiag-sudoers`.
- **DR guard.** Destructive actions additionally need `--dr-mode` and a host name that matches `--dr-host-pattern`, so a wrong address in the CLI config cannot hit another environment.
- **Preconditions.** The CLI refuses to start when quorum would be lost, an alarm is active, a node is draining or the cluster is already degraded.
- **Guaranteed recovery.** The runner always calls the recovery step, even on `Ctrl+C`.
- **Dead-man switch.** Every fault has a TTL (`--hold` + `--settle` + 3 minutes, at most 1 hour). If the CLI disappears, the agent removes the fault itself. `rmqdiag dr status` shows what is injected, `rmqdiag dr abort` removes everything.

### The probe: the application's point of view

Cluster metrics say what the broker thinks; the probe measures what an application would see. It is part of the CLI and connects over AMQP to `--probe-addrs` with its own user (`RMQDIAG_PROBE_USER`, `RMQDIAG_PROBE_PASSWORD`), creates a durable test queue `rmqdiag.probe.<random>` and deletes it at the end.

```mermaid
sequenceDiagram
    participant P as Publisher
    participant Q as Test queue
    participant C as Consumer
    participant R as Recorder

    loop at --set rate messages per second
        P->>R: attempt N
        P->>Q: publish N (confirm mode)
        alt confirmed
            Q-->>P: ack
            P->>R: confirmed N
        else rejected by the broker
            Q-->>P: nack
            P->>R: rejected N
        else no confirm within 5 s
            P->>P: reconnect and publish N again
        end
        Q->>C: deliver N
        C->>R: delivered N
        C->>Q: ack
    end
    Note over R: publish stall = a message waited 1 s or more for its confirm<br/>consumption gap = 2 s or more without deliveries while confirmed messages were waiting<br/>lost = confirmed but never delivered, duplicate = delivered twice<br/>also: latency percentiles, reconnects, connection errors
```

The probe result goes into the run record, into the "Application view" section of the report and into the recommendations.

## Installation

Archives `rmqdiag_<version>_<os>_<arch>.tar.gz` are attached to [Releases](../../releases): the Linux ones contain `rmqdiag`, `rmqdiag-agent` and the `deploy/` directory, the macOS ones only `rmqdiag`. Verify the checksum:

```bash
shasum -a 256 -c SHA256SUMS --ignore-missing
```

## Installing the agent on a RabbitMQ host

1. A read-only management API user. The `monitoring` tag is not enough: without vhost permissions queues are not visible in the API, so grant empty permissions on every vhost (they give no access to messages):
   ```bash
   rabbitmqctl add_user rmqdiag '<password>'
   rabbitmqctl set_user_tags rmqdiag monitoring
   rabbitmqctl set_permissions -p / rmqdiag '' '' ''      # repeat for every vhost
   ```
   With the `policymaker` tag as well, rmqdiag also checks the `ack-mode` of federation upstreams and shovels. The tag lets the user change policies and parameters, and the parameters carry the passwords of their URIs: rmqdiag keeps only the hosts.
2. The binary and the environment (secrets only in `agent.env`; they never appear in code or in process arguments):
   ```bash
   install -m 0755 rmqdiag-agent /usr/local/bin/
   install -d -o rabbitmq -g rabbitmq -m 0750 /etc/rmqdiag
   install -o rabbitmq -g rabbitmq -m 0600 deploy/agent.env.example /etc/rmqdiag/agent.env   # fill in the values
   install -m 0644 deploy/rmqdiag-agent.service /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now rmqdiag-agent
   curl -s http://127.0.0.1:9419/healthz
   ```
3. Close port 9419 in the firewall for everyone except the machine that runs the CLI. The token travels in clear text over HTTP: outside a trusted network enable TLS (`--tls-cert`, `--tls-key`, and `--ca-file` in the CLI) or go through an SSH tunnel to `127.0.0.1:9419`.

**Metrics (optional, recommended).** Enable the plugin once on every node: `rabbitmq-plugins enable rabbitmq_prometheus`. The agent reads `http://127.0.0.1:15692/metrics` itself every 10 seconds and keeps a short history, so the very first `rmqdiag status` already shows rates over the last 30 seconds: published, confirmed, delivered, acknowledged, redelivered and unroutable messages per second, connection and channel churn, I/O and `net_ticktime`. Only the agent reads the port, nothing needs opening in the firewall. Without the plugin the agent works as before and the analyzer says so in an informational finding; `--prometheus-url ''` switches the collection off, `--prometheus-url` points the agent elsewhere (for example at a port-forward).

**Host network and links.** On Linux the agent also reads, from `/proc`, the TCP sockets of the host by state (established, `TIME_WAIT`, `CLOSE_WAIT`), the connections waiting in the accept queue of a listening port, the kernel counters of connections dropped because that queue was full and of retransmitted segments, and the settings the connections depend on (`net.core.somaxconn`, `tcp_max_syn_backlog`, `tcp_fin_timeout`, the keepalive timers, `ip_local_port_range`); whether the kernel thinks its clock is synchronised comes from `adjtimex`. Every `--link-interval` (15 seconds by default, `0` switches it off) the agent opens a few TCP connections to the distribution port of every other running node: opening one takes one round trip, so the min, median and max show the latency of the link and a failed connection shows loss or an unreachable node. The agent measures in the background and hands the last result over, so a snapshot is not slowed down; the connections only open and close and leave nothing in the broker log. The findings (`host-*`, `listener-backlog`, `node-link-latency`, `node-link-loss`) use the thresholds of the RabbitMQ networking and clustering guides: the round trip under 1 ms is a LAN, 1-10 ms is typical of availability zones, 10-100 ms is viable across data centers, above 100 ms or with visible loss is not recommended for clustering.

The agent runs as the `rabbitmq` user so that `rabbitmq-upgrade` and `rabbitmq-queues` can read the Erlang cookie. Without a token the agent listens only on `127.0.0.1` and refuses to start on any other address. Actions are enabled with `--allow-actions` (commented out in the unit) and also require a token. The list of actions is fixed and their arguments are validated: the client never sends a command line.

For a broker that is not on a VM (for example in Kubernetes) run the agent next to `kubectl port-forward` to the management API: `rmqdiag-agent --mgmt-url http://127.0.0.1:15672 --no-host-metrics`. There will be no host metrics and no actions, only the broker state.

## CLI quick start

The token and the agent addresses:

```bash
install -d -m 0700 ~/.rmqdiag && printf '%s' '<token>' > ~/.rmqdiag/token && chmod 600 ~/.rmqdiag/token
cp deploy/rmqdiag.example.json rmqdiag.json        # edit the agent addresses
```

The same can be passed with flags: `--agent [name=]http://host:9419` (repeatable), `--token-file`, or the variables `RMQDIAG_TOKEN` and `RMQDIAG_CONFIG`.

```bash
rmqdiag status   --config rmqdiag.json                        # nodes, hosts, totals, top findings
rmqdiag analyze  --config rmqdiag.json --html report.html     # all findings + HTML report
rmqdiag snapshot --config rmqdiag.json -o before.json         # save a snapshot
rmqdiag analyze  --from before.json                           # analyze a saved snapshot without a cluster
rmqdiag status   --config rmqdiag.json --fail-on critical     # exit code 3 on critical findings (for monitoring)
rmqdiag watch    --config rmqdiag.json --duration 30m         # record rates, backlog and connections over time
```

| Command | What it does |
|---|---|
| `status` | short cluster state, message rates per node and the five top findings |
| `analyze` | findings with evidence and a "what to do" hint; `--html`, `--format json`, `--from`, `--fail-on` |
| `snapshot` | cluster snapshot as JSON |
| `watch` | record the cluster over time (rates, backlog, connections, memory) to JSON and an HTML report with charts |
| `health` | the RabbitMQ health checks on every node: alarms, listeners, virtual hosts, certificates, is it safe to stop the node |
| `tolerance` | how many nodes may stop and what each node takes with it: queues that stop or lose their margin, queues without replicas, the metadata |
| `layout` | the workload of the cluster on 3, 5, 7 or 9 nodes and other numbers of replicas: tolerance, what stops when more nodes stop, the load of a node, federation |
| `apps` | applications and the broker: connections, publishers and consumers grouped by application, the queues and who reads them, the exchanges |
| `links` | the nodes among themselves: round trip, traffic, partitions, distribution buffers |
| `runtime` | the Erlang VM of every node and the metadata store: schedulers against the CPU quota, emulator flags, Khepri |
| `trace route` | where a message goes: exchanges, bindings, dead-lettering, shovels, federation, from the configuration |
| `trace live` | real messages through the firehose: published where, routed to which queues, delivered to whom |
| `trace message` | the head of a queue and the past of its messages: dead-lettering (`x-death`), shovels |
| `trace probe` | publish marked probe messages and follow them: confirm time, returns, queues, consumers |
| `federation` | federation links, policies without a link, the backlog of downstream clusters, shovels |
| `bench` | load test: rising rates through test queues, the rate the cluster sustains and what limits it; `--replicas` compares the cost of 3, 5 or 7 replicas |
| `scenario list` / `scenario run` | degradation scenarios |
| `report --from file.json` | HTML report from a snapshot, a scenario run record, a recording, a bench or the JSON of a trace command |

Exit codes: `0` — done, `1` — error, `2` — invalid arguments, `3` — findings at or above `--fail-on`. The management API statistics refresh about every 5 seconds, so a snapshot interval below `5s` brings no new data.

## Health checks (`health`)

`rmqdiag health` asks every node the health checks of RabbitMQ itself (the management API, `/api/health/checks/...`), in the order of the monitoring guide: alarms in the cluster and on the node, the AMQP listener (and any port you name with `--port`), virtual hosts, certificates that expire within `--cert-days` (30 by default) and, last, whether it is safe to stop the node: no quorum queue (and no metadata store) loses its quorum, no unsynchronised mirror loses messages. A check is answered by the node the agent sits on, so the report is per node.

```bash
rmqdiag health --config rmqdiag.json                          # every node
rmqdiag health --config rmqdiag.json --node rabbit@rmq-02     # before stopping it
rmqdiag health --config rmqdiag.json --port 5672 --cert-days 60 --format json
```

A check is `ok`, `FAILED` (RabbitMQ says it does not pass, with the alarms, queues or virtual hosts it names), `skipped` (this RabbitMQ has no such check: 4.0 removed mirrored queues) or `ERROR` (it could not be run: the node does not answer, wrong login). Exit code `0` — all passed, `1` — some check could not be run, `3` — some check failed. The scenarios that stop, kill or cut off a node run the same quorum checks as a precondition and refuse a node that RabbitMQ calls critical, unless `--set allow_quorum_loss=true` ([details](docs/scenarios.md#common-preconditions-and-findings)). Agents of earlier versions have no health checks and are reported as such.

## Fault tolerance (`tolerance`)

`rmqdiag tolerance` reads the cluster and stops nothing. It says how many nodes, any of them, may stop now and with every node up, and for each node (and each host with several nodes) what its loss does: the connections that are closed, the quorum queues and streams that stop or are left without margin, the queues without replicas that become unavailable, the metadata (Khepri needs a majority of all the nodes), the federation links that restart elsewhere and the classic upstream queues that go down. For any k nodes it goes through every set of k: how many sets stop queues, the mean and the worst share. With agents it also shows how far the followers of quorum queues are behind. `--without` takes away several nodes at once, `--expect N` exits with `3` when fewer than `N` may stop.

```bash
rmqdiag tolerance --config rmqdiag.json --without rmq-02,rmq-03
```

## Cluster layouts (`layout`)

`rmqdiag layout` lays the queues, connections and federation links of the cluster on other numbers of nodes (`--nodes 3,5,7,9`) and replicas (`--replicas 3,5`), with the members placed evenly, and compares the layouts: how many nodes may stop, the share of the queues that stop when more do, the most one node carries, and what it means for federation. It is a model: nothing is moved. `--expect N` names the tolerance wanted, `--khepri` counts the metadata as Khepri for a cluster that moves to it.

```bash
rmqdiag layout --config rmqdiag.json --nodes 3,5,7,9 --replicas 3,5 --expect 2 --html layout.html
```

## Applications and the broker (`apps`)

`rmqdiag apps` groups the connections of the broker into applications and shows what each of them does: connections, channels, consumers, the rates of its publishers and consumers, the prefetch of its consumers, and the nodes it connects to. Next to that come the queues with the applications that read them and the exchanges that carry messages. An application is the connections with the same user and the same connection name once the number of the instance is cut off (`billing-service-0` and `billing-service-1` are one, so are the pods of a Kubernetes deployment and Spring connection factories); connections that do not name themselves are grouped by the client library and the host. `--by user|host|connection` changes the grouping, `--top` the number of rows, `--html` writes a page, `--format json` the data; `--from` reads a saved snapshot.

```bash
rmqdiag apps --config rmqdiag.json
rmqdiag apps --config rmqdiag.json --by user --top 50 --html apps.html
```

The management API does not tell which exchange a channel publishes to (the list of publishes of a channel stays empty), so a publisher is shown by its rates and an exchange by its own. A consumer that must acknowledge and has no prefetch limit is marked `!` and is the finding `consumer-prefetch`. The general HTML report has the busiest applications as a short table.

## The route of a message (`trace route`)

`rmqdiag trace route` shows where a message goes. It follows it from the place where it enters, an exchange (`--exchange NAME`, the default exchange is `--exchange ''`) with a routing key (`--key`) and, for a headers exchange, the headers of the message (`--header name=value`, repeatable), or a queue it is already in (`--queue NAME`), through the bindings of the exchanges (direct, fanout, topic and headers; an exchange bound to an exchange; the alternate exchange), the dead-lettering of the queues (the dead-letter exchange and routing key from the arguments and the policies, for the reasons `expired`, `maxlen`, `delivery_limit` and `rejected`), and the shovels that read an exchange or a queue. The federation links that feed an exchange or a queue are shown next to it. The result is a tree, with the queues where the message ends listed at the bottom.

```bash
rmqdiag trace route --config rmqdiag.json --exchange orders --key order.created
rmqdiag trace route --config rmqdiag.json --exchange events --header kind=invoice --header region=eu
rmqdiag trace route --config rmqdiag.json --queue orders.new
rmqdiag trace route --config rmqdiag.json --exchange orders --key order.created --save topology.json
rmqdiag trace route --from topology.json --exchange orders --key order.created --format json
```

The route is read from the configuration, nothing is observed: every step is `inferred`. A step the configuration does not decide is marked `?` (`unknown`): the bindings of a headers exchange when no `--header` was given, the queues of a hash exchange (the message goes to one of them), a shovel that delivers to another broker (the tree ends there). The findings name the places where a message is lost: no binding takes it (`route-unroutable`), a queue dead-letters to an exchange that does not exist (`route-dead-letter-exchange-missing`), a queue has a TTL or a length limit and no dead-letter exchange (`route-no-dead-letter`), a shovel or a federation link on the route is not running, a queue is down, the exchanges lead back to each other (`route-loop`), the route ends in a queue nobody reads. `--save` keeps the topology that was read, so that other messages can be followed later without a cluster (`--from`); `--fail-on` gives an exit code for scripts. More in [docs/trace.md](docs/trace.md).

`rmqdiag trace live` follows real messages: it turns the firehose of a vhost on for every node through the agents (with a time limit, after which an agent turns it off by itself), reads the copies for `--duration`, turns it off and shows per message where it was published, with which key and by whom, which queues the broker put it into, which consumer got it and where a shovel moved it next; every such step is `confirmed`, and a message that went nowhere is the finding `trace-unroutable`. Without `--execute` only the checks and the plan run; the copies are read with the probe credentials. More in [docs/trace.md](docs/trace.md#real-messages-trace-live).

```bash
rmqdiag trace live --config rmqdiag.json --probe-addrs rmq-01:5672 --duration 30s --execute
```

`rmqdiag trace message` reads the head of a queue (`basic.get`, put back in order) and shows what the messages carry about their past: where they were dead-lettered and why (`x-death`), which shovels moved them (`x-shovelled`). Quorum queues are refused: every read counts toward their delivery limit. More in [docs/trace.md](docs/trace.md#the-past-of-a-message-trace-message).

`rmqdiag trace probe` publishes probe messages (publisher confirms and `mandatory`) and follows them with the firehose: how long the broker took to confirm, whether it returned the probe because no queue takes it, which queues it went to, which consumer got it and how fast. A probe is a real message, marked (`x-rmqdiag-probe`, message id `rmqdiag-probe-...`) and expiring after 5 minutes; the plan lists who will get it before anything is sent. More in [docs/trace.md](docs/trace.md#probe-messages-trace-probe).

`rmqdiag federation` shows how the cluster exchanges messages with others: the federation links with their state and error, the exchanges and queues a federation policy applies to but that have no link (a misspelled upstream), the queues that downstream clusters drain here (their backlog), and the shovels with their state and the backlog of their source queue. More in [docs/trace.md](docs/trace.md#federation-and-shovels-federation).

All of them write a self-contained HTML page with `--html FILE`: the route as a tree, the copies of each message in time order, the probes with their confirms.

## Load test (`bench`)

`rmqdiag bench` publishes and consumes test messages through queues of its own (`rmqdiag-bench-<id>-N`, deleted at the end) in steps of rising rate, and stops at the first step that fails: the publishers reach less than 90% of the rate, p99 of the confirms is above `--max-p99`, the consumers fall behind, or the broker refuses or blocks a publish. The result is the rate the cluster sustained and, for the step that failed, the likely limit: a resource alarm, the CPU of the machine that runs the bench, flow control, the CPU or the disk of a node, the Raft commit latency, the distribution buffer, the consumers, the window of confirms, or queues that cannot go faster. The broker side comes from the agents halfway through every step; without agents the bench measures from the client side only. Queue `k` is declared through host `k` of `--probe-addrs`, so the leaders spread over the nodes. Without `--execute` only the plan is shown.

```bash
rmqdiag bench --config rmqdiag.json --probe-addrs rmq-01:5672,rmq-02:5672,rmq-03:5672 \
  --queues 3 --producers 9 --consumers 6 --rates 5000,20000,40000 --execute --html bench.html
```

`--replicas 3,5,7` runs the same steps once for each number of replicas of the quorum queues (`x-quorum-initial-group-size`) and compares them: the rate each sustained, how many nodes may stop, and at the highest rate every run carried the latency, the bytes the nodes sent to each other per message and the CPU of the nodes. RabbitMQ puts at most one replica on a node, so the bench refuses more replicas than running nodes and reports the replicas the queues really had.

## The nodes among themselves (`links`)

`rmqdiag links` shows how every node sees every other node: the round trip time that the agents measure to the distribution port, the bytes per second that flow between the two (the cluster links of the management API), the state of the Erlang distribution link and the bytes waiting to be sent (the `rabbitmq_prometheus` plugin; the inter-node communication buffer is 128 MB by default, and when it is full the nodes log `busy distribution port`), the partitions each node reports, and what the nodes have to agree on (`net_ticktime`, the versions). The findings are `dist-buffer`, `dist-link-state` and the node-link findings.

```bash
rmqdiag links --config rmqdiag.json
rmqdiag links --config rmqdiag.json --html links.html
```

## The Erlang VM and the metadata store (`runtime`)

`rmqdiag runtime` shows how the Erlang VM of every node is set up: the schedulers against the CPUs the node may use (the CPU quota of its cgroup and its affinity), the emulator flags of the `beam.smp` process (busy waiting, scheduler binding, the inter-node buffer `+zdbbl`), the process limit and `net_ticktime`. It also shows the metadata store: Khepri (always from 4.3, on 4.0-4.2 with the `khepri_db` feature flag) or Mnesia, and for Khepri the Raft member of every node (term, commit and applied index, how far it is behind, the elections it started). The schedulers and Khepri need the `rabbitmq_prometheus` plugin. The flags, the quota and the affinity need an agent on the host of the node; in containers, the agent runs in the container of the node.

The findings are `runtime-schedulers`, `runtime-defaults-lost`, `runtime-binding-shared`, `runtime-busy-wait`, `runtime-dist-buffer`, `runtime-flags-differ`, `runtime-cores-uneven`, `metadata-raft-behind` and `metadata-elections`. Without `+S` the Erlang VM takes the CPU quota it finds when the node starts and rounds it down (1.5 CPUs give one scheduler). It does not follow a quota changed later. `RABBITMQ_SERVER_ERL_ARGS` replaces the flags RabbitMQ sets itself, while `RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS` adds to them. Nodes in containers on one machine all bind their schedulers to the same cores; the agent tells such nodes by the boot id of the kernel.

The agent beside a node also measures, over up to 30 s, how busy every scheduler thread and every CPU of the node is. Under partial load the VM keeps the work on as few schedulers as it can (the compaction of load, `+scl`, on by default), and RabbitMQ binds the schedulers to cores (`+stbt db`, since 3.6.4), so the first CPUs run hot and the rest idle. This costs nothing while the hot CPUs have room; `+sub true` in `RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS` or `RABBITMQ_SCHEDULER_BIND_TYPE=u` spreads the load. On RabbitMQ 3.13 with mirrored classic queues (a node on 3 CPUs, 500 msg/s over 4 queues) the defaults left the CPUs 16/3/3% and 26/24/11% busy in two runs, and both remedies evened them; at 2000 msg/s over 8 queues every variant was even, and the defaults gave the lowest p99 of the confirms (32-39 ms against 85-90 ms with `+sub true`). A CPU at its limit is another matter: a classic queue, mirrored or not, is one Erlang process and runs on one scheduler at a time.

On a 3-node RabbitMQ 4.4 cluster in docker (3 nodes on 4 CPUs), the emulator flags moved the throughput of quorum queues by no more than the noise between runs; what mattered was the number of schedulers (one per node gave a third of the rate). Without binding the nodes used about 8% less CPU, and busy waiting used 5-13% more for no gain. A lower `net_ticktime` shortened only the wait for a confirm in flight to a node that was cut off (64 s at 60, 16 s at 15); new publishes and queue declarations resumed in about 10 s either way.

```bash
rmqdiag runtime --config rmqdiag.json
rmqdiag runtime --config rmqdiag.json --html runtime.html
```

## Recording over time (`watch`)

`status` and `analyze` show one moment. `watch` takes a snapshot every `--interval` (default 10 s, at least 1 s) for `--duration` (default 5 m, `0` means until Ctrl+C) and keeps what changes: connections, consumers, messages ready and unacknowledged, message rates, connection and channel churn, memory per node and the ten fullest queues. It prints a line per sample, saves the recording as JSON and builds an HTML report with charts and a min / average / max table.

```bash
rmqdiag watch --config rmqdiag.json                                           # 5 minutes, every 10 s
rmqdiag watch --config rmqdiag.json --interval 5s --duration 30m --out peak.json
rmqdiag report --from peak.json --html peak.html                              # the report again, without the cluster
```

- The rates (published, confirmed, delivered, acknowledged, redelivered and unroutable messages, new connections and channels, per second) come from the Prometheus metrics that the agents read. A rate is the growth of a counter between two samples divided by the time between the scrapes, so a short burst shows up as a burst and not as a 30-second average. The first sample has no rates: there is nothing to compare with, and the first rates come with the next scrape of an agent. A restarted node starts over. Without the `rabbitmq_prometheus` plugin the recording still has the gauges and the management API rates, and the report draws the coarse publish and delivery chart instead.
- The agents scrape every 10 seconds by default: with a shorter `--interval` the rates stay the same until the next scrape.
- The file is rewritten while the recording grows (after the first sample, then less and less often), so Ctrl+C, a crash or a lost terminal costs little; an unwritable destination stops the recording at once. Ctrl+C ends the recording normally and builds the report.
- `--fail-on` works as in `status` and checks the findings on the last snapshot. `--no-html` skips the report.

## Scenario `node-drain-revive`

Puts a node into maintenance mode (`rabbitmq-upgrade drain`), holds it, returns it (`revive`) and watches the cluster: how clients and consumers survive planned maintenance, and whether they and the queue leaders come back to the node.

```bash
# 1. Dry run: preconditions on the live cluster and the plan
rmqdiag scenario run node-drain-revive --node rabbit@rmq-02 --config rmqdiag.json

# 2. Run (agents must be started with --allow-actions)
rmqdiag scenario run node-drain-revive --node rabbit@rmq-02 --config rmqdiag.json \
    --execute --hold 2m --settle 3m --html drain.html --json drain.json
```

- Without `--execute` nothing changes. The run refuses to start if the node is not found or not running, the cluster has fewer than two running nodes, there is a memory or disk alarm, some node is already draining, or the agent does not allow the action.
- `revive` always runs: on a `drain` error, on `Ctrl+C`, on a lost connection. If the rollback fails, the command exits with an error and prints the command to run by hand.
- A draining node stops answering the management API, so the broker data during the drain comes from the agents of the other nodes.

The report contains the findings, the steps, a "before / end of hold / end of observation" table and time charts (connections and leaders per node, consumers, messages, rate). With the `rabbitmq_prometheus` plugin the rate charts and the table use the broker's own counters: published, delivered, acknowledged and redelivered messages, the published rate per node (traffic moving away from the drained node) and connection churn. Example findings of a real run on a three-node cluster under load:

```
[WARNING ] Clients were affected during the drain — rabbit@rmq3
    · connections: fell from 15 to 9, below normal for 30s
[WARNING ] Clients did not return to the node after revive — rabbit@rmq3
    · connections on the node before: 6
    · at the end of the observation: 1
[WARNING ] Quorum queue leader skew — rabbit@rmq1
    · rabbit@rmq1: 9 leaders, rabbit@rmq2: 4 leaders, rabbit@rmq3: 2 leaders
    What to do: `rabbitmq-queues rebalance quorum` redistributes the leaders evenly.
```

## Degradation scenarios and DR testing mode

`rmqdiag scenario list` shows all scenarios. Each of them is described step by step, with a sequence diagram, in [docs/scenarios.md](docs/scenarios.md).

| Scenario | What it simulates | How | Needs |
|---|---|---|---|
| [`node-drain-revive`](docs/scenarios.md#node-drain-revive) | planned maintenance of one node | `rabbitmq-upgrade drain`, then `revive` | `--allow-actions` |
| [`rolling-restart`](docs/scenarios.md#rolling-restart) | a cluster upgrade as in the upgrade guide, node by node (`--node all`) | drain, stop, start, revive for every node, `await_online_quorum_plus_one` after each, `rabbitmq-queues rebalance` at the end | `--dr-mode` on all nodes |
| [`node-stop`](docs/scenarios.md#node-stop) | orderly loss of a node | `systemctl stop` or `rabbitmqctl stop_app`, then start | `--dr-mode` |
| [`node-kill`](docs/scenarios.md#node-kill) | crash of a node | `kill -9` of `beam.smp`, then start | `--dr-mode`, `systemctl` |
| [`net-partition`](docs/scenarios.md#net-partition) | one node loses the network to the rest of the cluster | `iptables` DROP on ports 4369 and 25672 | `--dr-mode`, `iptables` |
| [`net-degrade`](docs/scenarios.md#net-degrade) | slow or lossy network between nodes | `tc netem`: delay, jitter, loss | `--dr-mode`, `tc` |
| [`cluster-split`](docs/scenarios.md#cluster-split) | several nodes cut off from each other at once | `iptables` on every chosen node | `--dr-mode`, `iptables` |
| [`master-loss-unsynced`](docs/scenarios.md#master-loss-unsynced) | the queue master dies while its replica lags behind | probe backlog, restart of the replica node, stop of the master node | probe, `--dr-mode`, 3 nodes |
| [`disk-stress`](docs/scenarios.md#disk-stress) | a slow data disk | `stress-ng --hdd` in the data directory | `--dr-mode`, `stress-ng` |
| [`cpu-stress`](docs/scenarios.md#cpu-stress) | CPU starvation of a broker host | `stress-ng --cpu` | `--dr-mode`, `stress-ng` |
| [`disk-alarm`](docs/scenarios.md#disk-alarm) | free-disk alarm, publishers blocked | `rabbitmqctl set_disk_free_limit` above the free space | `--dr-mode` |
| [`memory-alarm`](docs/scenarios.md#memory-alarm) | memory alarm, publishers blocked | `rabbitmqctl set_vm_memory_high_watermark` below the usage | `--dr-mode` |
| [`connection-storm`](docs/scenarios.md#connection-storm) | all clients of a node dropped at once | `rabbitmqctl close_all_connections` | `--dr-mode` |
| [`slow-consumer`](docs/scenarios.md#slow-consumer) | a consumer slower than the publisher | delay in the probe consumer | probe |
| [`queue-overflow`](docs/scenarios.md#queue-overflow) | a queue that reached `x-max-length` | probe consumer paused | probe |

"Needs" lists what is required besides the agents on all nodes: `--allow-actions` and `--dr-mode` are agent flags (see below), "probe" means `--probe-addrs`. Parameters are set with `--set key=value` (for example `--set method=app`, `--set delay_ms=300`). Without `--execute` the plan is printed and the preconditions are checked.

The agent injects faults on a host only when started with `--allow-actions --dr-mode --dr-host-pattern '<hostname regexp>'`; on other hosts the fault is rejected. Root commands go through `sudo -n` from the allowlist `deploy/rmqdiag-sudoers`; `iptables`, `tc` (iproute2) and `stress-ng` are required. If the CLI disappears, the agent removes the fault itself after a TTL. `cluster-split` cuts the network between several nodes at once: `--node` and `--set also=node`, `--set mode=link` (only the link between them) or `isolate`. `master-loss-unsynced` reproduces the loss of a queue master with a lagging replica: a backlog in the probe queue, a restart of the node with the replica (it comes back behind), an orderly stop of the node with the master; it needs `--probe-addrs` and the queue type `--set queue_type=classic|quorum`. Node stop and partition refuse to run if quorum would be lost (`--set allow_quorum_loss=true` overrides this on purpose).

```bash
rmqdiag dr status --config rmqdiag.json        # which faults are injected now
rmqdiag dr abort  --config rmqdiag.json        # remove everything
rmqdiag dr run --config rmqdiag.json --rounds 5 --seed 42 --scenarios node-stop,net-degrade,connection-storm --execute
```

The probe `--probe-addrs amqp://rmq-01:5672,rmq-02:5672/vhost` (user and password in `RMQDIAG_PROBE_USER` and `RMQDIAG_PROBE_PASSWORD`) starts a publisher with confirms and a consumer with acks on a temporary queue and measures publish stalls, consumption gaps, losses and duplicates. From the findings and the probe the report builds a "Recommendations" section: what to change in the RabbitMQ settings and in the applications, with numbers from the run.

## What the analyzer checks

Node down; memory and disk alarms and approaching them; network partitions (with Khepri, where no node reports them, from what each node sees running); file descriptors, sockets and Erlang processes; slow fsync; node in drain; a queue that is not running, has no consumers, has a backlog or a large unacked count; blocked publishing connections; quorum queue leader skew; federation not `running`; host disk, iowait, load and memory; incomplete data collection. With the `rabbitmq_prometheus` plugin also: messages published to an exchange with no matching queue, a large share of redeliveries, a high rate of new connections, a short or mismatched `net_ticktime`. From the hosts: sockets in `TIME_WAIT` that use up the ephemeral ports, many in `CLOSE_WAIT`, connections dropped because the accept queue was full, a low `net.core.somaxconn` or the default listener backlog on a busy node, retransmitted segments, a keepalive option with kernel timers of hours, a clock that is not synchronised; and the round trip time and the lost connections between the nodes. From the applications: consumers that acknowledge with no prefetch limit. Between the nodes: bytes piling up in the distribution buffer and a distribution link that is not up. From the management API also: connections without a heartbeat or with one shorter than 5 seconds, connections with many channels, connections throttled by flow control; queues that keep redelivering messages, are read with `basic.get` or whose consumers are the bottleneck (consumer capacity); where the memory of a node goes, by category, once it is above half of the limit; RabbitMQ or Erlang versions that differ between the nodes; schedulers above the CPU quota or a quota rounded down, emulator flags that lost the RabbitMQ defaults, busy waiting or differ between the nodes, a Khepri member that is behind and metadata leader elections; federation upstreams and shovels that do not wait for confirms (with the `policymaker` tag), a shovel that shares its source queue with other consumers, upstream queues of federated exchanges without a limit, mirrored queues that fail over only after a long `net_ticktime`; stable feature flags that are off and experimental ones that are on; deprecated features in use (RabbitMQ 3.13 detects fewer of them than 4.x does). The thresholds are heuristics: tune them to the load of the cluster. The measured numbers the findings quote are in [docs/measurements.md](docs/measurements.md).

Every finding says what to do, in the order to do it, and links the RabbitMQ guide on the subject. The problems users of RabbitMQ report most, the findings for them and what solves them are in [docs/problems.md](docs/problems.md): logs of quorum queues that fill the disk, consumers that hold their messages, dead letters that are lost or stuck, a memory watermark above the limit of the container, churn of channels and queues, shovels that do not run, known bugs of the version and series without support.

## Verifying a release

The archives of a release are checked before and after publication by the scripts in [tests/](tests/): checksums, the contents of every archive, the type of every binary (static Linux ELF, macOS Mach-O), no build paths or internal names inside, the version the binary reports, and an end-to-end run against a real RabbitMQ (snapshot, analysis, metrics, a recording with `watch`, the health checks, the probe scenarios, fault injection with its guards, the TTL dead-man switch, `dr abort`) and a run against a three-node cluster (the health checks and the scenarios' refusal to stop a node that a queue depends on). To check a published release yourself:

```bash
tests/verify-published.sh v0.2.0      # downloads the assets without credentials and checks them
```

`tests/verify-assets.sh DIR TAG` checks archives you already have; `tests/local-docker.sh DIR TAG` also runs the end-to-end part in docker (needs docker, it starts a RabbitMQ container).

## Changelog

See [CHANGELOG.md](CHANGELOG.md).

## License

The binaries are provided as is, without warranty. The source code is closed.
