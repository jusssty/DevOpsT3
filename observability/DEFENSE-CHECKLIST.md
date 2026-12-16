# Памятка к защите: мониторинг AuctionHub

## 0. Быстрая картина

| Узел | IP | Что работает |
|------|----|--------------|
| srvapp / `auction-app` | `192.168.20.153` | приложение staging :8081 и production :8080, Prometheus :9090, Grafana :3000, Alertmanager :9093, webhook :8085, node-exporter, cAdvisor, blackbox |
| srvbd / `auction-db` | `192.168.20.154` | PostgreSQL staging :5433, node-exporter :9100 (только с srvapp) |

Исходники приложения не изменялись. Наблюдаемость хранится в репозитории:
`observability/` и роль `infra/roles/observability/`.

## 0.1. Где что лежит

В репозитории:
- `observability/compose.observability.yaml` — compose-стек на srvapp;
- `observability/prometheus/prometheus.yml` — scrape-цели и Alertmanager;
- `observability/prometheus/alerts.yml` — правила алертов;
- `observability/alertmanager/alertmanager.yml` — доставка в webhook;
- `observability/blackbox/blackbox.yml` — проба `/health`;
- `observability/grafana/provisioning/` — datasource и provider дашбордов;
- `observability/grafana/dashboards/auctionhub.json` — панели Grafana;
- `observability/webhook/relay.py`, `notify.py` — webhook;
- `observability/loki/loki.yml`, `observability/alloy/config.alloy` — логи (профиль `logs`);
- `infra/roles/observability/` — Ansible-деплой.

На серверах:
- srvapp: `/opt/auctionhub-observability/` (+ `.env`), данные в Docker volumes;
- srvbd: `/opt/auctionhub-node-exporter/compose.yaml`.

Поток: node-exporter/cAdvisor/blackbox → Prometheus → правила → Alertmanager → webhook;
Grafana запрашивает Prometheus; логи (при включённом профиле) Alloy → Loki → Grafana.

## 1. После включения виртуальных машин

1. Включить VM `srvapp` и `srvbd`.
2. Подождать 1–2 минуты (Ubuntu загружается, Docker поднимает контейнеры).
3. С Mac выполнить:

```bash
cd /Users/macbookpro/prog/polytech/DevOpsT3
bash observability/smoke-check.sh
```

Ожидаемо: `Prometheus targets: 6/6 UP`, `alert rules: 8`, `Node targets: srvapp=1 srvbd=1`,
`Smoke check: PASS`.

Почему оно само поднимается:

- `docker`, `containerd`, `ufw` включены в автозапуск (`systemctl is-enabled`).
- У всех контейнеров `restart: unless-stopped`.
- UFW-правила сохранены в системе.
- Prometheus/Alertmanager/Grafana/node-exporter поднимаются как compose-проекты.
- Ansible-роль ставит таймзону `Europe/Moscow` и RTC в локальном времени
  (`timedatectl set-local-rtc 1`, `hwclock --systohc`). VMware при холодном включении
  пишет в RTC локальное время; при UTC система читала его как UTC и после загрузки
  откатывала часы, из-за чего Prometheus отбрасывал метрики.

Если нужно проверить вручную:

```bash
ssh azvyagintsev@192.168.20.153 'docker ps'
ssh azvyagintsev@192.168.20.154 'docker ps'
```

## 2. Что открыть в браузере

- Grafana: **http://192.168.20.153:3000** (логин `admin`)
- Дашборд: **http://192.168.20.153:3000/d/auctionhub-overview**
  (Dashboards → AuctionHub → AuctionHub — Observability)
- Prometheus: **http://192.168.20.153:9090**
  - `/targets` — 5 целей
  - `/alerts` — состояние правил
  - `/graph` — PromQL
- Alertmanager: **http://192.168.20.153:9093/#/alerts**
- Webhook: **http://192.168.20.153:8085/healthz**

Пароль Grafana не лежит в Git. Посмотреть локально:

```bash
cd /Users/macbookpro/prog/polytech/DevOpsT3
set -a; . observability/.env; set +a
echo "$GRAFANA_PASSWORD"
```

## 3. Панели Grafana

1. Доступность `/health` — `probe_success`: 1 = приложение отвечает.
2. Время ответа `/health` — `probe_duration_seconds`.
3. CPU хоста — загрузка CPU для `srvapp` и `srvbd`.
4. RAM хоста — процент занятой памяти. **18% снизу — это RAM srvbd**:
   `(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100`.
   У srvapp обычно около 26%, у srvbd около 18–20%.
5. Диск занят (%) — заполненность корня `/`.
6. Сеть: принятые байты/с — входящий трафик.
7. HTTP-код healthcheck — должен быть 200.
8. Контейнеры: CPU / память — cAdvisor читает контейнеры Docker 29 через
   containerd (namespace `moby`); в легенде отображается `image` контейнера
   (`auctionhub:main`, `prometheus`, `grafana` и т.д.).

## 4. Что за вебхук

Webhook-приёмник `observability/webhook/relay.py` запущен на srvapp:8085.

| Endpoint | Кто вызывает | Назначение |
|----------|--------------|-----------|
| `POST /alerts` | Alertmanager | сохраняет JSON алерта и при `ALERT_WEBHOOK_URL` пересылает дальше |
| `POST /ci` | GitHub Actions CD | статус деплоя, нужен `X-Webhook-Token` |
| `GET /events?limit=20` | ты/диагностика | последние события, нужен тот же токен |
| `GET /healthz` | проверки | liveness |

Тело запроса не печатается в логи. События лежат в volume
`auctionhub-observability_webhook_data` в `/data/events.jsonl`.

Посмотреть последние события:

```bash
cd /Users/macbookpro/prog/polytech/DevOpsT3
set -a; . observability/.env; set +a
curl -fsS -H "X-Webhook-Token: $CI_WEBHOOK_TOKEN" \
  'http://192.168.20.153:8085/events?limit=10'
```

Отправить тестовое CI-событие:

```bash
python3 observability/webhook/notify.py success "manual check"
```

## 5. Демонстрация алерта

Удобный безопасный алерт — `HostDown` на srvbd. Приложение и БД не трогаем.

```bash
# 1. Останавливаем node-exporter на srvbd
ssh azvyagintsev@192.168.20.154 \
  'sudo docker compose -f /opt/auctionhub-node-exporter/compose.yaml stop node-exporter'

# 2. Ждём ~90 секунд (правило for: 1m)

# 3. Проверяем, что алерт firing
curl -s http://192.168.20.153:9090/api/v1/alerts

# 4. Смотрим Alertmanager
curl -s http://192.168.20.153:9093/api/v2/alerts

# 5. Смотрим событие в webhook
cd /Users/macbookpro/prog/polytech/DevOpsT3
set -a; . observability/.env; set +a
curl -fsS -H "X-Webhook-Token: $CI_WEBHOOK_TOKEN" \
  'http://192.168.20.153:8085/events?limit=5'

# 6. Восстанавливаем
ssh azvyagintsev@192.168.20.154 \
  'sudo docker compose -f /opt/auctionhub-node-exporter/compose.yaml start node-exporter'

# 7. Ждём ~60–90 секунд: HostDown resolved, в webhook приходит resolved
```

Фактически проверено: `HostDown` | `srvbd` | `firing` → Alertmanager → webhook
`alerts firing ['HostDown']` → восстановление → `resolved ['HostDown']`.

Можно также сломать healthcheck приложения, остановив staging-app на 2+ минуты:
`AuctionHubHealthcheckFailed` (critical). Делать только если готов ждать и потом вернуть.

## 6. Запуск с нуля

### Вариант через Ansible (штатный)

На Mac должны быть:
- SSH-доступ к `192.168.20.153` и `192.168.20.154` под `azvyagintsev`;
- файлы паролей Vault: `~/.vault/staging.pass` (и `production.pass` при необходимости);
- репозиторий и Ansible-коллекции.

```bash
cd /Users/macbookpro/prog/polytech/DevOpsT3/infra

# только наблюдаемость (приложение/БД уже развёрнуты)
ANSIBLE_VAULT_PASSWORD_FILE=~/.vault/staging.pass \
  ansible-playbook -i inventories/staging/hosts.yml site.yml --tags observability

# полный деплой staging (если стенд с нуля)
ANSIBLE_VAULT_PASSWORD_FILE=~/.vault/staging.pass \
  ansible-playbook -i inventories/staging/hosts.yml site.yml

# проверка
ANSIBLE_VAULT_PASSWORD_FILE=~/.vault/staging.pass \
  ansible-playbook -i inventories/staging/hosts.yml verify.yml
```

Роль `observability`:

- на srvapp копирует `observability/` в `/opt/auctionhub-observability`, рендерит `.env` и поднимает compose;
- на srvbd копирует `node-exporter/compose.yaml` в `/opt/auctionhub-node-exporter` и поднимает node-exporter;
- ставит `util-linux-extra`, настраивает `Europe/Moscow` и локальный RTC;
- firewall-правила заданы в `group_vars` (3000/9090/9093/8085 с LAN, 9100 на srvbd только с srvapp).

### Ручной fallback без Ansible

```bash
# на srvapp
scp -r observability azvyagintsev@192.168.20.153:/tmp/
ssh azvyagintsev@192.168.20.153
sudo mkdir -p /opt/auctionhub-observability
sudo cp -a /tmp/observability/. /opt/auctionhub-observability/
cd /opt/auctionhub-observability
sudo cp .env.example .env   # вписать GRAFANA_PASSWORD и CI_WEBHOOK_TOKEN
sudo chmod 600 .env
sudo docker compose -f compose.observability.yaml up -d

# на srvbd
scp -r observability/node-exporter azvyagintsev@192.168.20.154:/tmp/
ssh azvyagintsev@192.168.20.154
sudo mkdir -p /opt/auctionhub-node-exporter
sudo cp -a /tmp/node-exporter/. /opt/auctionhub-node-exporter/
cd /opt/auctionhub-node-exporter
sudo docker compose -f compose.yaml up -d
sudo ufw allow from 192.168.20.153 to any port 9100 proto tcp
```

## 7. CI/CD и GitHub

- Ветка с изменениями: `feat/hardware-monitoring-webhook`
- PR: https://github.com/jusssty/DevOpsT3/pull/2
- CI job `observability-config` проверяет `validate.sh`, Compose, promtool, amtool.
- CD workflow `.github/workflows/infra-cd.yml`:
  - триггер по `infra/**` и `observability/**`;
  - staging деплоится на self-hosted runner;
  - production по умолчанию выключен (`ENABLE_PRODUCTION_DEPLOY=true` или `workflow_dispatch`);
  - после деплоя job `notify-webhook` шлёт статус в `/ci`.
- Секрет GitHub: `CI_WEBHOOK_TOKEN`; Ansible Vault: `vault_grafana_password`, `vault_ci_webhook_token`.

Запустить локальный runner для CD:

```bash
cd /Users/macbookpro/prog/polytech/actions-runner
./run.sh
```

Проверить статус runner: он должен быть `Idle`/online с метками
`self-hosted, macOS, ARM64, infra`.

## 8. Если что-то сломалось после загрузки VM

```bash
# 1. Проверить время и синхронизацию
ssh azvyagintsev@192.168.20.153 'timedatectl'
ssh azvyagintsev@192.168.20.154 'timedatectl'

# 2. Если RTC/часы уходят — включить локальное время и синхронизировать RTC
for ip in 192.168.20.153 192.168.20.154; do
  ssh azvyagintsev@$ip "sudo timedatectl set-timezone Europe/Moscow && sudo timedatectl set-local-rtc 1 && sudo hwclock --systohc"
done

# 3. Если Prometheus пишет "samples are too far into the future"
#    и графики пустые — пересоздать TSDB (история метрик потеряется)
ssh azvyagintsev@192.168.20.153
cd /opt/auctionhub-observability
sudo docker compose -f compose.observability.yaml stop prometheus
sudo docker compose -f compose.observability.yaml rm -f prometheus
sudo docker volume rm auctionhub-observability_prometheus_data
sudo docker compose -f compose.observability.yaml up -d prometheus
```

После этого снова `bash observability/smoke-check.sh`.

## 9. Что говорить про ограничения

- Исходный код приложения не менялся.
- Структурированные логи, HTTP-метрики по routes и предметная метрика (активные аукционы)
  без изменения приложения не реализованы.
- Loki/Alloy вынесены в профиль `logs` и по умолчанию выключены из-за ограниченного диска.
- Автодеплой production намеренно выключен до ручного включения.
