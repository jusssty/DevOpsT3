#!/usr/bin/env python3
"""Send a CI/CD deployment event to the local webhook receiver."""

import ipaddress
import json
import os
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import ProxyHandler, Request, build_opener, urlopen

CONTEXT_ENV = (
    "GITHUB_REPOSITORY",
    "GITHUB_WORKFLOW",
    "GITHUB_RUN_ID",
    "GITHUB_RUN_ATTEMPT",
    "GITHUB_SERVER_URL",
    "GITHUB_SHA",
    "GITHUB_REF_NAME",
    "GITHUB_EVENT_NAME",
)


def is_direct_target(url: str) -> bool:
    """Local/LAN targets must bypass system HTTP proxies (macOS runner)."""
    host = (urlsplit(url).hostname or "").lower()
    if host in ("localhost",) or host.endswith(".local") or "." not in host:
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    return address.is_private or address.is_loopback or address.is_link_local


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: notify.py <status> [message]", file=sys.stderr)
        return 2

    status = sys.argv[1]
    message = sys.argv[2] if len(sys.argv) > 2 else ""
    url = os.environ.get("WEBHOOK_URL", "http://192.168.20.153:8085/ci")
    token = os.environ.get("WEBHOOK_TOKEN", "")
    if not token:
        print("WEBHOOK_TOKEN is not set; skipping webhook notification")
        return 0

    payload = {
        "source": "auctionhub-ci-cd",
        "status": status,
        "message": message,
        "context": {
            name.lower(): os.environ[name]
            for name in CONTEXT_ENV
            if os.environ.get(name)
        },
    }
    request = Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "X-Webhook-Token": token,
        },
        method="POST",
    )
    opener = build_opener(ProxyHandler({})) if is_direct_target(url) else None
    try:
        if opener is not None:
            with opener.open(request, timeout=10) as response:
                response.read()
        else:
            with urlopen(request, timeout=10) as response:
                response.read()
    except (HTTPError, URLError, TimeoutError) as exc:
        print(f"Webhook notification failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    print(f"Webhook notification sent: status={status}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
