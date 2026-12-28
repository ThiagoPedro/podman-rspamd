#!/usr/bin/env python3
"""Functional Milter protocol test for the Rspamd proxy worker.

Speaks the Sendmail Milter wire protocol directly over TCP to the published
loopback proxy port (default 127.0.0.1:11332; override with
PODMAN_RSPAMD_MILTER_HOST / PODMAN_RSPAMD_MILTER_PORT):
  OPTNEG -> CONNECT -> HELO -> MAIL -> RCPT -> DATA -> headers -> EOH ->
  BODY -> BODYEOB -> final verdict.
The Rspamd proxy worker negotiates the "no reply" flags (NR_*) for all stages
except BODYEOB, so this client honours the flags returned in OPTNEG.

Checks (all synthetic fixtures from tests/fixtures, no real messages):
  - benign.eml -> accepted (or continue), never 4xx/5xx;
  - gtube.eml  -> rejected with a 5xx SMTP reply code (or SMFIR_REJECT);
  - plain HTTP on the Milter port is not answered as HTTP.

No secret is used or printed. Usage: python3 tests/milter_probe.py
Exit code 0 only if every check passes.
"""
from __future__ import annotations

import os
import socket
import struct
import sys
from pathlib import Path

HOST = os.environ.get("PODMAN_RSPAMD_MILTER_HOST", "127.0.0.1")
PORT = int(os.environ.get("PODMAN_RSPAMD_MILTER_PORT", "11332"))
TARGET = f"{HOST}:{PORT}"
FIXTURES = Path(__file__).resolve().parent / "fixtures"

VERSION = 6
ACTIONS = 0x1FF  # all actions offered by the MTA
PROTOCOL = 0  # MTA supports all stages (no optional features needed)

# Server (milter) protocol flags returned in OPTNEG: bit set = no reply sent
# for that callback (Rspamd 4.3.5 returns 0x000ff080).
SMFIP_NR_HDR = 0x00000080
SMFIP_NR_CONN = 0x00001000
SMFIP_NR_HELO = 0x00002000
SMFIP_NR_MAIL = 0x00004000
SMFIP_NR_RCPT = 0x00008000
SMFIP_NR_DATA = 0x00010000
SMFIP_NR_EOH = 0x00040000
SMFIP_NR_BODY = 0x00080000
SMFIP_HDR_LEADSPC = 0x00100000
SMFIF_ADDHDRS = 0x01

CMD_NAMES = {"a": "accept", "c": "continue", "d": "discard", "r": "reject", "t": "tempfail"}


class MilterError(RuntimeError):
    pass


def pack_packet(cmd: bytes, data: bytes = b"") -> bytes:
    payload = cmd + data
    return struct.pack(">I", len(payload)) + payload


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise MilterError("connection closed by milter")
        buf += chunk
    return buf


def read_packet(sock: socket.socket) -> tuple[str, bytes]:
    (length,) = struct.unpack(">I", recv_exact(sock, 4))
    if length < 1 or length > 1_000_000:
        raise MilterError(f"invalid milter packet length {length}")
    body = recv_exact(sock, length)
    return body[:1].decode("latin1"), body[1:]


def read_response(sock: socket.socket) -> dict:
    """Read modifications/progress until a final verdict or reply code."""
    result = {"verdict": None, "code": None, "text": "", "headers": []}
    while True:
        cmd, data = read_packet(sock)
        if cmd == "p":
            continue
        if cmd in CMD_NAMES:
            result["verdict"] = CMD_NAMES[cmd]
            return result
        if cmd == "y":
            code = data[:3].decode("latin1", "replace")
            text = data[3:].decode("latin1", "replace").strip("\x00 ")
            result["verdict"] = "replycode"
            result["code"] = code
            result["text"] = text
            return result
        if cmd in ("h", "i"):
            name, _, rest = data.partition(b"\x00")
            value, _, _ = rest.partition(b"\x00")
            result["headers"].append((cmd, name.decode("latin1", "replace"), value.decode("latin1", "replace")))
            continue
        if cmd == "m":
            result["headers"].append(("m", data[:32].decode("latin1", "replace"), ""))
            continue
        raise MilterError(f"unexpected milter response code {cmd!r}")


def parse_eml(path: Path) -> tuple[list[tuple[str, str]], str]:
    raw = path.read_bytes().decode("utf-8", "replace").replace("\r\n", "\n")
    head, _, body = raw.partition("\n\n")
    headers: list[tuple[str, str]] = []
    cur_name: str | None = None
    cur_val = ""
    for line in head.split("\n"):
        if line[:1] in (" ", "\t") and cur_name is not None:
            cur_val += "\n" + line
            continue
        if cur_name is not None:
            headers.append((cur_name, cur_val))
        name, sep, value = line.partition(":")
        cur_name = name.strip() if sep else None
        cur_val = value.strip() if sep else ""
    if cur_name is not None:
        headers.append((cur_name, cur_val))
    return headers, body.replace("\n", "\r\n")


def send_stage(sock: socket.socket, cmd: bytes, data: bytes, nr_bit: int, server_protocol: int):
    """Send a callback and only read a reply when the milter did not opt out."""
    sock.sendall(pack_packet(cmd, data))
    if server_protocol & nr_bit:
        return None
    return read_response(sock)


def milter_session(fixture: Path) -> dict:
    headers, body = parse_eml(fixture)
    result = {"fixture": fixture.name, "opt_version": None, "opt_actions": None, "opt_protocol": None,
              "verdict": None, "code": None, "text": "", "headers": [], "stage": None}
    with socket.create_connection((HOST, PORT), timeout=10) as sock:
        sock.settimeout(45)
        # 1) Option negotiation
        sock.sendall(pack_packet(b"O", struct.pack(">III", VERSION, ACTIONS, PROTOCOL)))
        cmd, data = read_packet(sock)
        if cmd != "O" or len(data) < 12:
            raise MilterError(f"unexpected OPTNEG reply cmd={cmd!r} len={len(data)}")
        ver, actions, protocol = struct.unpack(">III", data[:12])
        result.update(opt_version=ver, opt_actions=actions, opt_protocol=protocol)
        if ver != 6 or not (actions & SMFIF_ADDHDRS):
            raise MilterError(f"unsupported negotiation version={ver} actions={actions:#x}")

        def handle(stage: str, resp):
            if resp is not None and resp["verdict"] not in ("continue",):
                result.update(resp)
                result["stage"] = stage
                raise _EarlyVerdict()

        try:
            # 2) MTA callbacks; Rspamd returns NR_* flags so no reply is sent until BODYEOB
            connect = b"client.podman-rspamd.invalid\x00" + b"4" + struct.pack(">H", 2525) + b"192.0.2.10\x00"
            handle("CONNECT", send_stage(sock, b"C", connect, SMFIP_NR_CONN, protocol))
            handle("HELO", send_stage(sock, b"H", b"mx.podman-rspamd.invalid\x00", SMFIP_NR_HELO, protocol))
            handle("MAIL", send_stage(sock, b"M", b"<sender@podman-rspamd.invalid>\x00", SMFIP_NR_MAIL, protocol))
            handle("RCPT", send_stage(sock, b"R", b"<recipient@podman-rspamd.invalid>\x00", SMFIP_NR_RCPT, protocol))
            handle("DATA", send_stage(sock, b"T", b"", SMFIP_NR_DATA, protocol))
            for name, value in headers:
                if protocol & SMFIP_HDR_LEADSPC:
                    value = " " + value.lstrip()
                else:
                    value = value.lstrip()
                handle(f"HEADER {name}", send_stage(sock, b"L", name.encode("latin1") + b"\x00" + value.encode("utf-8") + b"\x00", SMFIP_NR_HDR, protocol))
            handle("EOH", send_stage(sock, b"N", b"", SMFIP_NR_EOH, protocol))
            raw_body = body.encode("utf-8")
            for off in range(0, max(len(raw_body), 1), 4096):
                handle("BODY", send_stage(sock, b"B", raw_body[off:off + 4096], SMFIP_NR_BODY, protocol))
            # 3) End of body: mandatory response (zero or more modifications, then final)
            sock.sendall(pack_packet(b"E"))
            resp = read_response(sock)
            result.update(resp)
            result["stage"] = "BODYEOB"
        except _EarlyVerdict:
            pass
        try:
            sock.sendall(pack_packet(b"Q"))
        except OSError:
            pass
    return result


class _EarlyVerdict(Exception):
    pass


def verdict_summary(r: dict) -> str:
    if r["verdict"] == "replycode":
        return f"verdict=replycode code={r['code']} text={r['text'][:60]!r} stage={r['stage']}"
    extra = f" headers={len(r['headers'])}" if r["headers"] else ""
    return f"verdict={r['verdict']} stage={r['stage']}{extra}"


def run_checks() -> list[tuple[bool, str]]:
    checks: list[tuple[bool, str]] = []
    # 1) benign synthetic message must be accepted/continued, never rejected/tempfailed
    try:
        r = milter_session(FIXTURES / "benign.eml")
        accepted = r["verdict"] in ("accept", "continue") and not (r["code"] or "").startswith(("4", "5"))
        msg = (f"milter functional benign.eml: OPTNEG version={r['opt_version']} actions={r['opt_actions']:#x} "
               f"protocol={r['opt_protocol']:#x}; {verdict_summary(r)}")
        checks.append((accepted, msg))
    except Exception as exc:  # noqa: BLE001
        checks.append((False, f"milter functional benign.eml failed: {exc}"))

    # 2) GTUBE synthetic message must be rejected with 5xx (replycode or SMFIR_REJECT)
    try:
        r = milter_session(FIXTURES / "gtube.eml")
        rejected = (r["verdict"] == "reject") or (r["verdict"] == "replycode" and (r["code"] or "").startswith("5"))
        msg = f"milter functional gtube.eml: {verdict_summary(r)}"
        checks.append((rejected, msg))
    except Exception as exc:  # noqa: BLE001
        checks.append((False, f"milter functional gtube.eml failed: {exc}"))

    # 3) plain HTTP on the Milter port must not be answered as HTTP
    try:
        with socket.create_connection((HOST, PORT), timeout=5) as sock:
            sock.settimeout(5)
            sock.sendall(b"POST /checkv2 HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
            try:
                reply = sock.recv(128)
            except (ConnectionResetError, socket.timeout):
                reply = b""
        if reply == b"":
            checks.append((True, f"proxy/milter port {TARGET} accepts TCP and rejects plain HTTP (milter-only worker)"))
        else:
            checks.append((False, f"proxy/milter port {TARGET} unexpectedly answered HTTP: {reply[:80]!r}"))
    except OSError as exc:
        checks.append((False, f"proxy/milter port {TARGET} not reachable: {exc}"))
    return checks


def main() -> int:
    failures = 0
    for ok, msg in run_checks():
        print(("OK   " if ok else "FAIL ") + msg)
        failures += 0 if ok else 1
    print(f"SUMMARY failures={failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
