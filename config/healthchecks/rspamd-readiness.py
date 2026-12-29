#!/usr/bin/env python3
"""Rspamd READINESS probe (host-side, authenticated).

Liveness (unauthenticated GET /ping inside the container) is the Podman
HealthCmd. Readiness is the authenticated controller endpoint GET /ready,
which Rspamd 4.3.5 exposes and which returns HTTP 200 {"success": true} once
the controller worker is ready (HTTP 401 without or with a wrong password).
IMPORTANT: /ready reflects the controller worker only, NOT Redis availability
(or Unbound/DNS/end-to-end mail processing). Rspamd can stay ready during a
Redis outage with cached dynamic state while Dynconf/history/Hyperscan-refresh/
Bayes writes fail; monitor Redis health and memory separately.

The controller password is read at runtime from the local 0600 file (never
printed, never passed via argv). Exit 0 only when /ready returns HTTP 200
with success=true and /ping still answers 200 pong.

Usage: python3 config/healthchecks/rspamd-readiness.py [--wait SECONDS]
Env: PODMAN_RSPAMD_CONTROLLER_PW_FILE (default ~/podman-rspamd/secrets/controller-password)
     PODMAN_RSPAMD_CONTROLLER_URL     (default http://127.0.0.1:11334)
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

PW_FILE = Path(
    os.environ.get(
        "PODMAN_RSPAMD_CONTROLLER_PW_FILE",
        str(Path.home() / "podman-rspamd/secrets/controller-password"),
    )
)
BASE = os.environ.get("PODMAN_RSPAMD_CONTROLLER_URL", "http://127.0.0.1:11334").rstrip("/")


def get(path: str, headers: dict | None = None, timeout: float = 5.0):
    req = urllib.request.Request(f"{BASE}{path}", headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except Exception as exc:  # connection refused/timeout while starting
        return None, str(exc).encode()


def ready_once() -> tuple[bool, str]:
    status, body = get("/ping")
    if status != 200 or body.strip() != b"pong":
        return False, f"liveness /ping failed (status={status})"
    try:
        pw = PW_FILE.read_text(encoding="utf-8").strip()
    except OSError as exc:
        return False, f"cannot read controller password file: {exc}"
    if not pw:
        return False, "controller password file is empty"
    status, body = get("/ready", headers={"Password": pw})
    if status != 200:
        return False, f"readiness /ready returned HTTP {status}"
    try:
        parsed = json.loads(body)
    except json.JSONDecodeError:
        return False, "readiness /ready did not return JSON"
    if parsed.get("success") is not True:
        return False, f"readiness /ready success={parsed.get('success')!r}"
    return True, "readiness /ready HTTP 200 success=true; liveness /ping HTTP 200 pong"


def main() -> int:
    wait = 0
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "--wait":
        wait = int(args[1])
    elif args:
        print(__doc__, file=sys.stderr)
        return 2
    start = time.monotonic()
    last = "not checked"
    ok = False
    while True:
        ok, msg = ready_once()
        last = msg
        if ok or time.monotonic() - start >= wait:
            break
        time.sleep(1)
    print(("READY " if ok else "NOT_READY ") + last)
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
