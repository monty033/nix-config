#!/usr/bin/env python3
"""Post a hardware-drift payload to Gotify and to Hermes' signed hw-drift route.

Invoked from the p4-drift-check and starlord-vfio-probe checks with the JSON
payload on stdin.  Each delivery leg reads only its own secret from
/run/secrets; the Hermes leg never reads the Gotify token, and a failure on
one leg does not stop the other from being attempted.
"""

import hashlib
import hmac
import json
import sys
import time
import urllib.error
import urllib.request

GOTIFY_URL = "https://notify.montycasa.com/message"
GOTIFY_TOKEN_FILE = "/run/secrets/hw-drift-gotify-token"
WEBHOOK_URL = "http://192.168.86.126:8644/webhooks/hw-drift"
WEBHOOK_SECRET_FILE = "/run/secrets/hermes-webhook-hw-drift"


def log(message: str) -> None:
    print(f"hw-drift-notify: {message}", file=sys.stderr, flush=True)


def read_secret(path: str) -> str:
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read().strip()


def send_hermes_webhook(raw_body: bytes) -> None:
    secret = read_secret(WEBHOOK_SECRET_FILE)
    if not secret:
        raise RuntimeError("webhook secret file is empty")
    timestamp = str(int(time.time()))
    signed = timestamp.encode("ascii") + b"." + raw_body
    signature = hmac.new(secret.encode("utf-8"), signed, hashlib.sha256).hexdigest()
    request = urllib.request.Request(
        WEBHOOK_URL,
        data=raw_body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "X-Webhook-Timestamp": timestamp,
            "X-Webhook-Signature-V2": signature,
        },
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        status = response.status
        response.read()
    log(f"hermes webhook delivered (HTTP {status})")


def send_gotify(payload: dict) -> None:
    token = read_secret(GOTIFY_TOKEN_FILE)
    if not token:
        raise RuntimeError("Gotify token file is empty")
    failed = payload.get("failed_checks") or []
    message = "failed checks: " + ", ".join(str(check) for check in failed)
    body = json.dumps(
        {
            "title": f"hw-drift {payload.get('host', 'unknown')}",
            "message": message,
            "priority": 8,
        }
    ).encode("utf-8")
    request = urllib.request.Request(
        GOTIFY_URL,
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "X-Gotify-Key": token,
        },
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        status = response.status
        response.read()
    log(f"gotify delivered (HTTP {status})")


def main() -> int:
    raw_body = sys.stdin.buffer.read()
    if not raw_body.strip():
        log("empty payload on stdin")
        return 2
    try:
        payload = json.loads(raw_body)
    except json.JSONDecodeError as exc:
        log(f"invalid JSON payload: {exc}")
        return 2
    if not isinstance(payload, dict):
        log("payload must be a JSON object")
        return 2

    ok = True
    # Each leg is caught separately: the signed agent wake must still be
    # attempted when Gotify is down, and vice versa.
    try:
        send_hermes_webhook(raw_body)
    except Exception as exc:  # noqa: BLE001 - report both legs independently
        ok = False
        log(f"hermes webhook failed: {type(exc).__name__}: {exc}")
    try:
        send_gotify(payload)
    except Exception as exc:  # noqa: BLE001 - report both legs independently
        ok = False
        log(f"gotify failed: {type(exc).__name__}: {exc}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
