# Problems users report

What the users of RabbitMQ report most, how rmqdiag sees it and what solves it. The list comes from the last 1000 discussions of the [RabbitMQ repository](https://github.com/rabbitmq/rabbitmq-server/discussions) (February 2024 to December 2026) and from the guides. Every finding of rmqdiag says what to do in the order to do it and links the guide. The findings marked with * are reproduced on a live broker by [tests/problems.sh](../tests/problems.sh) (`memory-cgroup` by [tests/container-memory.sh](../tests/container-memory.sh)); where a setting or a restart solves the problem, the test does what the finding says and checks that it goes away.

## Disk

| Problem | Finding | What solves it |
|---|---|---|
| The segment files of a quorum queue fill the disk while the queue is nearly empty ([12147](https://github.com/rabbitmq/rabbitmq-server/discussions/12147), [11919](https://github.com/rabbitmq/rabbitmq-server/discussions/11919), [13834](https://github.com/rabbitmq/rabbitmq-server/discussions/13834)). Below 4.3 the log is cut only up to the oldest message, so one message that nobody acknowledges keeps all that came after it. | `quorum-log-pinned` * | Restart the consumer that holds the message, fix its handler, set a delivery limit with a dead-letter exchange; `rabbitmq-queues force_checkpoint` from 4.1.1; RabbitMQ 4.3 |
| A stream without retention grows until the disk alarm blocks every publisher ([guide](https://www.rabbitmq.com/docs/streams#retention)). | `stream-no-retention` * | A policy with `max-age` or `max-length-bytes` |
| The data directory is on NFS or another distributed filesystem ([13777](https://github.com/rabbitmq/rabbitmq-server/discussions/13777), [guide](https://www.rabbitmq.com/docs/production-checklist#storage-filesystems)) or in memory. | `data-dir-filesystem` | A local filesystem on a local disk or a block volume |
| Messages of a megabyte and more ([guide](https://www.rabbitmq.com/docs/quorum-queues#resource-use)). | `large-messages` * | The body in an object store, a reference in the message |

## Consumers

| Problem | Finding | What solves it |
|---|---|---|
| Consumers are connected, messages wait, nothing moves ([14611](https://github.com/rabbitmq/rabbitmq-server/discussions/14611)), or the broker closes the channel after the acknowledgement timeout ([12864](https://github.com/rabbitmq/rabbitmq-server/discussions/12864), [12443](https://github.com/rabbitmq/rabbitmq-server/discussions/12443)). | `consumers-stuck` * | Find what the handler waits for, restart the application, a timeout on every call, an ack or a reject for every message |
| A message that always fails is delivered forever ([guide](https://www.rabbitmq.com/docs/quorum-queues#poison-message-handling)). From 4.3 `basic.nack` with requeue does not count towards the limit ([18226](https://github.com/rabbitmq/rabbitmq-server/discussions/18226)). | `quorum-delivery-limit` *, `queue-redeliveries` | A delivery limit with a dead-letter exchange; on 4.3 and later return a failed message with `basic.reject` |
| Messages are lost when a consumer with automatic acknowledgement stops ([guide](https://www.rabbitmq.com/docs/confirms#acknowledgement-modes)). | `consumer-auto-ack` * | Manual acknowledgements and a prefetch |

## Lost messages and dead letters

| Problem | Finding | What solves it |
|---|---|---|
| Rejected, expired or surplus messages vanish: the queue has no dead-letter exchange, or it does not exist ([guide](https://www.rabbitmq.com/docs/dlx#using-policies)). | `messages-lost` *, `dead-letter-exchange-missing` * | Declare the exchange, bind a queue to it, set it with a policy |
| At-least-once dead-lettering is configured and does not work ([12626](https://github.com/rabbitmq/rabbitmq-server/discussions/12626), [14494](https://github.com/rabbitmq/rabbitmq-server/discussions/14494)): it needs `overflow: reject-publish` ([guide](https://www.rabbitmq.com/docs/quorum-queues#activating-at-least-once-dead-lettering)). | `dead-letter-strategy` * | `overflow: reject-publish` in the policy |
| Dead letters stay in their queue: nothing is bound to the exchange, or the target is full or down. | `dead-letters-stuck` * | Bind a queue or free the target, then wait: RabbitMQ sends them again every 3 minutes. Changing the strategy or the overflow deletes them ([guide](https://www.rabbitmq.com/docs/quorum-queues#dead-lettering)) |
| Publishers without confirms lose messages without knowing and fill the memory of the node ([12885](https://github.com/rabbitmq/rabbitmq-server/discussions/12885)). | `publisher-no-confirms` * | Publisher confirms in batches or asynchronously, and the mandatory flag |

## Memory

| Problem | Finding | What solves it |
|---|---|---|
| The node is killed in its container before the memory alarm ([10975](https://github.com/rabbitmq/rabbitmq-server/discussions/10975), [12401](https://github.com/rabbitmq/rabbitmq-server/discussions/12401), [15221](https://github.com/rabbitmq/rabbitmq-server/discussions/15221)): it counts the watermark from the memory of the host. In a container of 1 GiB on a host of 8 GB the watermark was 3.1 GiB on 3.13.7 and 4.6 GiB on 4.4. | `memory-cgroup` *, `host-oom-kills`, `node-restarted` | `vm_memory_high_watermark.absolute`, or `total_memory_available_override_value` |
| Thousands of idle queues take memory ([11182](https://github.com/rabbitmq/rabbitmq-server/discussions/11182)). | `queues-idle`, `quorum-queues-many` | Exclusive queues, a queue TTL, fewer quorum queues |
| Priority queues with many levels ([guide](https://www.rabbitmq.com/docs/priority#resource-usage)). | `priority-levels` * | A single-digit number of levels |

## Connections, channels and churn

| Problem | Finding | What solves it |
|---|---|---|
| A channel or a connection for every message ([guide](https://www.rabbitmq.com/docs/channels#high-channel-churn)). | `channel-churn` *, `connection-churn` | Long-lived connections and channels |
| Connections that are opened and forgotten ([guide](https://www.rabbitmq.com/docs/connections#large-number-of-connections)). | `connections-per-client`, `connection-no-channels` | One connection per application instance; a limit for the user until it is fixed |
| A queue for every request ([14999](https://github.com/rabbitmq/rabbitmq-server/discussions/14999), [16758](https://github.com/rabbitmq/rabbitmq-server/discussions/16758)). | `queue-churn` * | Direct reply-to, or one reply queue per application instance |

## Shovels and versions

| Problem | Finding | What solves it |
|---|---|---|
| A shovel does not connect ([12108](https://github.com/rabbitmq/rabbitmq-server/discussions/12108)). | `shovel-not-running` * | Check the host, the port, the user and the virtual host from the node of the shovel |
| A bug that a later patch release fixed, such as the crash of classic queues in 4.1 ([14181](https://github.com/rabbitmq/rabbitmq-server/discussions/14181)). | `known-issues` | The newest patch release of the series |
| A series without community support ([release information](https://www.rabbitmq.com/release-information)). | `rabbitmq-unsupported` * | A rolling upgrade; to 4.3 and later only from 4.2 |
