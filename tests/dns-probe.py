#!/usr/bin/env python3
"""Minimal raw-DNS probe used by the podman-rspamd tests.

Sends an A query (EDNS0 + DNSSEC OK) to a resolver reachable only from the
rootless Podman network namespace, e.g. Unbound at 10.222.0.2:5335.

Run through: podman unshare --rootless-netns python3 tests/dns-probe.py NAME [SERVER] [PORT]
Env: PODMAN_RSPAMD_DNS_SERVER (default 10.222.0.2),
     PODMAN_RSPAMD_DNS_PORT (default 5335).
Prints one line: NAME rcode=<RCODE> ad=<0|1> answers=<comma-separated A records>
"""
import os
import random
import socket
import struct
import sys

RCODES = {0: "NOERROR", 2: "SERVFAIL", 3: "NXDOMAIN", 5: "REFUSED"}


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


def query(name: str, server: str, port: int, timeout: float = 5.0):
    tid = random.randrange(0, 65536)
    header = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 1)  # RD=1, 1 question, 1 OPT
    question = encode_name(name) + struct.pack("!HH", 1, 1)  # A, IN
    opt = b"\x00" + struct.pack("!HHIH", 41, 4096, 0x00008000, 0)  # DO bit
    pkt = header + question + opt
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(pkt, (server, port))
        resp, _ = s.recvfrom(4096)
    finally:
        s.close()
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
    return rcode, ad, answers


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    name = sys.argv[1]
    server = sys.argv[2] if len(sys.argv) > 2 else os.environ.get("PODMAN_RSPAMD_DNS_SERVER", "10.222.0.2")
    port = int(sys.argv[3]) if len(sys.argv) > 3 else int(os.environ.get("PODMAN_RSPAMD_DNS_PORT", "5335"))
    try:
        rcode, ad, answers = query(name, server, port)
        print(f"{name} rcode={RCODES.get(rcode, rcode)} ad={ad} answers={','.join(answers) or '-'}")
        return 0
    except Exception as exc:  # noqa: BLE001 - test helper
        print(f"{name} error={exc}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
