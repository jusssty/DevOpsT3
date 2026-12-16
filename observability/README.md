# AuctionHub: мониторинг инфраструктуры и webhook-интеграции

## Топология

| Узел | IP | Что развёрнуто |
|------|----|----------------|
| `srvapp` (`auction-app`) | `192.168.20.153` | Prometheus, Grafana, Alertmanager, webhook-приёмник, node-exporter (внутри compose), cAdvisor, blackbox-exporter |
| `srvbd` (`auction-db`) | `192.168.20.154` | node-exporter (host network, порт 9100, доступ только с `192.168.20.153`) |

Приложение не изменяется: его доступность проверяется существующим `GET /health` через blackbox-exporter.
Сейчас цель healthcheck — staging приложения: `http://192.168.20.153:8081/health`.
После появления production-контейнера добавьте в `prometheus/prometheus.yml` цель
`http://192.168.20.153:8080/health`.

## Что собирается

- **Аппаратные метрики обоих серверов:** CPU, RAM, файловые системы, сеть — `node-exporter`.
- **Ресурсы контейнеров srvapp:** `cAdvisor`.
- **Доступность и время ответа `/health`:** `blackbox-exporter`.
- **Алерты:** Prometheus → Alertmanager → webhook-приёмник.
- **Графическая панель:** Grafana, дашборд `AuctionHub — Observability` (provisioned автоматически).
- **Логи контейнеров:** опциональный профиль `logs` (Loki + Alloy). По умолчанию не запущен:
  на srvapp ограничен диск, а приложение пишет неструктурированные сообщения.

## Развёртывание

Краткая пошаговая памятка для защиты: [DEFENSE-CHECKLIST.md](DEFENSE-CHECKLIST.md).

### Через Ansible (штатный путь и CI/CD)

Роль `infra/roles/observability` копирует конфигурацию из `observability/` на узлы,
рендерит `.env` из Ansible Vault и поднимает compose-проекты:

```bash
cd infra
ANSIBLE_VAULT_PASSWORD_FILE=~/.vault/staging.pass \
  ansible-playbook -i inventories/staging/hosts.yml site.yml --tags observability
```

Каталоги на узлах:

- `srvapp`: `/opt/auctionhub-observability`
- `srvbd`: `/opt/auctionhub-node-exporter`

Пароль Grafana (`vault_grafana_password`) и токен webhook (`vault_ci_webhook_token`)
хранятся в зашифрованном Vault обеих сред. В `observability/.env` их дублировать не нужно:
при деплое через Ansible файл создаётся ролью с правами `0600`.

### Вручную через Docker Compose

```bash
cd observability
cp .env.example .env        # заполнить GRAFANA_PASSWORD и CI_WEBHOOK_TOKEN, chmod 600
docker compose -f compose.observability.yaml up -d
```

На srvbd отдельно:

```bash
cd observability/node-exporter
docker compose -f compose.yaml up -d
```

Локальная копия для ручного запуска должна содержать свежие `prometheus/`, `alertmanager/`,
`blackbox/`, `grafana/`, `webhook/`.

### Firewall (UFW)

- `srvapp`: `3000/tcp`, `9090/tcp`, `9093/tcp`, `8085/tcp` только из `192.168.20.0/24`.
- `srvbd`: `9100/tcp` только с `192.168.20.153`.
- Порты приложения (`8081`/`8080`, `5433`/`5432`) и SSH не меняются.

Эти правила описаны в Ansible `group_vars` и применяются ролью `firewall`.

## Адреса

| Сервис | URL |
|--------|-----|
| Grafana | `http://192.168.20.153:3000` (логин `admin`) |
| Prometheus targets | `http://192.168.20.153:9090/targets` |
| Prometheus alerts | `http://192.168.20.153:9090/alerts` |
| Alertmanager | `http://192.168.20.153:9093` |
| Webhook health | `http://192.168.20.153:8085/healthz` |

Пароль Grafana: `observability/README.md` его не содержит. Он лежит в Vault
(`vault_grafana_password`) и в `/opt/auctionhub-observability/.env` на srvapp.

Проверка инфраструктуры:

```bash
curl -fsS http://192.168.20.153:9090/-/ready
curl -fsS http://192.168.20.153:3000/api/health
curl -fsS http://192.168.20.153:9093/-/ready
curl -fsS http://192.168.20.153:8085/healthz
```

## Webhook

Приёмник `observability/webhook/relay.py` слушает `0.0.0.0:8080` внутри compose
(наружу опубликован как `192.168.20.153:8085`).

| Метод и путь | Назначение | Авторизация |
|--------------|------------|-------------|
| `POST /alerts` | Payload Alertmanager; событие сохраняется в JSONL | внутренний вызов Alertmanager |
| `POST /ci` | События CI/CD (`status`, `message`, `context`) | `X-Webhook-Token` = `CI_WEBHOOK_TOKEN` |
| `GET /events?limit=20` | Последние сохранённые события | `X-Webhook-Token` (если токен задан) |
| `GET /healthz` | Liveness | нет |

События пишутся в volume `auctionhub-observability_webhook_data` (`/data/events.jsonl`).
Тело запросов и URL наружу не логируются. Если задан `ALERT_WEBHOOK_URL`, алерты
дополнительно пересылаются туда как JSON POST; при ошибке пересылки приёмник возвращает 502.

Проверка доставки:

```bash
cd observability
set -a; . ./.env; set +a

# CI/CD-событие
python3 webhook/notify.py success "manual connectivity check"

# Последние события (должны появиться /ci и /alerts)
curl -fsS -H "X-Webhook-Token: $CI_WEBHOOK_TOKEN" \
  'http://192.168.20.153:8085/events?limit=10'
```

Тест алерта без поломки приложения — отправить тестовый payload в Alertmanager API
или временно остановить staging-приложение на тестовом стенде:

```bash
docker compose stop app     # на srvapp, только для учебного инцидента
# через 2+ минуты сработает AuctionHubHealthcheckFailed
docker compose start app
```

После восстановления проверить `probe_success == 1`, targets `UP` и отсутствие firing-алертов.

## CI/CD

- `.github/workflows/ci.yml`, job `observability-config`: проверяет `observability/validate.sh`,
  Compose-файлы, `promtool check config`, `promtool check rules`, `amtool check-config`.
  Job входит в `needs` публикации образа.
- `.github/workflows/infra-cd.yml`: срабатывает на изменения `infra/**` и `observability/**`;
  после lint применяет `site.yml` на staging и production и отправляет итог в `/ci`.
  Для работы нужны self-hosted runner с метками `self-hosted, macOS, ARM64, infra`
  и секрет `CI_WEBHOOK_TOKEN` (опционально переменная `CI_WEBHOOK_URL`).
- Изменение конфигурации наблюдаемости проходит тот же путь, что и код:
  ветка → локальные проверки → PR → CI → merge в `main` → CD → проверка webhook и целей Prometheus.

Локальные проверки перед PR:

```bash
bash observability/validate.sh
cd infra
bash policy-check.sh
yamllint .
ansible-lint
```

## Алерты

Правила Prometheus (файл `prometheus/alerts.yml`):

- `AuctionHubHealthcheckFailed` — `/health` недоступен 2 минуты (critical);
- `AuctionHubSlowResponse` — ответ дольше 2 секунд 5 минут (warning);
- `HostDown` — node-exporter узла недоступен 1 минуту (critical);
- `HostHighCpuUsage` — CPU > 85% 5 минут (warning);
- `HostMemoryPressure` — RAM > 90% 5 минут (warning);
- `HostDiskSpaceLow` — корневой диск заполнен > 85% 5 минут (warning);
- `HostNetworkErrors` — рост ошибок приёма на интерфейсах (warning);
- `MonitoringTargetDown` — недоступна цель Prometheus/cAdvisor (warning).

## Ограничения

Исходный код приложения не изменялся. Поэтому недоступны:

- структурированные логи приложения с `request_id` и allowlist полей;
- HTTP метрики приложения по routes (RPS/ошибки/latency);
- предметная метрика (например, число активных аукционов).

Loki/Alloy умеют собрать только stdout/stderr контейнеров в исходном виде; профиль `logs`
включается отдельно (`docker compose --profile logs up -d`) после освобождения места на диске.
Для полноценной прикладной телеметрии нужно согласовать изменение кода приложения
или добавить instrumenting reverse proxy / отдельный read-only SQL exporter.
