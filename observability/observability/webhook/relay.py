import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.request import Request, urlopen

DESTINATION = os.environ["ALERT_WEBHOOK_URL"]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        payload = self.rfile.read(length)
        try:
            json.loads(payload)
            req = Request(DESTINATION, data=payload, headers={"Content-Type": "application/json"}, method="POST")
            with urlopen(req, timeout=8) as response:
                self.send_response(response.status)
                self.end_headers()
        except Exception:
            self.send_response(502)
            self.end_headers()
    def log_message(self, fmt, *args):
        # Не печатать payload/URL, чтобы случайно не раскрыть данные webhook.
        pass

HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
