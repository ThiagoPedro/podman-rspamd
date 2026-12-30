#!/usr/bin/env python3
"""Authenticated checks for the stateless profile (synthetic fixtures only).

Reads the controller password from a local 0600 file and never prints it.
Environment:
  PODMAN_RSPAMD_CONTROLLER_URL       default http://127.0.0.1:11334
  PODMAN_RSPAMD_NORMAL_URL           default http://127.0.0.1:11333
  PODMAN_RSPAMD_CONTROLLER_PW_FILE   default ~/podman-rspamd/secrets/controller-password

Modes: auth, ready, scan-gtube, scan-benign, history, dynconf-set-actions,
dynconf-reset-actions, dynconf-set-scores, dynconf-reset-scores,
dynconf-dump-actions, dynconf-dump-scores, wait-scan-score WANT [SECONDS]
"""
from __future__ import annotations

import email.utils
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
FIX = ROOT / "fixtures"
CTRL = os.environ.get("PODMAN_RSPAMD_CONTROLLER_URL", "http://127.0.0.1:11334").rstrip("/")
NORMAL = os.environ.get("PODMAN_RSPAMD_NORMAL_URL", "http://127.0.0.1:11333").rstrip("/")
PW_FILE = Path(
    os.environ.get(
        "PODMAN_RSPAMD_CONTROLLER_PW_FILE",
        str(Path.home() / "podman-rspamd/secrets/controller-password"),
    )
)


def req(url: str, data: bytes | None = None, headers: dict | None = None, timeout: float = 15):
    r = urllib.request.Request(url, data=data, headers=headers or {})
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except Exception as exc:  # connection refused/timeout
        return None, str(exc).encode()


def password() -> str:
    return PW_FILE.read_text(encoding="utf-8").rstrip("\n")


def auth_headers() -> dict:
    return {"Password": password()}


def scan(name: str):
    data = (FIX / name).read_bytes()
    # The synthetic benign fixture has a fixed header date; Rspamd adds
    # DATE_IN_PAST (+1.0) once the wall clock is >48 h past it, making the
    # fixed expected baseline score (1.2) drift with test date. Refresh only
    # that Date header in memory at send time; the repository fixture and all
    # assertions stay unchanged. (R06 test stability fix, not a product change.)
    if name == "benign.eml":
        text = data.decode("utf-8")
        text = re.sub(
            r"^Date: .*$",
            "Date: " + email.utils.formatdate(None, localtime=False, usegmt=True),
            text,
            count=1,
            flags=re.M,
        )
        data = text.encode("utf-8")
    st, body = req(NORMAL + "/checkv2", data=data, headers={"Content-Type": "message/rfc822"}, timeout=25)
    action = "?"; score = "?"; symbols = []
    if st == 200:
        try:
            j = json.loads(body)
            action = j.get("action", "?")
            score = j.get("score", "?")
            symbols = sorted((j.get("symbols") or {}).keys())
        except Exception:
            pass
    return st, action, score, symbols


def main() -> int:
    mode = sys.argv[1]
    if mode == "auth":
        for path in ("/ready", "/stat"):
            out = []
            for headers, label in (({}, "noauth"), ({"Password": "wrong-r05"}, "wrong"),
                                   ({"Password": "q1"}, "q1"), (auth_headers(), "correct")):
                st, _ = req(CTRL + path, headers=headers)
                out.append(f"{label}={st}")
            print(f"{path} " + " ".join(out))
        return 0
    if mode == "ready":
        st, _ = req(CTRL + "/ready", headers=auth_headers())
        st2, _ = req(CTRL + "/ping")
        print(f"ready_http={st} ping_http={st2}")
        return 0
    if mode == "scan-gtube":
        st, action, score, _ = scan("gtube.eml")
        print(f"scan_gtube_http={st} action={action} score={score}")
        return 0
    if mode == "scan-benign":
        st, action, score, symbols = scan("benign.eml")
        print(f"scan_benign_http={st} action={action} score={score} symbols={len(symbols)}")
        return 0
    if mode == "history":
        st, body = req(CTRL + "/history", headers=auth_headers())
        rows = None
        try:
            j = json.loads(body)
            if isinstance(j, dict):
                for key in ("rows", "history"):
                    if isinstance(j.get(key), list):
                        rows = len(j[key])
                        break
        except Exception:
            pass
        print(f"history_http={st} bytes={len(body)} rows={rows}")
        return 0 if st == 200 and rows is not None else 1
    if mode in ("dynconf-set-actions", "dynconf-set-scores"):
        module = "actions" if mode.endswith("actions") else "scores"
        body = b'{"reject": 21.0}' if module == "actions" else b'{"MIME_GOOD": 7.0}'
        st, resp = req(CTRL + f"/plugins/dynconf/set?module={module}", data=body,
                       headers={**auth_headers(), "Content-Type": "application/json"})
        print(f"dynconf_{module}_set_http={st} success={b'success' in resp}")
        return 0 if st == 200 and b"success" in resp else 1
    if mode in ("dynconf-reset-actions", "dynconf-reset-scores"):
        module = "actions" if mode.endswith("actions") else "scores"
        st, resp = req(CTRL + f"/plugins/dynconf/reset?module={module}", data=b"", headers=auth_headers())
        print(f"dynconf_{module}_reset_http={st} success={b'success' in resp}")
        return 0 if st == 200 and b"success" in resp else 1
    if mode in ("dynconf-dump-actions", "dynconf-dump-scores"):
        module = "actions" if mode.endswith("actions") else "scores"
        st, resp = req(CTRL + f"/plugins/dynconf/dump?module={module}", headers=auth_headers())
        plain = {}
        eff = {}
        enabled = None
        backends = []
        if st == 200:
            try:
                d = json.loads(resp).get("data", {})
                enabled = d.get("enabled")
                backends = sorted((d.get("backends") or {}).keys())
                m = (d.get("modules") or {}).get(module) or {}
                for src, val in (m.get("overrides") or {}).items():
                    if isinstance(val, dict) and isinstance(val.get("values"), dict):
                        plain[src] = val["values"]
                e = m.get("effective")
                if isinstance(e, dict):
                    for key in ("reject", "add_header", "rewrite_subject", "greylist", "MIME_GOOD"):
                        if key in e:
                            eff[key] = e[key]
            except Exception:
                pass
        print(f"dynconf_{module}_dump_http={st} enabled={enabled} backends={backends} "
              f"overrides={plain} effective={eff}")
        return 0
    if mode == "wait-scan-score":
        want = sys.argv[2]
        timeout = int(sys.argv[3]) if len(sys.argv) > 3 else 35
        end = time.time() + timeout
        last = (None, "?", "?")
        while time.time() < end:
            st, action, score, _ = scan("gtube.eml")
            last = (st, action, score)
            if st == 200 and str(score) == want:
                print(f"scan_score_reached={want} action={action}")
                return 0
            time.sleep(1)
        print(f"scan_score_not_reached want={want} http={last[0]} action={last[1]} score={last[2]}")
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
