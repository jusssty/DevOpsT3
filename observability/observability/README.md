# AuctionHub: monitoring overlay (без изменения исходников приложения)

## Что реально наблюдается

Overlay использует существующий `GET /health` приложения, Docker Compose сети `frontend/backend`, node-exporter (CPU/RAM/filesystems/network), cAdvisor (ресурсы контейнеров), Prometheus, Alertmanager, Grafana, Loki и Grafana Alloy (stdout/stderr контейнеров). Приложение и его C++ исходники не изменяются.

**Важное ограничение исходного репозитория:** приложение не экспортирует `/metrics`, а существующий `/health` — единственный подтверждённый health endpoint. В исходном коде присутствуют обычные `qDebug/qCritical`, а не единый JSON-журнал с request-id. Поэтому нельзя честно заявить о полноценной прикладной телеметрии: HTTP RPS/ошибки/latency по каждому route, request-id, безопасное структурированное событие и бизнес-счётчик активных аукционов недоступны без изменения приложения или добавления instrumenting reverse proxy/агента. Текущая конфигурация даёт blackbox доступность и длительность healthcheck, HTTP status, инфраструктурные метрики и сбор контейнерных журналов. Loki сохраняет исходный текст; Docker logging envelope — JSON-обёртка, но это не заменяет структурированные поля самого приложения.

## Запуск

В корне репозитория (рядом с `compose.yaml`):

1. Добавить в локальный `.env` (не коммитить):
   `GRAFANA_PASSWORD=<длинный уникальный пароль>`
   `ALERT_WEBHOOK_URL=<полный URL webhook-получателя>`
2. Запустить:
   `docker compose -f compose.yaml -f compose.observability.yaml up -d`
3. Проверить:
   - `http://localhost:9090/targets` — все targets UP;
   - `http://localhost:3000` — Grafana (логин `admin`, пароль `GRAFANA_PASSWORD`);
   - `http://localhost:9093` — Alertmanager;
   - `http://localhost:3100/ready` — Loki readiness (из сети мониторинга).
4. Дашборд `AuctionHub — Observability` provisioned автоматически.
5. Проверить webhook: временно остановить app `docker compose stop app`, подождать 2 минуты, убедиться в `AuctionHubHealthcheckFailed` и событии на webhook; затем `docker compose start app`. Делать только в тестовом окружении.

`ALERT_WEBHOOK_URL` передаётся relay-контейнеру через environment, а Alertmanager отправляет generic payload на внутренний relay. Relay пересылает JSON POST без вывода тела/URL в логи. Секрет webhook и пароль Grafana хранить в secret store/CI secrets, не в Git. Получатель должен принимать JSON generic webhook; для Slack/Discord/Telegram используйте совместимый адаптер payload.

## Проверки конфигурации

Из корня:
`bash observability/validate.sh`

Скрипт проверяет наличие ключевых конфигов, JSON дашборда, обязательные правила и отсутствие placeholder webhook в локальном `.env` (если задан). Для полноценной проверки YAML/PromQL используйте `promtool check config observability/prometheus/prometheus.yml` и `promtool check rules observability/prometheus/alerts.yml` из контейнера/установленного Prometheus.

## Что добавлено / что требуется для полного выполнения ТЗ

| Требование | Статус без изменения приложения |
|---|---|
| Сбор аппаратных ресурсов | Выполнено: node-exporter |
| Ресурсы контейнеров | Выполнено: cAdvisor |
| Доступность и время healthcheck | Выполнено: blackbox exporter |
| Панель Grafana | Выполнено: инфраструктура + health |
| Alert rule | Выполнено: недоступность 2m, медленный health 5m, RAM >90% |
| Webhook | Выполнено: Alertmanager generic webhook |
| Сбор stdout/stderr | Выполнено: Alloy + Loki |
| Прикладные структурированные JSON-журналы, request-id | Не выполнено: приложение пишет неструктурированные сообщения |
| HTTP requests/errors/route latency | Не выполнено: нет middleware/exporter в приложении |
| Предметная метрика (например, активные аукционы) | Не выполнено: нужен SQL exporter с утверждённым запросом/доступом или instrumenting endpoint |
| Логи без секретов | На стороне мониторинга не добавляется логирование тела/заголовков; исходные сообщения приложения должны быть проверены отдельно. Не включать debug дампы запросов/ENV |

## Диагностика и восстановление

1. `docker compose -f compose.yaml -f compose.observability.yaml ps` — найти unhealthy/restarting контейнер.
2. `curl -fsS http://localhost:8080/health` — проверить приложение и БД.
3. `docker compose logs --since=15m app db prometheus blackbox alertmanager` — сопоставить события по времени. Не пересылать журналы, пока не проверены на секреты.
4. `http://localhost:9090/targets` — определить недоступный scrape target; проверить DNS/сеть и порт.
5. RAM/CPU/disk: Grafana → AuctionHub dashboard; cAdvisor поможет определить контейнер.
6. Восстановление: `docker compose restart app` (если проблема в приложении), либо восстановить DB connectivity/освободить ресурс после установления причины. Не удалять volume PostgreSQL.
7. Подтвердить `curl /health`, `probe_success == 1`, targets UP и отсутствие firing alerts. При неудаче откатить последний релиз на предыдущий проверенный image tag.

## Инцидент для учебной демонстрации

В тестовой среде создать контролируемую недоступность: `docker compose stop app`. Ожидаемый сигнал — `probe_success=0`, затем `AuctionHubHealthcheckFailed`; затронутый компонент — app container; причина подтверждается `docker compose ps` и логами/событием остановки. Восстановить `docker compose start app`, дождаться `probe_success=1`, проверить `/health`. Зафиксировать timestamp, baseline, алерт, root cause и время восстановления в `docs/observability-release-record.md`.

Это демонстрационный инцидент, не доказательство того, что исторический сбой уже произошёл в production.

## Релизный процесс

В репозитории уже описан процесс: issue → feature branch → `make verify` → PR/review → merge main; CI проверяет качество, тесты, миграции, backup/restore, секреты, контейнер и сканирует образ до публикации. Для observability overlay добавлена проверка конфигурации в `validate.sh`. Запуск deployment/создание PR/merge/push/tag/release не может быть выполнен из приложенного текстового дампа: это не git working tree и нет доступа к remote credentials. Выполнять эти шаги в клоне репозитория; не имитировать их скриншотами или фиктивными статусами.

## Следующие этапы для полного прикладного мониторинга

Нужно согласовать исключение из запрета на изменение исходников либо предоставить внешний API gateway/agent, который видит HTTP traffic и безопасно формирует метрики. Для структурированных app logs нужен JSON logger с allowlist полей (`timestamp`, `level`, `event_type`, `route_template`, `result`, `request_id`) и denylist секретов. Для предметной метрики — отдельный read-only SQL exporter с минимальными правами и запросом к `auctions` (например, число активных аукционов, если статусная модель подтверждена схемой).
