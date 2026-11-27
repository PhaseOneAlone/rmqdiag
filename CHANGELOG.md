# Changelog

## v0.1.0 — 2026-11-27

First standalone release.

- `rmqdiag` CLI and `rmqdiag-agent`: broker (management API) and host snapshots, an analyzer with findings and hints, single-file HTML reports.
- Degradation scenarios: `node-drain-revive`, `rolling-restart`, `node-stop`, `node-kill`, `net-partition`, `net-degrade`, `cluster-split`, `master-loss-unsynced`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`, `slow-consumer`, `queue-overflow`. Faults are always rolled back; the agent removes a fault itself after a TTL.
- DR testing mode: `rmqdiag dr run|status|abort`; the agent injects faults only with `--dr-mode` and `--dr-host-pattern`.
- A probe with publisher confirms and a "Recommendations" section in the report.
