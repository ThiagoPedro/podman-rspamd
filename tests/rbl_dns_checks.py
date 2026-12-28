#!/usr/bin/env python3
"""DNSSEC and antispam DNS list checks through the internal Unbound resolver.

Run from the rootless Podman network namespace so 10.222.0.2:5335 is reachable:
  podman unshare --rootless-netns python3 tests/rbl_dns_checks.py
For isolated storage: podman --root DIR/storage --runroot DIR/run unshare --rootless-netns python3 ...
Env: PODMAN_RSPAMD_DNS_SERVER (default 10.222.0.2),
     PODMAN_RSPAMD_DNS_PORT (default 5335).

Uses only public test points documented by each list (no real messages/URLs):
  - Spamhaus ZEN/DBL test points must not return open-resolver codes
    (127.255.255.254/255);
  - URIBL test point must return 127.0.0.14 (listed test point), not 127.0.0.1
    (query refused);
  - SURBL test point must return 127.0.0.254 (bitmask without blocked bit);
  - DNSWL amiblocked.dnswl.org TXT must be "no" and its documented test entry
    returns 127.0.10.0 (not 127.0.0.255 blocked);
  - other configured lists answer their published test points;
  - DNSSEC: cloudflare.com/example.com NOERROR AD=1, dnssec-failed.org SERVFAIL.
No secrets used. Exit 0 only if all checks pass.
"""
from __future__ import annotations

import os
import random
import socket
import struct
import sys
import time

SERVER = os.environ.get("PODMAN_RSPAMD_DNS_SERVER", "10.222.0.2")
PORT = int(os.environ.get("PODMAN_RSPAMD_DNS_PORT", "5335"))
RCODES = {0: "NOERROR", 1: "FORMERR", 2: "SERVFAIL", 3: "NXDOMAIN", 4: "NOTIMP", 5: "REFUSED"}


def encode_name(name: str) -> bytes:
    out = b""
    for label in name.strip(".").split("."):
        b = label.encode("ascii")
        out += bytes([len(b)]) + b
    return out + b"\x00"


def parse_name(buf: bytes, off: int):
    labels = []
    while True:
        ln = buf[off]
        if ln == 0:
            off += 1
            break
        if ln & 0xC0 == 0xC0:
            ptr = struct.unpack("!H", buf[off:off + 2])[0] & 0x3FFF
            sub, _ = parse_name(buf, ptr)
            labels.append(sub)
            off += 2
            break
        labels.append(buf[off + 1:off + 1 + ln].decode("ascii", "replace"))
        off += 1 + ln
    return ".".join(labels), off


def query(name: str, qtype: int, timeout: float = 6.0):
    tid = random.randrange(0, 65536)
    header = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 1)
    question = encode_name(name) + struct.pack("!HH", qtype, 1)
    opt = b"\x00" + struct.pack("!HHIH", 41, 4096, 0x00008000, 0)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        sock.sendto(header + question + opt, (SERVER, PORT))
        resp, _ = sock.recvfrom(4096)
    finally:
        sock.close()
    rtid, flags, qd, an, ns, ar = struct.unpack("!HHHHHH", resp[:12])
    if rtid != tid:
        raise RuntimeError("transaction id mismatch")
    rcode = flags & 0x0F
    ad = 1 if flags & 0x0020 else 0
    off = 12
    for _ in range(qd):
        _, off = parse_name(resp, off)
        off += 4
    answers = []
    for _ in range(an):
        _, off = parse_name(resp, off)
        rtype, rclass, ttl, rdlen = struct.unpack("!HHIH", resp[off:off + 10])
        off += 10
        rdata = resp[off:off + rdlen]
        off += rdlen
        if rtype == 1 and rdlen == 4:
            answers.append(socket.inet_ntoa(rdata))
        elif rtype == 16:
            i = 0
            while i < len(rdata):
                length = rdata[i]
                answers.append(rdata[i + 1:i + 1 + length].decode("utf-8", "replace"))
                i += 1 + length
    return rcode, ad, answers


def query_retry(name: str, qtype: int = 1, attempts: int = 4):
    last = None
    for attempt in range(1, attempts + 1):
        try:
            rcode, ad, answers = query(name, qtype)
            if rcode == 2 and attempt < attempts:  # transient SERVFAIL (cold cache/upstream timeout)
                time.sleep(1)
                continue
            return rcode, ad, answers
        except (socket.timeout, OSError, RuntimeError) as exc:
            last = exc
            if attempt < attempts:
                time.sleep(1)
    raise RuntimeError(f"query failed after {attempts} attempts: {last}")


def main() -> int:
    failures = 0
    passed = 0

    def check(ok: bool, msg: str):
        nonlocal failures, passed
        if ok:
            passed += 1
            print(f"OK   {msg}")
        else:
            failures += 1
            print(f"FAIL {msg}")

    # 1) DNSSEC validation through recursive Unbound
    for name in ("cloudflare.com", "example.com"):
        rcode, ad, answers = query_retry(name, 1)
        check(rcode == 0 and ad == 1 and bool(answers),
              f"DNSSEC valid {name}: rcode={RCODES.get(rcode, rcode)} ad={ad} answers={','.join(answers) or '-'}")
    rcode, ad, answers = query_retry("dnssec-failed.org", 1)
    check(rcode == 2, f"DNSSEC bogus dnssec-failed.org rejected: rcode={RCODES.get(rcode, rcode)} ad={ad}")

    # 2) Spamhaus test points: no open-resolver/volume blocked codes (127.255.255.x)
    rcode, ad, answers = query_retry("2.0.0.127.zen.spamhaus.org", 1)
    blocked = any(a.startswith("127.255.255.") for a in answers)
    check(rcode == 0 and bool(answers) and not blocked,
          f"Spamhaus ZEN test point 2.0.0.127.zen.spamhaus.org: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'} (no open-resolver block)")
    rcode, ad, answers = query_retry("2.0.0.127.dbl.spamhaus.org", 1)
    blocked = any(a.startswith("127.255.255.") for a in answers)
    check(rcode == 0 and bool(answers) and not blocked,
          f"Spamhaus DBL test point 2.0.0.127.dbl.spamhaus.org: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'} (no open-resolver block)")

    # 3) URIBL test point: 127.0.0.14 (listed test point), never 127.0.0.1 (refused)
    rcode, ad, answers = query_retry("2.0.0.127.multi.uribl.com", 1)
    check(rcode == 0 and "127.0.0.14" in answers and "127.0.0.1" not in answers,
          f"URIBL test point 2.0.0.127.multi.uribl.com: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'} (not refused)")
    rcode, ad, answers = query_retry("2.0.0.127.multi.uribl.com", 16)
    txt = " ".join(answers).lower()
    check(rcode == 0 and "permanent testpoint" in txt,
          f"URIBL test point TXT: rcode={RCODES.get(rcode, rcode)} txt={txt[:80]!r}")

    # 4) SURBL test point: 127.0.0.254 bitmask (blocked bit 1 not set)
    rcode, ad, answers = query_retry("2.0.0.127.multi.surbl.org", 1)
    check(rcode == 0 and "127.0.0.254" in answers and "127.0.0.1" not in answers,
          f"SURBL test point 2.0.0.127.multi.surbl.org: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'} (not blocked)")

    # 5) DNSWL: amiblocked TXT must be "no"; documented test entry returns 127.0.10.0
    rcode, ad, answers = query_retry("amiblocked.dnswl.org", 16)
    txt = " ".join(answers).strip().lower()
    check(rcode == 0 and txt == "no",
          f"DNSWL amiblocked.dnswl.org TXT: rcode={RCODES.get(rcode, rcode)} txt={txt!r} (query source not blocked)")
    rcode, ad, answers = query_retry("2.0.0.127.list.dnswl.org", 1)
    check(rcode == 0 and "127.0.10.0" in answers and "127.0.0.255" not in answers,
          f"DNSWL test entry 2.0.0.127.list.dnswl.org: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'} (not 127.0.0.255 blocked)")

    # 6) Other configured antispam lists answer their published test points
    for zone, expected in (
        ("2.0.0.127.bl.spameatingmonkey.net", "127.0.0.2"),
        ("2.0.0.127.rep.mailspike.net", "127.0.0.2"),
        ("2.0.0.127.bl.blocklist.de", "127.0.0.2"),
        ("2.0.0.127.bip.virusfree.cz", "127.0.0.2"),
    ):
        rcode, ad, answers = query_retry(zone, 1)
        check(rcode == 0 and expected in answers,
              f"RBL test point {zone}: rcode={RCODES.get(rcode, rcode)} answers={','.join(answers) or '-'}")

    print(f"== SUMMARY checks_passed={passed} checks_failed={failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
