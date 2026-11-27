# Changelog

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
