#!/usr/bin/env bash
# Локальная и CI-проверка конфигурации наблюдаемости.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

for f in \
    compose.observability.yaml \
    node-exporter/compose.yaml \
    prometheus/prometheus.yml \
    prometheus/alerts.yml \
    blackbox/blackbox.yml \
    alertmanager/alertmanager.yml \
    grafana/dashboards/auctionhub.json \
    alloy/config.alloy \
    loki/loki.yml \
    webhook/relay.py \
    webhook/notify.py; do
    test -s "$f" || { echo "missing/empty: $f" >&2; exit 1; }
done

python3 - <<'PY'
import json
from pathlib import Path

dashboard = json.loads(Path("grafana/dashboards/auctionhub.json").read_text())
assert dashboard["title"] == "AuctionHub — Observability"
assert len(dashboard["panels"]) >= 8
container_exprs = {
    target["expr"]
    for panel in dashboard["panels"]
    if panel.get("title", "").startswith("Контейнеры")
    for target in panel.get("targets", [])
}
assert any("container_cpu_usage_seconds_total" in e for e in container_exprs)
assert any("container_memory_working_set_bytes" in e for e in container_exprs)

alerts = Path("prometheus/alerts.yml").read_text()
for name in (
    "AuctionHubHealthcheckFailed",
    "AuctionHubSlowResponse",
    "HostDown",
    "HostHighCpuUsage",
    "HostMemoryPressure",
    "HostDiskSpaceLow",
    "HostNetworkErrors",
):
    assert name in alerts, f"missing alert: {name}"

prometheus = Path("prometheus/prometheus.yml").read_text()
assert "192.168.20.154:9100" in prometheus, "srvbd node-exporter target is missing"
assert "http://192.168.20.153:8081/health" in prometheus, "staging health target is missing"
assert "http://192.168.20.153:8080/health" in prometheus, "production health target is missing"
assert "alertmanager:9093" in prometheus, "Prometheus alerting target is missing"

compose = Path("compose.observability.yaml").read_text()
for service in (
    "prometheus:",
    "grafana:",
    "node-exporter:",
    "cadvisor:",
    "blackbox:",
    "alertmanager:",
    "loki:",
    "alloy:",
    "webhook-relay:",
):
    assert service in compose, f"missing service: {service}"
assert "-containerd-namespace=moby" in compose, "cAdvisor containerd runtime is not configured"
assert "/run/containerd/containerd.sock:/run/containerd/containerd.sock:ro" in compose

relay = Path("webhook/relay.py").read_text()
compile(relay, "webhook/relay.py", "exec")
assert '"/alerts"' in relay and '"/ci"' in relay

notify = Path("webhook/notify.py").read_text()
compile(notify, "webhook/notify.py", "exec")
assert "X-Webhook-Token" in notify

print("Observability config smoke checks: PASS")
PY

if command -v docker >/dev/null 2>&1; then
    GRAFANA_PASSWORD="${GRAFANA_PASSWORD:-validation-only-password}" \
        docker compose -f compose.observability.yaml config --quiet
    NODE_EXPORTER_LISTEN_ADDRESS="${NODE_EXPORTER_LISTEN_ADDRESS:-192.168.20.154:9100}" \
        docker compose -f node-exporter/compose.yaml config --quiet
fi
