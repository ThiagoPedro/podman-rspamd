# Architecture

## 1. Purpose and scope

`podman-rspamd` builds, installs and documents a rootless **Podman + Quadlet**
deployment of the Rspamd 4.3.5 anti-spam engine with two independent support
containers: Redis 8.12.2 (Bayes/state backend) and Unbound 1.26.3 (recursive,
DNSSEC-validating DNS resolver). Every component runs under the operator's
`systemd --user` session; no rootful service, Docker Engine, Docker Compose,
Podman Compose or compatibility socket is used.

The repository is self-contained: it does not depend on any external build
directory, host-specific path or pre-existing lab. The only external inputs are
the pinned official images (Rspamd base, Redis, Debian build base) and the
separately distributed Unbound OCI archive for offline imports.

Out of scope: production migration, MTA configuration changes, firewall/VPN/DNS
changes, DKIM/ARC signing infrastructure and real mail data.

## 2. Logical architecture

![podman-rspamd architecture overview](assets/architecture-overview.svg)

*Figure 1 — Global view: host boundary, Quadlet units, private network,
published loopback ports, named volumes and external DNS egress. Editable source:
`docs/assets/architecture-overview.svg` (SVG).*

```
                 Linux host - rootless user, systemd --user

  MTA (Milter client) -> 127.0.0.1:11332
  HTTP client / admin -> 127.0.0.1:11333/11334
                                |
                                v
                    podman-rspamd-rspamd (dual-homed, uid 11333, cap-drop ALL)
                      |                                  |
                      | original network                 | internal network
                      v                                  v
  podman-rspamd-net (10.222.0.0/24, gw 10.222.0.1)   podman-rspamd-redis-net
    Unbound 10.222.0.2:5335 (tcp/udp)                  (Internal=true, 10.222.1.0/24, gw 10.222.1.1)
    Rspamd  10.222.0.4                                   Rspamd 10.222.1.3
    default route/NAT + internal DNS                     Redis  10.222.1.2:6379 (no external default route)
                      |
                      v
        Internet DNS root/TLD/authoritative servers and RBL/URIBL/SURBL/DNSWL lookups
```

*Detailed data flows are shown in [assets/architecture-dataflows.svg](assets/architecture-dataflows.svg)
and described in section 5.*

## 3. Runtime environment

| Item | Tested / supported |
| --- | --- |
| OS | Debian 13 (trixie), systemd, cgroup v2; tested on WSL2 Debian 13 and expected on a Debian VM |
| Podman | 5.4.2 rootless, `cgroupManager=systemd`, `netavark`/`aardvark-dns` |
| Buildah | 1.39.3 |
| systemd | 257 (Quadlet generator) |
| Storage | overlay on a native Linux filesystem (ext4); runtime data never on `/mnt/*` Windows mounts |
| Python / shell | Python 3, Bash 5, coreutils, `tar`, `ss` |
| Architecture | `linux/amd64` (images pinned for amd64) |

Quadlet requires Podman 4.4+ (tested with 5.4.2) and cgroup v2. The lock files
and validation scripts are strict about version identity (Buildah version is
part of the recipe hash); other tool versions are not validated in this
revision.

## 4. Components, resources and units

| Quadlet source | Resource | Effective unit | Image | Network / ports | Volumes / secrets |
| --- | --- | --- | --- | --- | --- |
| `podman-rspamd-net.network` | bridge network `podman-rspamd-net` | `podman-rspamd-net-network.service` | - | `10.222.0.0/24`, gw `10.222.0.1`, internal DNS; Unbound + Rspamd only (Rspamd keeps egress default route here) | - |
| `podman-rspamd-redis-net.network` | internal bridge network `podman-rspamd-redis-net` | `podman-rspamd-redis-net-network.service` | - | `Internal=true`, `10.222.1.0/24`, gw `10.222.1.1`, project/revision labels, internal DNS; Rspamd + Redis only (no external default route/NAT) | - |
| `podman-rspamd-rspamd-data.volume` | named volume `podman-rspamd-rspamd-data` | `podman-rspamd-rspamd-data-volume.service` | - | - | only `deployment`/`lab`; mounted at `/var/lib/rspamd` |
| `podman-rspamd-rspamd-stateless.container` (installed as `podman-rspamd-rspamd.container` for `stateless`) | container `podman-rspamd-rspamd` | `podman-rspamd-rspamd.service` | `localhost/podman-rspamd@sha256:7699a5bb.` | dual-homed: `podman-rspamd-net` `10.222.0.4` then internal `podman-rspamd-redis-net` `10.222.1.3`; `127.0.0.1:11332-11334` -> 11332-11334 | ephemeral tmpfs `/var/lib/rspamd` (`tmpfs-size=67108864`, `tmpfs-mode=0750`, `chown=true`); `local.d` ro; same secrets/healthcheck |
| `podman-rspamd-redis-data.volume` | named volume `podman-rspamd-redis-data` | `podman-rspamd-redis-data-volume.service` | - | - | mounted at `/data` (all profiles) |
| `podman-rspamd-unbound.container` | container `podman-rspamd-unbound` | `podman-rspamd-unbound.service` | `localhost/rspamd-lab-unbound@sha256:62125614…` | `10.222.0.2`, 5335 tcp/udp internal only | read-only rootfs; healthcheck script ro |
| `podman-rspamd-redis.container` | container `podman-rspamd-redis` | `podman-rspamd-redis.service` | `docker.io/library/redis@sha256:2b35f3c1…` | ONLY `podman-rspamd-redis-net` (`Internal=true`), `10.222.1.2`, 6379 internal only | `/data`; secret `podman-rspamd-redis-server-auth`; healthcheck script ro |
| `podman-rspamd-rspamd.container` | container `podman-rspamd-rspamd` | `podman-rspamd-rspamd.service` | `localhost/podman-rspamd@sha256:7699a5bb…` | dual-homed: `podman-rspamd-net` `10.222.0.4` then internal `podman-rspamd-redis-net` `10.222.1.3`; `127.0.0.1:11332-11334` → 11332-11334 | `/var/lib/rspamd`; `local.d` ro; liveness script ro; secrets `podman-rspamd-controller-auth`, `podman-rspamd-redis-client-auth` |

Runtime state outside the repository:

- `~/podman-rspamd/config/rspamd/local.d/` - copied from `config/rspamd/base/`
  plus the selected profile (`deployment` by default, `lab` for tests,
  `stateless` opt-in); `INSTALL_PROFILE` records the selected profile and is
  reused by `install.sh` on updates/restores unless `PODMAN_RSPAMD_PROFILE` is
  set explicitly;
- `~/podman-rspamd/config/healthchecks/` — host-side healthcheck scripts;
- `~/podman-rspamd/secrets/` — `0700` directory with `0600` generated
  `redis-password` and `controller-password`;
- `~/.config/containers/systemd/podman-rspamd-*` — installed Quadlet files;
- Podman named volumes, Podman secrets and the two networks (`podman-rspamd-net`
  and `podman-rspamd-redis-net`) in the rootless user storage; network
  parameters are versioned in Quadlets and validated by fail-closed preflight
  (existing network identity/config and subnet/host-route collisions).

### 4.1 Dependencies and startup

- Rspamd declares `Wants=podman-rspamd-redis.service
  podman-rspamd-unbound.service` and `After=` both (weak dependency): a
  dependency outage does not tear down Rspamd; reconnection is an operator
  concern and is tested in the isolated battery by recreation.
- Quadlet automatically adds `Requires=`/`After=` for the network(s) and the
  referenced named volumes: Rspamd requires both network services, Redis
  requires only `podman-rspamd-redis-net-network.service`, and Unbound requires
  only `podman-rspamd-net-network.service`. R06 uses per-network
  `Network=...network:ip=...` because Podman 5.4.2 rejects global `IP=` with
  more than one network; listing the original network first preserves Rspamd's
  default route via `10.222.0.1`.
- All units use `[Quadlet] DefaultDependencies=false`, so they do not depend on
  the user `podman-user-wait-network-online.service`; images are already
  present (`Pull=never`). This keeps startup independent of WSL-specific
  network-online behaviour and works in minimal user sessions.
- `scripts/start.sh` starts Unbound and Redis first, waits for Podman health
  (`healthy`), starts Rspamd, waits for health and finally checks authenticated
  readiness (`/ready`).
- `scripts/stop.sh` stops Rspamd, Redis and Unbound in order; named volumes,
  secrets and state remain.

### 4.2 Liveness and readiness

| Component | Liveness (Podman `HealthCmd`) | Readiness (host/probe) |
| --- | --- | --- |
| Unbound | `config/healthchecks/unbound.sh`: TCP connect to `127.0.0.1:5335` | Query check via DNSSEC probes in tests |
| Redis | `config/healthchecks/redis.sh`: reads `requirepass` from `/run/secrets/podman-rspamd-redis-server-auth`, exports `REDISCLI_AUTH`, requires `PONG` | `tests/redis_probe.sh` authenticated PING and Bayes keys |
| Rspamd | `config/healthchecks/rspamd-liveness.sh`: `GET /ping` on `127.0.0.1:11334`, requires `200 OK` and `pong` | `config/healthchecks/rspamd-readiness.py`: `/ping` plus authenticated `GET /ready` using the controller password file (HTTP 200 `{"success":true}`) |

`HealthOnFailure=kill` and `Restart=on-failure` make liveness failures
self-healing. Readiness does not kill the container; it is used by `start.sh`.
Rspamd `/ready` indicates controller readiness only: it does **not** verify
Redis availability (or Unbound/DNS and end-to-end processing). During a Redis
outage `/ready` can remain HTTP 200 while dynconf/history/learning/Hyperscan
cache writes fail; monitor Redis health, memory and Rspamd Redis error logs
separately.

### 4.3 Stateless profile (R05.1, opt-in)

`stateless` is an explicit variant of `deployment`; it does not replace the
default profile and never migrates or removes legacy volumes automatically.
It keeps the same pinned images, digests, secrets (`M0` precomputed controller
hash) and hardening. `/var/lib/rspamd` is an ephemeral tmpfs mounted with
native `PodmanArgs=--mount type=tmpfs,destination=/var/lib/rspamd,tmpfs-size=67108864,tmpfs-mode=0750,chown=true`
(owner `11333:11333`); no `podman-rspamd-rspamd-data` volume unit is installed.

| State | `deployment`/`lab` backend | `stateless` backend | Evidence / limitation |
| --- | --- | --- | --- |
| Bayes tokens/learned IDs (`BAYES_*_keys`, `RS*`, `learned_ids`) | Redis (`podman-rspamd-redis-data`) | Redis | survives Rspamd/Redis recreation with volume and backup/restore |
| Dynamic scores/actions/symbols | local JSON `rspamd_dynconf.json` (file backend, `/var/lib/rspamd`) | Redis hash `rspamd_dynconf` (`backend="redis"`, field `m:<module>`) | survives recreation; `override.d` > dynamic > `local.d` upstream precedence unchanged |
| Scan history | local/in-memory roll history (`rspamd.history` when flushed) | `history_redis` list `podman_rspamd_history_zst` (zstd, TTL 432000 s, 200 rows) | populated by proxy/Milter scans; survives recreation |
| Hyperscan compiled cache | files `/var/lib/rspamd/*.hs.zst` | Redis `podman_rspamd_zhs:<platform_id>:<hash>` (`cache_backend="redis"`, TTL 30 days, GETEX refresh) | loaded warm from Redis (`GETEX` observed, no `SETEX` on recreate); rebuilt on cold/miss |
| Maps cache (`.map`) and RRD/statistics (`rspamd.rrd`) | `/var/lib/rspamd` volume | ephemeral tmpfs (rebuilt/recreated at start) | lost on container recreation; not migrated to Redis; graphs reset |
| `symbols.cache`, `stats.ucl`, control socket, scope lock | `/var/lib/rspamd` volume | ephemeral tmpfs / recreated | non-critical runtime (stats/controller cache); not persistent |
| DKIM keys | not configured in this project | not configured | if added later, must be placed on persistent storage/secret, not tmpfs |
| Config, secrets, healthchecks | host `~/podman-rspamd` read-only/secret mounts | same | persistent host state, backed up with secrets |

Redis remains a single persistent `podman-rspamd-redis-data` volume with
AOF/RDB (no automatic `maxmemory`/eviction policy override; keep Bayes/dynconf
from eviction if tuning; a single Redis is a SPOF and memory/capacity must be
sized/monitored, ideally dedicated). During a Redis outage `/ready` stays HTTP
200 because it only probes the controller; Rspamd stays healthy with its last
dynamic state, scans continue with cached values, and Redis writes/cache
refresh (dynconf, history, Hyperscan, learning/Bayes) fail until Redis
reconnects (documented limitation, not masked). The 64 MiB tmpfs can be
exhausted by large maps/local state; RRD/maps are not migrated to Redis. DKIM
is not configured (if added, use persistent storage, never tmpfs).
`history_redis` defaults to `subject_privacy=false` with 5-day TTL/200 rows,
so subjects can be stored in Redis; review privacy/TTL before production.
Rollback to `deployment` keeps Redis keys physically but the deployment local
file backend does not apply Redis dynconf overrides/history/Hyperscan cache:
this is not functional restoration or automatic migration. No high-availability
or production certification is claimed.
The same internal DNS, read-only config, `secure_ip=192.0.2.1`,
`allow_file_and_shm_inputs=false`, drop-all capabilities and loopback-only
ports apply.

## 5. Data flows and interactions

![podman-rspamd data flows](assets/architecture-dataflows.svg)

*Figure 2 — Detailed view of request, DNS, Redis, persistence, secret, health and
distribution flows. Editable source: `docs/assets/architecture-dataflows.svg`
(SVG).*

1. **Mail/HTTP ingestion.** An MTA connects to `127.0.0.1:11332` (Milter
   protocol handled by the Rspamd proxy worker) or a client calls
   `127.0.0.1:11333/checkv2` (normal worker). The rootless `rootlessport`
   forwarder maps the loopback port into the container. The controller on
   `127.0.0.1:11334` serves the web UI/API; `/ping` is unauthenticated,
   `/ready` and `/stat` require the controller password header.
2. **Scoring and DNS.** Rspamd sends every DNS query used for scoring (RBL,
   SPF, DKIM, DMARC, URL, ASN, maps) to `10.222.0.2:5335` over the original
   network `podman-rspamd-net` (`10.222.0.0/24`). Unbound resolves recursively
   from the root servers using Debian root hints and validates DNSSEC locally;
   it refuses queries outside `10.222.0.0/24`. Outbound DNS (UDP/TCP 53) uses
   the host's normal Podman NAT via Rspamd's default route on the original
   network.
3. **Redis state.** Rspamd uses `podman-rspamd-redis:6379` with the password
   from the `podman-rspamd-redis-client-auth` secret. R06 resolves this alias
   over the internal network `podman-rspamd-redis-net` (`Internal=true`,
   `10.222.1.0/24`) to Redis `10.222.1.2`. Redis requires `requirepass` from
   `podman-rspamd-redis-server-auth`, runs with `protected-mode yes`, is bound
   only to that internal network, and has no external default route/NAT. Bayes
   tokens, learned IDs, history and greylist state live in Redis. `Internal=true`
   blocks direct external routing from Redis but is not absolute isolation
   (privileged host, Podman socket/user, authorized internal workloads or
   Rspamd as a proxy remain outside that guarantee).
4. **Persistence.** In `deployment`/`lab`, Rspamd writes `/var/lib/rspamd` to
   the named volume `podman-rspamd-rspamd-data` (`11333:11333 0750`). In
   `stateless`, `/var/lib/rspamd` is an explicit tmpfs and Bayes, dynconf,
   history and Hyperscan caches live in Redis. Redis writes AOF/RDB to
   `podman-rspamd-redis-data` (`999:999 0755`) in every profile.
5. **Secrets.** `scripts/install.sh` generates random credentials locally and
   creates Podman secrets (`0444` mount at `/run/secrets/<name>`). Configuration
   includes use `try=false`, so missing secrets fail closed.
6. **Health.** Podman runs the container-local liveness checks; the host
   readiness probe reads `~/podman-rspamd/secrets/controller-password` and
   queries the controller over loopback.
7. **Distribution.** `scripts/export-image.sh` verifies an image against its
   lock and writes an uncompressed OCI archive outside the repository tree;
   `scripts/import-image.sh` statically validates the archive and imports it
   into the default or an isolated storage, then verifies identity.

### 5.1 Trust boundaries and diagram notes

- **R05.1 stateless additions verified (real systemd/user Quadlet flow in a
  disposable user):** stateless tmpfs ownership/mode, no `rspamd-data` volume,
  Redis dynconf/history/Hyperscan keys, warm `GETEX` cache load, Rspamd/Redis
  recreation persistence, Redis outage/recovery, backup/restore in separate
  storage and real restore, rollback to `deployment` preserving Redis data,
  controller secret rotation (`M0`), and M0/M1/M2 controller-auth comparison.
- **R05.1 security/metadata corrections:** C1 preflight fail-closed before
  image import/install/destructive cleanup plus ownership-ID/marker/lock
  cleanup (negative stub suite); C2 strict profile marker validation,
  legacy-R04.1 differentiation, consistency checks before stop/remove/change,
  stopped/removed-stack profile switch, atomic marker commit and install
  rollback; C3 backup metadata/marker covered by manifest, strict restore
  validation before state/volume creation, explicit R04.1 legacy compatibility
  and refusal of incomplete R05 backups; C4 documentation of controller-only
  `/ready`, Redis outage impact, rollback non-migration, tmpfs/DKIM/privacy/TTL/
  Redis capacity limits and no HA claim.
- **Verified elements (R04/R04.1 isolated batteries and real Quadlet flow):**
  Quadlet generator output and real systemd user startup, container
  network/IP/ports, non-root UIDs, dropped capabilities, read-only Unbound
  rootfs, secrets mounts, Redis authentication, Unbound DNSSEC/RBL resolution,
  Milter/HTTP/GTUBE behaviour, deployment-profile Bayes thresholds, standalone
  smoke command, persistence and backup/restore, OCI archive roundtrip.
- **R06 network isolation:** Redis is reachable only on the internal
  network `podman-rspamd-redis-net` (`Internal=true`, `10.222.1.0/24`, Redis
  `10.222.1.2`); Rspamd is dual-homed (`10.222.0.4` original + `10.222.1.3`
  internal); Unbound stays only on the original `podman-rspamd-net`
  (`10.222.0.2`). No images/locks/auth/backup format changed. The lab preflight
  checks both project subnets against existing Podman networks and host IPv4
  routes; production must verify VPN/routes independently. Details:
  [NETWORK_ISOLATION.md](NETWORK_ISOLATION.md).
- **Boundary definitions:** host kernel/rootless user namespace; Podman
  bridge networks `10.222.0.0/24` (external/NAT/DNS) and internal
  `10.222.1.0/24` (Rspamd-Redis only); loopback published ports; external DNS
  and RBL services reachable only through NAT egress from the original network.
- **Diagram category coverage:** Flows (request/DNS/Redis/persistence/
  distribution), Entities (images, volumes, secrets, config), Organization
  (host → systemd user → Quadlet units → containers), Services (Milter, HTTP
  scan, controller, Redis, DNS), Agents (MTA/client, administrator, Podman,
  systemd), Interactants (MTA↔Rspamd, Rspamd↔Redis/Unbound, host↔container
  mounts, internet DNS), Processes (start/health/readiness, export/import),
  Resources (CPU/capabilities, volumes, secrets, network, images).
- **Colour/line legend used in the SVGs:** solid blue outlines = runtime
  containers/network; solid orange outlines = persistent volumes; purple =
  secrets; grey = host/config scripts; dashed grey = external systems; solid
  arrows = data traffic; dashed arrows = control/health/configuration
  relationship. Arrow direction indicates the request/data direction.

## 6. Configuration model

- `config/rspamd/base/` is always installed: internal DNS, `task_timeout=15s`,
  worker security flags, Redis client include.
- `config/rspamd/deployment/` is the default install profile: upstream Bayes
  defaults (`min_learns=200`, `min_tokens=11`, `new_schema=true`) and greylist
  disabled pending MTA policy.
- `config/rspamd/lab/` is used only by `PODMAN_RSPAMD_PROFILE=lab` and the
  isolated test: Bayes `min_learns=1` and greylist disabled for deterministic
  synthetic checks.
- `config/unbound/unbound.conf` is locked into the Unbound image; changing it
  requires a reviewed new image revision and lock update.
- `scripts/install.sh` replaces the contents of `~/podman-rspamd/config/rspamd/local.d`
  and `~/podman-rspamd/config/healthchecks` with the project templates on each
  run. Persist custom changes in a fork's `config/rspamd/deployment/` (or back
  them up) before rerunning the installer.

## 7. Distribution and identity architecture

- Every executable image is referenced by manifest digest in Quadlets
  (`Pull=never`). Locks under `images/` bind tag, digest, Image ID, size,
  creation timestamp, labels, recipe hash and base image annotations.
- The derived `podman-rspamd` image shares all layers (`diff_ids`) and runtime
  configuration with the official Rspamd base; only metadata labels and the
  build timestamp differ. See [IMAGES.md](IMAGES.md).
- OCI archives are exported with `--uncompressed` to keep manifests
  byte-identical and are validated statically before import. See
  [OCI_DISTRIBUTION.md](OCI_DISTRIBUTION.md).
