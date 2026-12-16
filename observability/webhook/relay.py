"""Webhook receiver for monitoring and CI/CD events.

POST /alerts  — Alertmanager generic webhook payloads (always stored).
POST /ci      — deployment/CI notifications (token-protected when CI_WEBHOOK_TOKEN is set).
GET  /healthz — liveness probe.
GET  /events  — last N stored events (token-protected when CI_WEBHOOK_TOKEN is set).

ALERT_WEBHOOK_URL is optional: when set, Alertmanager payloads are forwarded there.
The event body is never written to stdout; only the local JSONL sink is used.
"""

import hmac
import json
import os
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.request import Request, urlopen

DESTINATION = os.environ.get("ALERT_WEBHOOK_URL", "").strip()
TOKEN = os.environ.get("CI_WEBHOOK_TOKEN", "")
LOG_FILE = Path(os.environ.get("WEBHOOK_LOG_FILE", "/data/events.jsonl"))
MAX_BODY = 1024 * 1024
MAX_EVENTS = 100
WRITE_LOCK = threading.Lock()


def authorized(handler: BaseHTTPRequestHandler) -> bool:
    if not TOKEN:
        return True
    supplied = handler.headers.get("X-Webhook-Token", "")
    return hmac.compare_digest(supplied, TOKEN)


def store_event(path: str, payload: object) -> None:
    record = {
        "received_at": datetime.now(timezone.utc).isoformat(),
        "path": path,
        "payload": payload,
    }
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n"
    with WRITE_LOCK:
        with LOG_FILE.open("a", encoding="utf-8") as stream:
            stream.write(line)


def read_events(limit: int) -> list[dict]:
    if not LOG_FILE.exists():
        return []
    with WRITE_LOCK:
        lines = LOG_FILE.read_text(encoding="utf-8").splitlines()
    events = []
    for line in lines[-limit:]:
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return events


class Handler(BaseHTTPRequestHandler):
    server_version = "AuctionHubWebhook/1.0"

    def _reply(self, status: int, body: object | None = None) -> None:
        data = b"" if body is None else json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/healthz":
            self._reply(200, {"status": "ok"})
            return
        if path == "/events":
            if not authorized(self):
                self._reply(401, {"error": "unauthorized"})
                return
            limit = 20
            query = self.path.split("?", 1)[1] if "?" in self.path else ""
            for part in query.split("&"):
                if part.startswith("limit="):
                    try:
                        limit = max(1, min(MAX_EVENTS, int(part.split("=", 1)[1])))
                    except ValueError:
                        pass
            self._reply(200, {"events": read_events(limit)})
            return
        self._reply(404, {"error": "not found"})

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0]
        if path not in ("/alerts", "/ci"):
            self._reply(404, {"error": "not found"})
            return
        if path == "/ci" and not authorized(self):
            self._reply(401, {"error": "unauthorized"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._reply(400, {"error": "invalid content length"})
            return
        if length <= 0 or length > MAX_BODY:
            self._reply(413 if length > MAX_BODY else 400, {"error": "invalid body size"})
            return

        try:
            payload = json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._reply(400, {"error": "invalid json"})
            return

        try:
            store_event(path, payload)
        except OSError:
            self._reply(500, {"error": "cannot persist event"})
            return

        if path == "/alerts" and DESTINATION:
            request = Request(
                DESTINATION,
                data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            try:
                with urlopen(request, timeout=8) as response:
                    response.read()
            except Exception:
                # Body/URL are intentionally not logged.
                self._reply(502, {"error": "forwarding failed"})
                return

        self._reply(202, {"status": "accepted"})

    def log_message(self, fmt: str, *args: object) -> None:
        # Do not log payloads, headers or webhook URLs.
        return


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", 8080), Handler)
    server.serve_forever()
