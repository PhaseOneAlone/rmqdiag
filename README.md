# rmqdiag — RabbitMQ diagnostics

The tool checks how a RabbitMQ cluster works and how applications use it, runs degradation scenarios (for example `drain`/`revive` of a node) and builds a report of what happened.

- **`rmqdiag`** — the CLI, the main tool: collects data, finds problems, runs scenarios, builds HTML reports.
- **`rmqdiag-agent`** — an agent on every RabbitMQ host: gives the CLI a snapshot of the broker (management API) and of the host (CPU, iowait, load, memory, disk) and, with `--allow-actions`, runs allowlisted actions (`drain`, `revive`).

```
rmqdiag ──HTTP + token──▶ rmqdiag-agent (rmq-01) ──▶ management API :15672, /proc, rabbitmq-upgrade
        ──HTTP + token──▶ rmqdiag-agent (rmq-02) ──▶ ...
```

Tested on RabbitMQ 4.2 (quorum queues) and 3.13 (mirrored classic queues), three-node clusters. Not tested in Kubernetes: the management API endpoints are the same, but `drain`/`revive` must run where `rabbitmq-upgrade` is available.

Note: the CLI messages and the report texts are currently in Russian.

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

The agent runs as the `rabbitmq` user so that `rabbitmq-upgrade` can read the Erlang cookie. Without a token the agent listens only on `127.0.0.1` and refuses to start on any other address. Actions are enabled with `--allow-actions` (commented out in the unit) and also require a token. The list of actions is fixed and their arguments are validated: the client never sends a command line.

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
```

| Command | What it does |
|---|---|
| `status` | short cluster state and the five top findings |
| `analyze` | findings with evidence and a "what to do" hint; `--html`, `--format json`, `--from`, `--fail-on` |
| `snapshot` | cluster snapshot as JSON |
| `scenario list` / `scenario run` | degradation scenarios |
| `report --from file.json` | HTML report from a snapshot or a scenario run record |

Exit codes: `0` — done, `1` — error, `2` — invalid arguments, `3` — findings at or above `--fail-on`. The management API statistics refresh about every 5 seconds, so a snapshot interval below `5s` brings no new data.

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

The report contains the findings, the steps, a "before / end of hold / end of observation" table and time charts (connections and leaders per node, consumers, messages, rate). Example findings of a real run on a three-node cluster under load (the texts are in Russian):

```
[ВНИМАНИЕ ] Клиенты были затронуты во время drain — rabbit@rmq3
    · соединения: упали с 15 до 9, ниже нормы 30s
[ВНИМАНИЕ ] Клиенты не вернулись на узел после revive — rabbit@rmq3
    · соединений на узле до: 6
    · в конце наблюдения: 1
[ВНИМАНИЕ ] Перекос лидеров quorum-очередей — rabbit@rmq1
    · rabbit@rmq1: 9 лидеров, rabbit@rmq2: 4 лидеров, rabbit@rmq3: 2 лидеров
    Что делать: `rabbitmq-queues rebalance quorum` равномерно перераспределит лидеров.
```

## Degradation scenarios and DR testing mode

`rmqdiag scenario list` shows all scenarios: `node-drain-revive`, `rolling-restart`, `node-stop`, `node-kill`, `net-partition`, `net-degrade`, `cluster-split`, `master-loss-unsynced`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`, `slow-consumer`, `queue-overflow`. Parameters are set with `--set key=value` (for example `--set method=app`, `--set delay_ms=300`). Without `--execute` the plan is printed and the preconditions are checked.

The agent injects faults on a host only when started with `--allow-actions --dr-mode --dr-host-pattern '<hostname regexp>'`; on other hosts the fault is rejected. Root commands go through `sudo -n` from the allowlist `deploy/rmqdiag-sudoers`; `iptables`, `tc` (iproute2) and `stress-ng` are required. If the CLI disappears, the agent removes the fault itself after a TTL. `cluster-split` cuts the network between several nodes at once: `--node` and `--set also=node`, `--set mode=link` (only the link between them) or `isolate`. `master-loss-unsynced` reproduces the loss of a queue master with a lagging replica: a backlog in the probe queue, a restart of the node with the replica (it comes back behind), an orderly stop of the node with the master; it needs `--probe-addrs` and the queue type `--set queue_type=classic|quorum`. Node stop and partition refuse to run if quorum would be lost (`--set allow_quorum_loss=true` overrides this on purpose).

```bash
rmqdiag dr status --config rmqdiag.json        # which faults are injected now
rmqdiag dr abort  --config rmqdiag.json        # remove everything
rmqdiag dr run --config rmqdiag.json --rounds 5 --seed 42 --scenarios node-stop,net-degrade,connection-storm --execute
```

The probe `--probe-addrs amqp://rmq-01:5672,rmq-02:5672/vhost` (user and password in `RMQDIAG_PROBE_USER` and `RMQDIAG_PROBE_PASSWORD`) starts a publisher with confirms and a consumer with acks on a temporary queue and measures publish stalls, consumption gaps, losses and duplicates. From the findings and the probe the report builds a "Recommendations" section: what to change in the RabbitMQ settings and in the applications, with numbers from the run.

## What the analyzer checks

Node down; memory and disk alarms and approaching them; network partitions; file descriptors, sockets and Erlang processes; slow fsync; node in drain; a queue that is not running, has no consumers, has a backlog or a large unacked count; blocked publishing connections; quorum queue leader skew; federation not `running`; host disk, iowait, load and memory; incomplete data collection. The thresholds are heuristics: tune them to the load of the cluster.

## Changelog

See [CHANGELOG.md](CHANGELOG.md).

## License

The binaries are provided as is, without warranty. The source code is closed.
