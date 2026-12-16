#!/usr/bin/env bash
# Быстрая проверка работоспособности мониторинга с Mac в сети 192.168.20.0/24.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "$ROOT/.env"
    set +a
fi

PROM="${PROM_URL:-http://192.168.20.153:9090}"
GRAFANA="${GRAFANA_URL:-http://192.168.20.153:3000}"
ALERTMANAGER="${ALERTMANAGER_URL:-http://192.168.20.153:9093}"
WEBHOOK="${WEBHOOK_URL:-http://192.168.20.153:8085}"

fail=0
http_check() {
    local name="$1" url="$2"
    if curl -fsS --max-time 5 -o /dev/null "$url"; then
        echo "OK   $name"
    else
        echo "FAIL $name ($url)"
        fail=1
    fi
}

http_check "Prometheus ready" "$PROM/-/ready"
http_check "Grafana health" "$GRAFANA/api/health"
http_check "Alertmanager ready" "$ALERTMANAGER/-/ready"
http_check "Webhook health" "$WEBHOOK/healthz"

targets_json="$(curl -fsS --max-time 5 "$PROM/api/v1/targets")"
python3 - "$targets_json" <<'PY' || fail=1
import json, sys
data = json.loads(sys.argv[1])["data"]["activeTargets"]
up = sum(t["health"] == "up" for t in data)
print(f"OK   Prometheus targets: {up}/{len(data)} UP")
for t in sorted(data, key=lambda x: (x["labels"].get("job", ""), x["labels"].get("instance", ""))):
    if t["health"] != "up":
        print(f"FAIL target {t['labels'].get('instance')} job={t['labels'].get('job')}: {t.get('lastError', '')}")
if up != len(data):
    raise SystemExit(1)
PY

rules_json="$(curl -fsS --max-time 5 "$PROM/api/v1/rules")"
python3 - "$rules_json" <<'PY' || fail=1
import json, sys
groups = json.loads(sys.argv[1])["data"]["groups"]
rules = [r for g in groups for r in g["rules"]]
print(f"OK   Prometheus alert rules: {len(rules)}")
if len(rules) < 8:
    raise SystemExit(1)
PY

up_json="$(curl -fsS --get --data-urlencode 'query=up{job="node"}' "$PROM/api/v1/query")"
python3 - "$up_json" <<'PY' || fail=1
import json, sys
result = json.loads(sys.argv[1])["data"]["result"]
states = {r["metric"].get("instance"): r["value"][1] for r in result}
print(f"OK   Node targets: {states}")
if states.get("srvapp") != "1" or states.get("srvbd") != "1":
    raise SystemExit(1)
PY

container_json="$(curl -fsS --get --data-urlencode 'query=count(container_cpu_usage_seconds_total{name=~".+"})' "$PROM/api/v1/query")"
python3 - "$container_json" <<'PY' || fail=1
import json, sys
result = json.loads(sys.argv[1])["data"]["result"]
count = int(float(result[0]["value"][1])) if result else 0
print(f"OK   Container CPU series: {count}")
if count < 1:
    print("FAIL cAdvisor контейнерные метрики отсутствуют")
    raise SystemExit(1)
PY

if [ -n "${CI_WEBHOOK_TOKEN:-}" ]; then
    if curl -fsS --max-time 5 -H "X-Webhook-Token: $CI_WEBHOOK_TOKEN" \
        -o /dev/null "$WEBHOOK/events?limit=1"; then
        echo "OK   Webhook events endpoint (authorized)"
    else
        echo "FAIL Webhook events endpoint"
        fail=1
    fi
else
    echo "SKIP Webhook authorized check: CI_WEBHOOK_TOKEN не задан"
fi

if [ "$fail" -ne 0 ]; then
    echo "Smoke check: FAIL"
    exit 1
fi
echo "Smoke check: PASS"
