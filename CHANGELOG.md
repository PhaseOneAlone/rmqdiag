# История изменений

## v0.1.0 — 2026-11-27

Первый самостоятельный релиз.

- CLI `rmqdiag` и агент `rmqdiag-agent`: снимок брокера (management API) и хоста, анализатор с находками и подсказками, HTML-отчёты одним файлом.
- Сценарии деградации: `node-drain-revive`, `rolling-restart`, `node-stop`, `node-kill`, `net-partition`, `net-degrade`, `cluster-split`, `master-loss-unsynced`, `disk-stress`, `cpu-stress`, `disk-alarm`, `memory-alarm`, `connection-storm`, `slow-consumer`, `queue-overflow`. Откат отказов гарантирован, агент снимает отказ сам по TTL.
- Режим DR-тестирования: `rmqdiag dr run|status|abort`; агент вносит отказы только с `--dr-mode` и `--dr-host-pattern`.
- Проба с publisher confirms и раздел «Рекомендации» в отчёте.
