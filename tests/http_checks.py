#!/usr/bin/env python3
"""HTTP/controller/scan checks for a running podman-rspamd stack.

Reads the controller password from a local 0600 file at runtime and never
prints it. All messages used here are synthetic fixtures from tests/fixtures.

Environment:
  PODMAN_RSPAMD_CONTROLLER_URL       default http://127.0.0.1:11334
  PODMAN_RSPAMD_NORMAL_URL           default http://127.0.0.1:11333
  PODMAN_RSPAMD_MILTER_HOST/PORT     default 127.0.0.1:11332 (used by milter_probe)
  PODMAN_RSPAMD_CONTROLLER_PW_FILE   default ~/podman-rspamd/secrets/controller-password

Usage: python3 tests/http_checks.py {ping|ready|auth|scan|milter|learn-known|learn-fresh|bayes-known|bayes-limited|all}
Exit code 0 only if every requested check passes.
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

sys.dont_write_bytecode = True  # keep the repository tree free of __pycache__
import milter_probe

FIXTURES = Path(__file__).resolve().parent / "fixtures"
CONTROLLER = os.environ.get("PODMAN_RSPAMD_CONTROLLER_URL", "http://127.0.0.1:11334").rstrip("/")
NORMAL = os.environ.get("PODMAN_RSPAMD_NORMAL_URL", "http://127.0.0.1:11333").rstrip("/")
PW_FILE = Path(
    os.environ.get(
        "PODMAN_RSPAMD_CONTROLLER_PW_FILE",
        str(Path.home() / "podman-rspamd/secrets/controller-password"),
    )
)
WRONG_PASSWORD = "wrong-podman-rspamd-password-not-the-secret"
# Publicly documented upstream Rspamd default controller password. It must
# never grant access once the generated controller secret is configured.
UPSTREAM_DEFAULT_PASSWORD = "q1"

failures = 0


def ok(msg: str) -> None:
    print(f"OK   {msg}")


def fail(msg: str) -> None:
    global failures
    failures += 1
    print(f"FAIL {msg}")


def request(url: str, data: bytes | None = None, headers: dict | None = None):
    req = urllib.request.Request(
        url, data=data, headers=headers or {}, method="POST" if data is not None else "GET"
    )
    try:
        with urllib.request.urlopen(req, timeout=45) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def controller_password() -> str:
    return PW_FILE.read_text(encoding="utf-8").strip()


def scan(fixture: str, data: bytes | None = None):
    if data is None:
        data = (FIXTURES / fixture).read_bytes()
    status, body = request(
        f"{NORMAL}/checkv2", data=data, headers={"Content-Type": "message/rfc822"}
    )
    try:
        parsed = json.loads(body) if status == 200 else None
    except json.JSONDecodeError:
        parsed = None
    return status, parsed, body


def check_ping() -> None:
    status, body = request(f"{CONTROLLER}/ping")
    if status == 200 and body.strip() == b"pong":
        ok("controller /ping unauthenticated: HTTP 200 body=pong (liveness endpoint)")
    else:
        fail(f"controller /ping expected 200 pong, got HTTP {status} body={body[:60]!r}")


def check_ready() -> None:
    """Readiness endpoint /ready: authenticated, distinct from /ping liveness."""
    status, _ = request(f"{CONTROLLER}/ready")
    if status == 401:
        ok("controller /ready without credentials: HTTP 401 (refused)")
    else:
        fail(f"controller /ready without credentials expected 401, got {status}")
    status, _ = request(f"{CONTROLLER}/ready", headers={"Password": WRONG_PASSWORD})
    if status == 401:
        ok("controller /ready with wrong password: HTTP 401 (refused)")
    else:
        fail(f"controller /ready with wrong password expected 401, got {status}")
    status, _ = request(f"{CONTROLLER}/ready", headers={"Password": UPSTREAM_DEFAULT_PASSWORD})
    if status == 401:
        ok("controller /ready with upstream default password q1: HTTP 401 (refused)")
    else:
        fail(f"controller /ready with upstream default password q1 expected 401, got {status}")
    status, body = request(f"{CONTROLLER}/ready", headers={"Password": controller_password()})
    parsed = None
    if status == 200:
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError:
            parsed = None
    if status == 200 and isinstance(parsed, dict) and parsed.get("success") is True:
        ok("controller /ready with configured password (read from 0600 file): HTTP 200 success=true (readiness endpoint)")
    else:
        fail(f"controller /ready expected 200 success=true, got HTTP {status} body={body[:80]!r}")


def check_auth() -> None:
    pw = controller_password()
    status, _ = request(f"{CONTROLLER}/stat")
    if status == 401:
        ok("controller /stat without credentials: HTTP 401 (refused)")
    else:
        fail(f"controller /stat without credentials expected 401, got {status}")
    status, _ = request(f"{CONTROLLER}/stat", headers={"Password": WRONG_PASSWORD})
    if status == 401:
        ok("controller /stat with wrong password: HTTP 401 (refused)")
    else:
        fail(f"controller /stat with wrong password expected 401, got {status}")
    status, _ = request(f"{CONTROLLER}/stat", headers={"Password": UPSTREAM_DEFAULT_PASSWORD})
    if status == 401:
        ok("controller /stat (read) with upstream default password q1: HTTP 401 (refused)")
    else:
        fail(f"controller /stat (read) with upstream default password q1 expected 401, got {status}")
    status, _ = request(
        f"{CONTROLLER}/learnham",
        data=(FIXTURES / "learn-ham.eml").read_bytes(),
        headers={"Password": UPSTREAM_DEFAULT_PASSWORD, "Content-Type": "message/rfc822"},
    )
    if status == 401:
        ok("controller /learnham (write) with upstream default password q1: HTTP 401 (refused)")
    else:
        fail(f"controller /learnham (write) with upstream default password q1 expected 401, got {status}")
    status, _ = request(
        f"{CONTROLLER}/saveactions",
        data=b"{}",
        headers={"Password": UPSTREAM_DEFAULT_PASSWORD, "Content-Type": "application/json"},
    )
    if status == 401:
        ok("controller /saveactions (config write) with upstream default password q1: HTTP 401 (refused)")
    else:
        fail(f"controller /saveactions (config write) with upstream default password q1 expected 401, got {status}")
    status, body = request(f"{CONTROLLER}/stat", headers={"Password": pw})
    if status == 200:
        try:
            info = json.loads(body)
            version = info.get("version")
        except json.JSONDecodeError:
            version = None
        ok(f"controller /stat with configured password (read from 0600 file): HTTP 200 version={version}")
    else:
        fail(f"controller /stat with configured password expected 200, got {status}")


def check_scan() -> None:
    status, benign, raw = scan("benign.eml")
    if status != 200 or benign is None:
        fail(f"benign scan HTTP {status} body={raw[:120]!r}")
    else:
        symbols = benign.get("symbols") or {}
        score = float(benign.get("score", 99))
        blocked = sorted(s for s in symbols if "BLOCKED" in s)
        conditions = [
            benign.get("action") == "no action",
            score < float(benign.get("required_score", 15.0)),
            not benign.get("is_skipped"),
            "GTUBE" not in symbols,
            "BAYES_SPAM" not in symbols,
            # With recursive Unbound the resolver must not be refused by
            # DNSBL/URIBL/SURBL/DNSWL/Spamhaus (no *_BLOCKED symbols).
            not blocked,
        ]
        summary = (
            f"action={benign.get('action')} score={score} required={benign.get('required_score')} "
            f"milter={bool(benign.get('milter'))} symbols={len(symbols)} blocked_symbols={blocked} skipped={benign.get('is_skipped')}"
        )
        if all(conditions):
            ok(f"synthetic benign scan via normal worker: HTTP 200 {summary}")
        else:
            fail(f"synthetic benign scan incoherent: HTTP 200 {summary}")

    status, gtube, raw = scan("gtube.eml")
    if status != 200 or gtube is None:
        fail(f"GTUBE scan HTTP {status} body={raw[:120]!r}")
    else:
        symbols = gtube.get("symbols") or {}
        conditions = [
            gtube.get("action") == "reject",
            float(gtube.get("score", 0)) == 15.0,
            gtube.get("passthrough_module") == "GTUBE",
            gtube.get("is_skipped") is True,
            list(symbols.keys()) == ["GTUBE"],
        ]
        summary = (
            f"action={gtube.get('action')} score={gtube.get('score')} "
            f"passthrough={gtube.get('passthrough_module')} skipped={gtube.get('is_skipped')} "
            f"symbols={list(symbols.keys())}"
        )
        if all(conditions):
            ok(f"synthetic GTUBE scan via normal worker: HTTP 200 {summary}")
        else:
            fail(f"synthetic GTUBE scan incoherent: HTTP 200 {summary}")


def check_milter() -> None:
    """Functional Milter protocol checks (handshake + benign accept + GTUBE reject)."""
    for passed, msg in milter_probe.run_checks():
        if passed:
            ok(msg)
        else:
            fail(msg)


def _learn(endpoint: str, data: bytes):
    return request(
        f"{CONTROLLER}{endpoint}",
        data=data,
        headers={"Password": controller_password(), "Content-Type": "message/rfc822"},
    )


def check_learn_known() -> None:
    for endpoint, fixture, kind in (
        ("/learnspam", "learn-spam.eml", "spam"),
        ("/learnham", "learn-ham.eml", "ham"),
    ):
        status, body = _learn(endpoint, (FIXTURES / fixture).read_bytes())
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError:
            parsed = {}
        if status == 200 and parsed.get("success") is True:
            ok(f"{endpoint} synthetic {fixture}: HTTP 200 success=true")
        elif status == 208 and f"already learned as {kind}" in str(parsed.get("error", "")):
            ok(f"{endpoint} synthetic {fixture}: HTTP 208 already learned earlier (idempotent, state in Redis)")
        else:
            fail(f"{endpoint} synthetic {fixture}: HTTP {status} body={body[:120]!r}")


def _fresh_message(tag: str) -> bytes:
    """Return a synthetic message made of fresh random alphabetic tokens.

    Rspamd's Bayes learn condition skips re-learning messages already classified
    with high confidence in the same class. A brand-new synthetic vocabulary per
    call keeps the classifier undecided before learning, so each run is a
    genuine new sample.
    """
    token = uuid.uuid4().hex[:10]
    words = []
    alphabet = "abcdefghijklmnopqrstuvwxyz"
    rng = uuid.uuid4().int
    for i in range(26):
        rng, n = divmod(rng, len(alphabet))
        words.append((alphabet[n] + token + alphabet[(n + i) % 26]))
    body = " ".join(words)
    return (
        f"From: Podman Rspamd Fresh <fresh-{tag}@fresh.podman-rspamd.invalid>\n"
        f"To: Podman Rspamd Recipient <recipient@podman-rspamd.invalid>\n"
        f"Subject: Synthetic fresh {tag} {words[0]}\n"
        f"Date: Mon, 28 Dec 2026 08:00:05 +0000\n"
        f"Message-ID: <fresh-{tag}-{token}@fresh.podman-rspamd.invalid>\n"
        f"Received: from client.podman-rspamd.invalid (client.podman-rspamd.invalid [192.0.2.13])\n"
        f"\tby mx.podman-rspamd.invalid with ESMTP id fresh-{tag}-{token}\n"
        f"\tfor <recipient@podman-rspamd.invalid>; Mon, 28 Dec 2026 08:00:05 +0000\n"
        f"MIME-Version: 1.0\n"
        f"Content-Type: text/plain; charset=utf-8\n\n"
        f"Synthetic fresh test {tag} {token} {body}.\n"
    ).encode("utf-8")


def check_learn_fresh() -> None:
    # Rspamd 4.3.5 Bayesian classification only produces a decision once both
    # classes have enough training samples; teach two brand-new synthetic
    # messages per class so this check is deterministic even on a fresh Redis.
    ham_a = _fresh_message("ham-a")
    ham_b = _fresh_message("ham-b")
    spam_a = _fresh_message("spam-a")
    spam_b = _fresh_message("spam-b")
    for label, msg in (("ham-a", ham_a), ("ham-b", ham_b)):
        status, body = _learn("/learnham", msg)
        if status == 200 and json.loads(body).get("success") is True:
            ok(f"POST /learnham with fresh synthetic message {label}: HTTP 200 success=true (write via Redis)")
        else:
            fail(f"POST /learnham fresh message {label}: HTTP {status} body={body[:120]!r}")
    for label, msg in (("spam-a", spam_a), ("spam-b", spam_b)):
        status, body = _learn("/learnspam", msg)
        if status == 200 and json.loads(body).get("success") is True:
            ok(f"POST /learnspam with fresh synthetic message {label}: HTTP 200 success=true (write via Redis)")
        else:
            fail(f"POST /learnspam fresh message {label}: HTTP {status} body={body[:120]!r}")

    status, result, raw = scan("fresh-spam", data=spam_b)
    symbols = (result or {}).get("symbols") or {}
    # Bayes updates may become visible a moment after the learn call returns.
    for _ in range(10):
        if status == 200 and result and "BAYES_SPAM" in symbols:
            break
        time.sleep(1)
        status, result, raw = scan("fresh-spam", data=spam_b)
        symbols = (result or {}).get("symbols") or {}
    if status == 200 and result and "BAYES_SPAM" in symbols:
        ok(
            "scan of freshly learned synthetic spam: HTTP 200 "
            f"action={result.get('action')} score={result.get('score')} "
            f"BAYES_SPAM={symbols['BAYES_SPAM'].get('score')} (read back from Redis)"
        )
    else:
        fail(f"scan after fresh spam learn did not show BAYES_SPAM: HTTP {status} symbols={list(symbols.keys())}")

    status, result, raw = scan("fresh-ham", data=ham_b)
    symbols = (result or {}).get("symbols") or {}
    if status == 200 and result and "BAYES_SPAM" not in symbols:
        ok(
            "scan of freshly learned synthetic ham: HTTP 200 "
            f"action={result.get('action')} score={result.get('score')} symbols={list(symbols.keys())} no BAYES_SPAM"
        )
    else:
        fail(f"scan after fresh ham learn incoherent: HTTP {status} symbols={list(symbols.keys())}")


def check_bayes_limited() -> None:
    """Deployment profile: learning works via Redis, but the default
    min_learns=200 threshold is not bypassed by one synthetic sample per class."""
    check_learn_known()
    for fixture, label in (("learn-spam.eml", "spam"), ("learn-ham.eml", "ham")):
        status, result, raw = scan(fixture)
        symbols = (result or {}).get("symbols") or {}
        if status == 200 and result and "BAYES_SPAM" not in symbols:
            ok(
                f"deployment profile keeps Bayes undecided for {label} after one learn "
                f"(min_learns=200 threshold not reduced): HTTP 200 action={result.get('action')} "
                f"score={result.get('score')} symbols={len(symbols)}"
            )
        else:
            fail(
                f"deployment profile Bayes emitted BAYES_SPAM for {label} below min_learns=200: "
                f"HTTP {status} symbols={list(symbols.keys())}"
            )


def check_bayes_known() -> None:
    status, result, raw = scan("learn-spam.eml")
    symbols = (result or {}).get("symbols") or {}
    if status == 200 and result and "BAYES_SPAM" in symbols:
        ok(
            "scan of previously learned synthetic spam still shows BAYES_SPAM: "
            f"HTTP 200 action={result.get('action')} score={result.get('score')} "
            f"BAYES_SPAM={symbols['BAYES_SPAM'].get('score')}"
        )
    else:
        fail(f"known spam fixture lost BAYES_SPAM state: HTTP {status} symbols={list(symbols.keys())}")
    status, result, raw = scan("learn-ham.eml")
    symbols = (result or {}).get("symbols") or {}
    if status == 200 and result and "BAYES_SPAM" not in symbols and result.get("action") == "no action":
        ok(
            "scan of previously learned synthetic ham still clean: "
            f"HTTP 200 action={result.get('action')} score={result.get('score')} no BAYES_SPAM"
        )
    else:
        fail(f"known ham fixture incoherent: HTTP {status} action={(result or {}).get('action')} symbols={list(symbols.keys())}")


CHECKS = {
    "ping": check_ping,
    "ready": check_ready,
    "auth": check_auth,
    "scan": check_scan,
    "milter": check_milter,
    "learn-known": check_learn_known,
    "learn-fresh": check_learn_fresh,
    "bayes-known": check_bayes_known,
    "bayes-limited": check_bayes_limited,
}


def main() -> int:
    arg = sys.argv[1] if len(sys.argv) > 1 else "all"
    if arg == "all":
        for fn in CHECKS.values():
            fn()
    elif arg in CHECKS:
        CHECKS[arg]()
    else:
        print(__doc__)
        return 2
    print(f"SUMMARY failures={failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
