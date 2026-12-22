# Measurements

The numbers the findings of rmqdiag quote, and how they were taken. Docker containers on one machine; RabbitMQ 3.8.34 (Erlang 24.3), 3.13.7 (Erlang 26.2) and 4.4.2.

## Emulator flags

Three nodes sharing 4 CPUs, three queues (3.x: classic, `ha-mode: exactly`, `ha-params: 2`; 4.4: quorum), 1 KB persistent messages with confirms, `net_ticktime` 15 and `pause_minority`. Each run: 30 s at 3000 msg/s, then the highest rate over 60 s; two rounds, the noise between them about ±4%. The change is against the defaults.

| | 3.8, mirrored | 3.13, mirrored | 4.4, quorum |
|---|---|---|---|
| Defaults: the highest rate | 17 000 msg/s | 24 700 msg/s | 28 000 msg/s |
| `+S 2:2` | −45% | −52% | −21% |
| `+sbwt medium` | rate within the noise, CPU at 3000 msg/s +4% | rate −4%, CPU +20% | rate −12%, CPU +8% |
| `RABBITMQ_SCHEDULER_BIND_TYPE=u` | +14%, CPU at the highest rate −13% | +10%, CPU −12% | −6% (noise), CPU −12% |
| `+sub true` | +5% (noise) | +4% (noise) | −2% (noise) |
| `+zdbbl 1024` (1 MB) | +6% (noise) | −2% (noise) | +3% (noise) |
| `RABBITMQ_SERVER_ERL_ARGS` replaces the defaults | the same rate, CPU at the highest rate −8% | the same rate, CPU at 3000 msg/s +18% | the same rate, CPU at the highest rate −9% |

Unbinding gains here because the three nodes share the CPUs and bind their schedulers to the same cores. `+sub true` raised p99 at 2000 msg/s from 32-39 ms to 85-90 ms in the runs for 0.8.1.

## Failover and net_ticktime

Three nodes; the node of the master (the leader) is cut off from the network for 90 s; a publisher with confirms on another node.

| | `net_ticktime` 15 | `net_ticktime` 60 |
|---|---|---|
| 3.8, mirrored, `pause_minority` | no publishes for 18.4 s | 72.6 s |
| 3.13, mirrored, `pause_minority` | 15.1 s | 74.4 s |
| 4.4, quorum | new publishes after 10.1 s, one in flight waited 15.7 s | 8.1 s, 64.1 s |

The node that is cut off pauses (`pause_minority`) and serves none of its clients until the network is back.

## Federation and shovels

Two single-node clusters, A and B, on 3.8, 3.13 and 4.4; publishers on A; `ack-mode` on-confirm unless named.

| | Exchange federation | Queue federation | Shovel |
|---|---|---|---|
| Consumers only on B | B gets every message | every message moves to B | |
| Consumers on A and B, 1000 msg/s | each cluster gets every message | B gets none: the consumers on A keep up | A and B get half each |
| Consumers on A and B, the highest rate | | B gets none on 3.13, 4 842 of 20 000 on 4.4 | |
| Both directions, publishers on A and B | each message once in each cluster (`max-hops` 1) | each cluster consumes its own; B took 14 (3.13) and 201 (4.4) from A | |
| 40 s network cut, 500 msg/s | none lost, 0-1 duplicates, the oldest late by 41-44 s; the upstream queue on A grew to 19 400 | none lost | none lost |
| The same cut, `ack-mode` on-publish (4.4) | none lost | none lost | 880 of 45 000 lost (the shovel runs at the source) |
| Moving 100 000 × 1 KB from 3.13 classic to 4.4 quorum | | 2.7 s, only with a consumer on 4.4 | 2.1 s with `src-delete-after: queue-length`, no consumer; the shovel removes itself |

A link moved a burst of 20 000 messages in 0.5-1.5 s; at 1000 msg/s the median delay was 0.5-1.4 ms.

- Every cluster needs every message: exchange federation. Limit its upstream queues (`expires`, `message-ttl`, a max-length policy) or keep the disk for the longest outage of a downstream, and make them quorum (`queue-type`, 3.13.1 and later).
- Work done where the consumers are, with other clusters taking only what the local consumers do not keep up with: queue federation.
- Messages moved one way whatever the consumers do, or a queue moved to another cluster or queue type: a shovel.
- Keep `ack-mode` on-confirm for both. On-publish loses what is on the way when a connection breaks (a shovel) or a node fails (federation); no-ack loses it on any failure.
