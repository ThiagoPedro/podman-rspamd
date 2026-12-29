#!/usr/bin/env python3
"""Print selected effective Rspamd configuration fields without secrets.

Reads `rspamadm configdump -j` from inside the Rspamd container and emits only
explicitly allow-listed fields useful as evidence. Password values are only
reported as [SET, REDACTED] or [NOT SET]; the raw dump is never written or
printed. Env: PODMAN_CMD (default "podman"; may include global Podman options),
PODMAN_RSPAMD_CONTAINER (default podman-rspamd-rspamd).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys


def main() -> int:
    podman = os.environ.get("PODMAN_CMD", "podman").split()
    container = os.environ.get("PODMAN_RSPAMD_CONTAINER", "podman-rspamd-rspamd")
    try:
        raw = subprocess.check_output(
            [*podman, "exec", container, "rspamadm", "configdump", "-j"],
            stderr=subprocess.DEVNULL,
            timeout=60,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: could not obtain configdump: {exc}", file=sys.stderr)
        return 1
    cfg = json.loads(raw)
    print(f"source=rspamadm configdump -j inside {container} (only allow-listed fields; passwords redacted)")
    opts = cfg.get("options") or {}
    dns = opts.get("dns") or {}
    print("options.dns.nameserver =", dns.get("nameserver"))
    print("options.dns.timeout =", dns.get("timeout"))
    print("options.dns.retransmits =", dns.get("retransmits"))
    print("options.dns.sockets =", dns.get("sockets"))
    print("options.task_timeout =", opts.get("task_timeout"))

    redis = cfg.get("redis") or {}
    rpw = redis.get("password")
    print(
        f"redis.servers = {redis.get('servers')}; redis.timeout = {redis.get('timeout')}; "
        f"redis.password = {'[SET, REDACTED]' if rpw else '[NOT SET]'}"
    )

    worker_names = ("normal", "controller", "rspamd_proxy", "fuzzy", "hs_helper")
    seen = set()
    for entry in cfg.get("worker") or []:
        for name, w in entry.items():
            if name not in worker_names or not isinstance(w, dict):
                continue
            seen.add(name)
            if name == "hs_helper":
                fields = [
                    f"cache_backend={w.get('cache_backend')}",
                    f"cache_dir={w.get('cache_dir')}",
                ]
                hsr = w.get("redis")
                if isinstance(hsr, dict):
                    fields.append(f"redis.prefix={hsr.get('prefix')}")
                    fields.append(f"redis.ttl={hsr.get('ttl')}")
                    fields.append(f"redis.compression={hsr.get('compression')}")
                    fields.append(f"redis.password={'[SET, REDACTED]' if hsr.get('password') else '[NOT SET]'}")
                print("worker.hs_helper: " + " ".join(fields))
                continue
            fields = [f"bind_socket={w.get('bind_socket')}"]
            if "milter" in w:
                fields.append(f"milter={w.get('milter')}")
            if "secure_ip" in w:
                fields.append(f"secure_ip={w.get('secure_ip')}")
            if "count" in w:
                fields.append(f"count={w.get('count')}")
            if "allow_file_and_shm_inputs" in w:
                fields.append(f"allow_file_and_shm_inputs={w.get('allow_file_and_shm_inputs')}")
            if "password" in w:
                fields.append(f"password={'[SET, REDACTED]' if w.get('password') else '[NOT SET]'}")
            print(f"worker.{name}: " + " ".join(fields))
    print("worker.sections_seen =", sorted(seen))

    cl = (cfg.get("classifier") or {}).get("bayes") or {}
    print(
        "classifier.bayes: "
        f"backend={cl.get('backend')} min_learns={cl.get('min_learns')} "
        f"min_tokens={cl.get('min_tokens')} new_schema={cl.get('new_schema')}"
    )
    greylist = cfg.get("greylist") or {}
    print(f"greylist.enabled = {greylist.get('enabled')}")

    dynconf = cfg.get("dynconf") or {}
    print(
        "dynconf: "
        f"enabled={dynconf.get('enabled')} backend={dynconf.get('backend')} "
        f"key={dynconf.get('key')} policy={dynconf.get('policy')} "
        f"interval={dynconf.get('interval')} ttl={dynconf.get('ttl')} "
        f"jitter={dynconf.get('jitter')}"
    )
    hist = cfg.get("history_redis") or {}
    print(
        "history_redis: "
        f"key_prefix={hist.get('key_prefix')} expire={hist.get('expire')} "
        f"nrows={hist.get('nrows')} compress={hist.get('compress')} "
        f"subject_privacy={hist.get('subject_privacy')}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
