# Quadlet units

Versionable Podman Quadlet definitions for rootless Podman 5.4.2+ with
`systemd --user`. `scripts/install.sh` copies only these `podman-rspamd-*` files
to `~/.config/containers/systemd/` and runs `systemctl --user daemon-reload`;
the generated units are validated and are not enabled with `systemctl enable`
(the `[Install] WantedBy=default.target` section is applied by the Quadlet
generator).

| File | Resource / generated unit | Key points |
| --- | --- | --- |
| `podman-rspamd-net.network` | network `podman-rspamd-net` / `podman-rspamd-net-network.service` | private bridge `10.222.0.0/24`, gateway `10.222.0.1`, project/revision labels, internal DNS |
| `podman-rspamd-redis-net.network` | network `podman-rspamd-redis-net` / `podman-rspamd-redis-net-network.service` | **R06:** internal bridge (`Internal=true`) `10.222.1.0/24`, gateway `10.222.1.1`, project/revision labels, internal DNS; only Rspamd + Redis attach; no external default route |
| `podman-rspamd-rspamd-data.volume` | volume `podman-rspamd-rspamd-data` / `podman-rspamd-rspamd-data-volume.service` | `deployment`/`lab` only: mounted at `/var/lib/rspamd`; not installed by `stateless` |
| `podman-rspamd-redis-data.volume` | volume `podman-rspamd-redis-data` / `podman-rspamd-redis-data-volume.service` | mounted at `/data` (AOF + RDB) |
| `podman-rspamd-unbound.container` | container `podman-rspamd-unbound` / `podman-rspamd-unbound.service` | locked Unbound digest `sha256:62125614…`, `IP=10.222.0.2`, `ReadOnly=true`, `DropCapability=ALL`, `NoNewPrivileges=true`, only `podman-rspamd-net` (`Network=podman-rspamd-net.network`, `IP=10.222.0.2`), no published ports, recursive resolver |
| `podman-rspamd-redis.container` | container `podman-rspamd-redis` / `podman-rspamd-redis.service` | official Redis digest `sha256:2b35f3c1...`, **R06:** `Network=podman-rspamd-redis-net.network:ip=10.222.1.2`, alias `podman-rspamd-redis`, only internal network, `NoNewPrivileges=true`, secret `requirepass` config file, `/data` volume, authenticated PING healthcheck, no published ports |
| `podman-rspamd-rspamd.container` | container `podman-rspamd-rspamd` / `podman-rspamd-rspamd.service` | `deployment`/`lab`: derived `localhost/podman-rspamd@sha256:7699a5bb...`, **R06 dual-homed:** `Network=podman-rspamd-net.network:ip=10.222.0.4` then `Network=podman-rspamd-redis-net.network:ip=10.222.1.3` (no global `IP=`), `127.0.0.1:11332-11334`, `NoNewPrivileges=true`, `DropCapability=ALL`, read-only `local.d`, two secrets, liveness `/ping` healthcheck, `Wants=` Redis/Unbound, named `rspamd-data` volume |
| `podman-rspamd-rspamd-stateless.container` | installed by `scripts/install.sh` as `podman-rspamd-rspamd.container` when `PODMAN_RSPAMD_PROFILE=stateless` (same service/container name) | same image/ports/secrets/hardening/networks as deployment (dual-homed per-network IPs `10.222.0.4` + `10.222.1.3`) without named volume: `PodmanArgs=--mount type=tmpfs,destination=/var/lib/rspamd,tmpfs-size=67108864,tmpfs-mode=0750,chown=true` (native Podman tmpfs owned by `11333:11333`) |

## Design decisions

- **`[Quadlet] DefaultDependencies=false` on every unit:** images are
  pre-pulled/verified (`Pull=never`), so units do not wait for
  `podman-user-wait-network-online.service`, which is not active on every
  minimal/user systemd environment.
- **Digest pins only:** `Pull=never` and `@sha256:` references everywhere; no
  `AutoUpdate`. `scripts/install.sh` ensures and verifies the images against
  `images/rspamd/image.lock` and `images/unbound/image.lock` before installing
  the units.
- **`Secret=`:** Podman mounts secrets at `/run/secrets/<name>` (0444). The
  controller and Redis client includes use `try=false` so a missing secret
  fails closed; Redis receives the server secret as its first config file
  (`requirepass`).
- **Liveness × readiness:** Rspamd `HealthCmd` covers only liveness (`/ping`,
  no auth). Readiness (`/ready`, authenticated) is checked on the host by
  `config/healthchecks/rspamd-readiness.py` (used by `scripts/start.sh`).
- **Named volumes survive `systemctl --user stop`:** the generated
  `ExecStop` removes the container (`podman rm -v -f -i`) but named volumes are
  not removed. In `stateless`, `/var/lib/rspamd` is an explicit tmpfs via
  `--mount type=tmpfs,...,chown=true` (Podman 5.4.2 `--tmpfs` lacks uid/gid and
  would leave `/var/lib/rspamd` root-owned); the Redis volume remains named and
  persistent.
- **Loopback only:** only Rspamd worker ports are published, on `127.0.0.1`;
- **Two networks (R06):** `podman-rspamd-net` (`10.222.0.0/24`, egress/DNS) carries Unbound and Rspamd; `podman-rspamd-redis-net` (`Internal=true`, `10.222.1.0/24`) carries only Rspamd (`10.222.1.3`) and Redis (`10.222.1.2`). Redis and Unbound publish no host port; Rspamd publishes only `127.0.0.1:11332-11334`.
- **No unsafe options:** no `--privileged`, no host networking, no wildcard
  publish, no `chmod 777`, no recursive ownership changes.

Validate the units without installing them:

```bash
bash tests/check_quadlets.sh
```

That test runs the real Podman Quadlet generator against a temporary copy of
these files, inspects the generated `ExecStart` commands and runs
`systemd-analyze verify`.
