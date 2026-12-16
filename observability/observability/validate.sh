#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
for f in compose.observability.yaml observability/prometheus/prometheus.yml observability/prometheus/alerts.yml observability/blackbox/blackbox.yml observability/alertmanager/alertmanager.yml observability/grafana/dashboards/auctionhub.json observability/alloy/config.alloy observability/loki/loki.yml observability/webhook/relay.py; do
  test -s "$f" || { echo "missing/empty: $f" >&2; exit 1; }
done
python3 - <<'PY'
import json
from pathlib import Path
d=json.loads(Path("observability/grafana/dashboards/auctionhub.json").read_text())
assert d["title"] == "AuctionHub — Observability"
assert len(d["panels"]) >= 8
p=Path("observability/prometheus/alerts.yml").read_text()
for name in ("AuctionHubHealthcheckFailed", "AuctionHubSlowResponse", "HostMemoryPressure"):
    assert name in p, f"missing alert: {name}"
c=Path("compose.observability.yaml").read_text()
for service in ("prometheus:", "grafana:", "node-exporter:", "cadvisor:", "blackbox:", "alertmanager:", "loki:", "alloy:", "webhook-relay:"):
    assert service in c, f"missing service: {service}"
print("Observability config smoke checks: PASS")
PY
