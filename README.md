# rmqdiag — диагностика RabbitMQ

Инструмент проверяет, как работает кластер RabbitMQ и как с ним работают приложения, запускает
сценарии деградации (например, `drain`/`revive` узла) и собирает отчёт о том, что произошло.

- **`rmqdiag`** — CLI, основной инструмент: собирает данные, ищет проблемы, запускает сценарии, строит HTML-отчёты.
- **`rmqdiag-agent`** — агент на каждом хосте RabbitMQ: отдаёт CLI снимок брокера (management API) и хоста (CPU, iowait, load, память, диск),
  а при `--allow-actions` выполняет разрешённые действия (`drain`, `revive`).

```
rmqdiag ──HTTP + токен──▶ rmqdiag-agent (rmq-01) ──▶ management API :15672, /proc, rabbitmq-upgrade
        ──HTTP + токен──▶ rmqdiag-agent (rmq-02) ──▶ ...
```

Проверено на RabbitMQ 4.2.9 (кластер из трёх узлов, quorum-очереди) с нагрузкой PerfTest. На 3.13.x и в Kubernetes не проверялось: эндпоинты management API те же, а действия `drain`/`revive` там нужно запускать там, где доступен `rabbitmq-upgrade`.

## Установка

Архивы `rmqdiag_<версия>_<os>_<arch>.tar.gz` лежат в [Releases](../../releases): для Linux внутри `rmqdiag`, `rmqdiag-agent` и каталог `deploy/`, для macOS только `rmqdiag`.
Проверка контрольной суммы:

```bash
shasum -a 256 -c SHA256SUMS --ignore-missing
```

## Установка агента на хост RabbitMQ

1. Пользователь management API только для чтения. Тега `monitoring` мало: без прав на vhost очереди в API не видны,
   поэтому на каждый vhost выдаются пустые права (доступа к сообщениям они не дают):
   ```bash
   rabbitmqctl add_user rmqdiag '<пароль>'
   rabbitmqctl set_user_tags rmqdiag monitoring
   rabbitmqctl set_permissions -p / rmqdiag '' '' ''      # повторить для каждого vhost
   ```
2. Бинарник и окружение (секреты только в `agent.env`, он не попадает ни в код, ни в аргументы процесса):
   ```bash
   install -m 0755 rmqdiag-agent /usr/local/bin/
   install -d -o rabbitmq -g rabbitmq -m 0750 /etc/rmqdiag
   install -o rabbitmq -g rabbitmq -m 0600 deploy/agent.env.example /etc/rmqdiag/agent.env   # заполнить значения
   install -m 0644 deploy/rmqdiag-agent.service /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now rmqdiag-agent
   curl -s http://127.0.0.1:9419/healthz
   ```
3. Закрыть порт 9419 на файрволе для всех, кроме машины, с которой запускается CLI. По HTTP токен идёт открытым текстом: вне доверенной сети
   включите TLS (`--tls-cert`, `--tls-key` и `--ca-file` в CLI) или ходите через SSH-туннель к `127.0.0.1:9419`.

Агент работает от пользователя `rabbitmq`: так `rabbitmq-upgrade` получает Erlang cookie. Без токена агент
слушает только `127.0.0.1`; на другом адресе он не стартует. Действия включаются флагом `--allow-actions`
(в юните закомментировано) и тоже требуют токен. Список действий фиксирован: `drain` и `revive`, аргументы приходят
не от клиента.

Для брокера не на ВМ (например, в Kubernetes) агент можно запустить рядом с `kubectl port-forward` к management API:
`rmqdiag-agent --mgmt-url http://127.0.0.1:15672 --no-host-metrics`. Метрик хоста и действий тогда не будет, только состояние брокера.

## Быстрый старт CLI

Токен и адреса агентов:

```bash
install -d -m 0700 ~/.rmqdiag && printf '%s' '<токен>' > ~/.rmqdiag/token && chmod 600 ~/.rmqdiag/token
cp deploy/rmqdiag.example.json rmqdiag.json        # поправить адреса агентов
```

Те же данные можно передать флагами: `--agent [имя=]http://host:9419` (повторяется), `--token-file`, либо
переменными `RMQDIAG_TOKEN` и `RMQDIAG_CONFIG`.

```bash
rmqdiag status   --config rmqdiag.json                        # узлы, хосты, итоги, главные находки
rmqdiag analyze  --config rmqdiag.json --html report.html     # все находки + HTML-отчёт
rmqdiag snapshot --config rmqdiag.json -o before.json         # сохранить снимок
rmqdiag analyze  --from before.json                           # разобрать сохранённый снимок без кластера
rmqdiag status   --config rmqdiag.json --fail-on critical     # код возврата 3 при критичных находках (для мониторинга)
```

| Команда | Что делает |
|---|---|
| `status` | краткое состояние кластера и пять главных находок |
| `analyze` | находки с доказательствами и подсказкой «что делать»; `--html`, `--format json`, `--from`, `--fail-on` |
| `snapshot` | снимок кластера в JSON |
| `scenario list` / `scenario run` | сценарии деградации |
| `report --from файл.json` | HTML-отчёт из снимка или записи прогона сценария |

Коды возврата: `0` — готово, `1` — ошибка, `2` — неверные аргументы, `3` — найдены проблемы не ниже `--fail-on`.
Статистика management API обновляется примерно раз в 5 секунд, поэтому интервал снимков меньше `5s` новых данных не даёт.

## Сценарий `node-drain-revive`

Выводит узел в maintenance mode (`rabbitmq-upgrade drain`), держит, возвращает (`revive`) и наблюдает за кластером:
как клиенты и консьюмеры переживают плановое обслуживание, возвращаются ли они и лидеры очередей на узел.

```bash
# 1. Проверка без изменений: предусловия на живом кластере и план
rmqdiag scenario run node-drain-revive --node rabbit@rmq-02 --config rmqdiag.json

# 2. Запуск (на агентах должен быть --allow-actions)
rmqdiag scenario run node-drain-revive --node rabbit@rmq-02 --config rmqdiag.json \
    --execute --hold 2m --settle 3m --html drain.html --json drain.json
```

- Без `--execute` ничего не меняется. Запуск отказывается стартовать, если узел не найден или не работает, в кластере меньше
  двух работающих узлов, есть аларм памяти/диска, какой-то узел уже в drain или агент не разрешает действия.
- `revive` выполняется всегда: при ошибке `drain`, при `Ctrl+C`, при потере связи. Если откат не удался, команда
  завершается с ошибкой и пишет, какую команду выполнить вручную.
- Узел в drain перестаёт отвечать на management API, поэтому данные брокера на время drain берутся с агентов других узлов.

В отчёте: найденные проблемы, шаги, таблица «до / конец удержания / конец наблюдения» и графики по времени (соединения и лидеры
по узлам, консьюмеры, сообщения, скорость). Пример находок реального прогона на кластере из трёх узлов под нагрузкой:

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

## Сценарии деградации и режим DR-тестирования

`rmqdiag scenario list` показывает все сценарии: `node-drain-revive`, `rolling-restart`, `node-stop`, `node-kill`, `net-partition`, `net-degrade`,
`cluster-split`, `master-loss-unsynced`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`, `slow-consumer`, `queue-overflow`. Параметры задаются `--set ключ=значение`
(например, `--set method=app`, `--set delay_ms=300`). Без `--execute` печатается план и проверяются предусловия.

Отказы на хосте агент вносит только если он запущен с `--allow-actions --dr-mode --dr-host-pattern '<regexp имени хоста>'`: на других хостах отказ
отклоняется. Root-команды идут через `sudo -n` по allowlist `deploy/rmqdiag-sudoers`; нужны `iptables`, `tc` (iproute2), `stress-ng`. Если CLI пропал,
агент снимает отказ сам по TTL. `cluster-split` рвёт сеть между несколькими узлами сразу: `--node` и `--set also=узел`, `--set mode=link` (только связь между ними) или `isolate`. `master-loss-unsynced` воспроизводит потерю мастера очереди с отставшей репликой: backlog в очереди пробы, перезапуск узла с репликой (она возвращается позади), штатная остановка узла с мастером; нужен `--probe-addrs`, тип очереди `--set queue_type=classic|quorum`. Остановка узла и partition отказываются запускаться, если после них не останется кворума (`--set allow_quorum_loss=true` — осознанно).

```bash
rmqdiag dr status --config rmqdiag.json        # какие отказы сейчас внесены
rmqdiag dr abort  --config rmqdiag.json        # снять всё
rmqdiag dr run --config rmqdiag.json --rounds 5 --seed 42 --scenarios node-stop,net-degrade,connection-storm --execute
```

Проба `--probe-addrs amqp://rmq-01:5672,rmq-02:5672/vhost` (логин и пароль в `RMQDIAG_PROBE_USER` и `RMQDIAG_PROBE_PASSWORD`) запускает publisher с confirms
и consumer с ack на временной очереди и измеряет простой публикации, перерывы в потреблении, потери и повторы. По находкам и пробе отчёт строит раздел
«Рекомендации»: что менять в настройках RabbitMQ и в приложениях, с числами из прогона.

## Что проверяет анализатор

Узел не работает; alarm памяти и диска и приближение к ним; сетевые partition; fd, сокеты и процессы Erlang; медленный fsync;
узел в drain; очередь не в рабочем состоянии, без консьюмеров, с бэклогом или большим unacked; заблокированные публикующие
соединения; перекос лидеров quorum-очередей; федерация не в `running`; диск, iowait, load и память хоста; неполный сбор данных.
Пороги — эвристики (`analyzer.DefaultThresholds`), подстраивайте под нагрузку кластера.


## История изменений

См. [CHANGELOG.md](CHANGELOG.md).

## Лицензия

Бинарные файлы предоставляются «как есть», без гарантий. Исходный код закрыт.
