# Интеграция наблюдаемости с CI/CD

## CI: `.github/workflows/ci.yml`

Job `observability-config` запускается на каждый push/PR и проверяет:

```bash
bash observability/validate.sh
docker run --rm --entrypoint promtool \
  -v "$PWD/observability/prometheus:/etc/prometheus:ro" \
  prom/prometheus:v3.2.1 check config /etc/prometheus/prometheus.yml
docker run --rm --entrypoint promtool \
  -v "$PWD/observability/prometheus:/etc/prometheus:ro" \
  prom/prometheus:v3.2.1 check rules /etc/prometheus/alerts.yml
docker run --rm --entrypoint amtool \
  -v "$PWD/observability/alertmanager:/etc/alertmanager:ro" \
  prom/alertmanager:v0.28.1 check-config /etc/alertmanager/alertmanager.yml
```

Job добавлен в `needs` job `publish`: образ не публикуется, если конфигурация наблюдаемости невалидна.

## CD: `.github/workflows/infra-cd.yml`

- Триггеры расширены путями `observability/**`.
- `site.yml` содержит роль `observability`, которая деплоит стек на `srvapp` и node-exporter на `srvbd`.
- `deploy-production` по умолчанию не запускается автоматически: для автодеплоя
  задайте переменную репозитория `ENABLE_PRODUCTION_DEPLOY=true`, либо запустите
  workflow вручную (`workflow_dispatch`). Это защищает production от случайного
  деплоя при изменении конфигурации мониторинга.
- После `deploy-staging` и `deploy-production` job `notify-webhook` отправляет в
  `POST http://192.168.20.153:8085/ci` (или в `vars.CI_WEBHOOK_URL`) JSON:

```json
{
  "source": "auctionhub-ci-cd",
  "status": "success",
  "message": "staging=success production=success",
  "context": {"github_run_id": "...", "github_sha": "..."}
}
```

Запрос подписывается заголовком `X-Webhook-Token`, значение берётся из GitHub Secret
`CI_WEBHOOK_TOKEN` (или из Ansible Vault при ручном деплое). Если секрет не задан,
скрипт `observability/webhook/notify.py` пропускает отправку и завершает job успешно.

## Как изменения попадают на серверы

1. Изменение в ветке/PR.
2. PR запускает CI (`observability-config`) и lint инфраструктуры.
3. Merge в `main` (push) — GitHub webhook запускает `infra-cd.yml` на self-hosted runner.
4. Ansible применяет роль `observability` (идемпотентно; второй запуск не должен давать changed).
5. `notify-webhook` отправляет итог в приёмник мониторинга; событие видно в
   `GET http://192.168.20.153:8085/events` с токеном.
6. Проверка после деплоя: `curl http://192.168.20.153:9090/api/v1/targets` — все цели `up`,
   `curl http://192.168.20.153:3000/api/health`, `curl http://192.168.20.153:8085/healthz`.

## Секреты

- `vault_grafana_password`, `vault_ci_webhook_token` — в Ansible Vault (`infra/inventories/*/group_vars/all/vault.yml`).
- `CI_WEBHOOK_TOKEN` — GitHub Repository Secret, то же значение, что в Vault.
- `CI_WEBHOOK_URL` — опциональная GitHub Repository Variable; по умолчанию используется
  внутренний адрес `http://192.168.20.153:8085/ci`.
