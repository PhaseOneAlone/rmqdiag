# Changelog

## v0.2.1 — unreleased

- New data from the management API, each field checked on RabbitMQ 4.2 and 3.13: the negotiated heartbeat of every connection, the channels and the state of connections (`flow`), `net_ticktime`, the RabbitMQ and Erlang versions of every node, the memory breakdown of every node (`/api/nodes/NODE/memory`), the feature flags and the deprecated features in use, and per queue the redelivery and `basic.get` rates and the consumer capacity. Old snapshots still load; the snapshot gets new optional fields.
- New findings: `connection-heartbeat-off` and `connection-heartbeat-short` (no heartbeat, or shorter than 5 seconds), `connection-channels`, `connection-flow`, `erlang-versions` and `rabbitmq-versions` (versions that differ between the nodes), `feature-flags` (stable flags that are off) and `feature-flags-experimental` (experimental ones that are on), `deprecated-features`, `memory-breakdown` (names the biggest consumers of the memory of a node that is above half of its limit), `queue-redeliveries`, `basic-get`, `consumer-capacity`. `queue-backlog` now shows the consumer capacity, and `net-ticktime` works without the metrics plugin.
- `status` shows the version of every node; the HTML report has a version column and a "Memory by category" table.
- RabbitMQ 3.13 reports fewer deprecated features in use than 4.x does (a transient non-exclusive queue and a global `basic.qos` are not listed), so no finding there does not prove that nothing relies on them.
- `rmqdiag health`: the health checks of RabbitMQ itself on every node, in the order of the monitoring guide (alarms, listeners, virtual hosts, certificates, and whether it is safe to stop the node), with `--node`, `--port`, `--cert-days` and `--format json`. Exit code 3 when a check fails, 1 when one could not be run. The agent has a new endpoint, `GET /v1/healthchecks`; agents of earlier versions are reported as having no health checks.
- `node-stop`, `node-kill`, `net-partition` and `rolling-restart` ask the quorum checks of RabbitMQ before they take a node away and refuse a node that queues depend on (a quorum queue with few members, the metadata store), unless `--set allow_quorum_loss=true`. The count of running nodes that they checked before does not see this.
- Release checks: a cluster job (`tests/local-docker-cluster.sh`: three brokers, the agents, `health` and the refusals of the scenarios on a node that a queue depends on, and with a node stopped); the end-to-end run covers the new fields and findings against a live broker (connections with and without a heartbeat and with many channels, a queue read with `basic.get` in a loop, a deprecated feature in use) and against a saved snapshot for what a single node cannot show (a second node with other versions, a flag that is off, memory near the limit, flow control).

## v0.2.0 — 2026-11-27

- Metrics: the agent reads the `rabbitmq_prometheus` plugin (port 15692) in the background every 10 seconds and serves counters, gauges and rates in a new snapshot area `metrics` (agent flags `--prometheus-url`, `--prometheus-interval`; `--prometheus-url ''` switches it off). `status` and the HTML report show per node the published, confirmed, delivered, acknowledged, redelivered and unroutable messages per second and the connection and channel churn. Enable the plugin with `rabbitmq-plugins enable rabbitmq_prometheus`; without it everything works as before. Agents of 0.1.x answer 400 to the new area and the CLI ignores it.
- New findings: `unroutable-messages`, `redeliveries`, `connection-churn`, `net-ticktime` (a mismatch between nodes or a short value), and an informational `metrics-unavailable` when the plugin cannot be reached.
- `rmqdiag watch`: records the cluster over time (connections, consumers, backlog, message rates, churn, memory per node, the fullest queues) every `--interval` for `--duration`, saves JSON (rewritten while it grows) and builds an HTML report with charts and a min / average / max table. `rmqdiag report --from` accepts a recording. A rate is the growth of a counter between two samples, so a short burst is visible.
- Scenario reports draw the message rates from the broker's counters when the plugin is on (published, delivered, acknowledged and redelivered messages, the published rate per node, connection churn) and the management API rates otherwise.
- Release checks: the end-to-end run covers the metrics, `watch` and the rates in scenario runs on RabbitMQ 4.2 and 3.13; the checks are tied to the version under test, so older releases still pass.

## v0.1.1 — 2026-11-27

- Fix: the finding "Clients were affected during the drain" is now worded for the scenario it belongs to ("during the drain", "during the restart" or "during the fault") instead of always mentioning the drain.
- Documentation: architecture, the life of a scenario, the safety model and a sequence diagram for every scenario ([docs/scenarios.md](docs/scenarios.md)).
- Release checks: every release is verified before and after publication ([tests/](tests/)): checksums, archive layout, binary types, no build paths or internal names inside, and an end-to-end run against a real RabbitMQ (snapshot, analysis, probe scenarios, fault injection and its guards, the TTL dead-man switch).

## v0.1.0 — 2026-11-27

First standalone release.

- `rmqdiag` CLI and `rmqdiag-agent`: broker (management API) and host snapshots, an analyzer with findings and hints, single-file HTML reports.
- Degradation scenarios: `node-drain-revive`, `rolling-restart`, `node-stop`, `node-kill`, `net-partition`, `net-degrade`, `cluster-split`, `master-loss-unsynced`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`, `slow-consumer`, `queue-overflow`. Faults are always rolled back; the agent removes a fault itself after a TTL.
- DR testing mode: `rmqdiag dr run|status|abort`; the agent injects faults only with `--dr-mode` and `--dr-host-pattern`.
- A probe with publisher confirms and a "Recommendations" section in the report.
