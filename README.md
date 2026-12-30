# podman-rspamd

[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Podman rootless + Quadlet](https://img.shields.io/badge/Podman-rootless%20%2B%20Quadlet-892ca0.svg)](https://docs.podman.io/)
[![Rspamd 4.3.5](https://img.shields.io/badge/Rspamd-4.3.5-1f4e79.svg)](https://rspamd.com/)

**[Português (Brasil)](README.pt-BR.md)**

Build, install and distribute **Rspamd 4.3.5** with **Redis 8.12.2** and
**Unbound 1.26.3** using **rootless native Podman** and **Quadlet/systemd** on
Debian — no Docker Engine, no Docker Compose, no Podman Compose, no Alpine and
no privileged containers.

> **Project status:** repository revision `R06` (Redis network isolation),
> homologated as of 2026-12-30; the OCI image release remains `4.3.5-r04` with
> the same pinned digests and locks in `images/`. R06 is
> preventive hardening (not a CVE fix): Redis joins only the native internal
> Podman bridge `podman-rspamd-redis-net` (`Internal=true`,
> `10.222.1.0/24`), while Rspamd stays dual-homed and keeps its DNS/egress.
> Runtime results in this documentation were validated with the isolated test
> battery (`tests/isolated_e2e.sh`), the deployment-profile battery
> (`tests/deployment_profile_e2e.sh`), the standalone smoke test
> (`tests/standalone_smoke.sh`) and the disposable-user stateless E2E
> (`tests/stateless_e2e.sh`) on Debian 13 / Podman 5.4.2 / Buildah 1.39.3. The
> default profile remains `deployment`. No image or package has been published
> to any registry or release.

## Contents

- [Objective](#objective)
- [Architecture](#architecture)
- [Official Rspamd image vs derived podman-rspamd image](#official-rspamd-image-vs-derived-podman-rspamd-image)
- [Prerequisites](#prerequisites)
- [Supported versions](#supported-versions)
- [Repository layout](#repository-layout)
- [Build the image](#build-the-image)
- [Standalone installation](#standalone-installation)
- [Full installation with Redis and Unbound (Quadlet)](#full-installation-with-redis-and-unbound-quadlet)
- [Managing with Quadlet and systemd](#managing-with-quadlet-and-systemd)
- [Ports and protocols](#ports-and-protocols)
- [Variables and configuration](#variables-and-configuration)
- [Secure secret generation](#secure-secret-generation)
- [Persistence](#persistence)
- [Backup and restore](#backup-and-restore)
- [Updating](#updating)
- [OCI export and import](#oci-export-and-import)
- [Uninstall](#uninstall)
- [Tests](#tests)
- [Troubleshooting](#troubleshooting)
- [Limitations and security requirements](#limitations-and-security-requirements)
- [Licensing and credits](#licensing-and-credits)
- [Documentation](#documentation)

## Objective

`podman-rspamd` provides a reproducible, auditable and self-contained way to
run the Rspamd anti-spam engine on a single Linux host:

- **Rootless and native:** rootless Podman with Quadlet units generated as
  `systemd --user` services; no rootful service, no Docker compatibility layer.
- **Separate components:** Rspamd (`podman-rspamd` derived image), Redis
  (official image) and Unbound (homologated Debian-based image) run as separate
  containers on a private bridge network. Redis and Unbound are never embedded
  in the Rspamd image.
- **Pinned and verifiable:** every executable image is referenced by
  `@sha256:` digest, `Pull=never` is set, and build/verify/import scripts check
  the images against `images/rspamd/image.lock` and `images/unbound/image.lock`.
- **Secure defaults:** no predefined credentials, loopback-only published
  ports, private Redis/DNS, dropped capabilities, read-only mounts and a
  read-only Unbound root filesystem.
- **Portable:** the repository has no dependency on any external project
  directory, host-specific path or user name. Runtime data lives in named Podman
  volumes on the native Linux filesystem.

## Architecture

![podman-rspamd architecture overview](docs/assets/architecture-overview.svg)

- **Rspamd** (`podman-rspamd-rspamd`, `10.222.0.4`): proxy/Milter `11332`,
  normal/HTTP scan `11333`, controller `11334`. Published only on
  `127.0.0.1:11332-11334`. Runs as UID/GID `11333` with all capabilities
  dropped and `no-new-privileges`.
- **Redis** (`podman-rspamd-redis`, `10.222.1.2`, R06): Bayes/history/greylist
  state; `requirepass` from a Podman secret, protected mode on, no host port,
  AOF/RDB in the named volume `podman-rspamd-redis-data` (`/data`). Attached
  **only** to the internal bridge network `podman-rspamd-redis-net`
  (`Internal=true`, `10.222.1.0/24`), without an external default route/NAT.
- **Unbound** (`podman-rspamd-unbound`, `10.222.0.2`): recursive,
  DNSSEC-validating resolver built from Debian packages; no public forwarders;
  read-only rootfs, all capabilities dropped, no host port, access control
  limited to `10.222.0.0/24`.
- **Two private networks (R06):** original `podman-rspamd-net`
  (`10.222.0.0/24`, gateway `10.222.0.1`) keeps Unbound and Rspamd and provides
  Rspamd egress/default route plus internal DNS; dedicated internal
  `podman-rspamd-redis-net` (`10.222.1.0/24`, gateway `10.222.1.1`,
  `Internal=true`) connects only Rspamd (`10.222.1.3`) and Redis (`10.222.1.2`).
  Unbound is reachable only on the original network; Redis only on the
  internal network. See [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md)
  for the topology, collision checks, migration/rollback and the limitation
  that `Internal=true` is not absolute isolation against a privileged host,
  authorized workloads or Rspamd acting as a proxy.
- **Persistence:** `deployment`/`lab` use named volumes
  `podman-rspamd-rspamd-data` (`/var/lib/rspamd`) and
  `podman-rspamd-redis-data` (`/data`). The opt-in **`stateless`** profile
  replaces the Rspamd volume with an explicit ephemeral tmpfs (64 MiB) and
  stores Bayes, dynconf, history and the Hyperscan cache in the persistent
  Redis volume.
- **Configuration:** read-only bind mounts from `~/podman-rspamd/config`,
  separated into shared `base/`, default `deployment/`, test-only `lab/` and
  opt-in `stateless/` profiles.

Detailed diagrams and data flows: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Official Rspamd image vs derived podman-rspamd image

This project clearly distinguishes the two images:

| | Official Rspamd image (upstream base) | Derived `podman-rspamd` image (built by this project) |
| --- | --- | --- |
| Reference | `docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7` (`4.3.5`) | `localhost/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186` (tag `4.3.5-r04`) |
| Built by | Rspamd upstream project | `Containerfile` + `scripts/build-rspamd-image.sh` in this repository |
| Base | Debian 13.8 `trixie-slim` | Same as official (unmodified) |
| Difference | — | OCI metadata labels only; no packages, user, entrypoint, command, environment, port or layer changed |
| Rootfs layers | 3 uncompressed OCI layers | Identical `diff_ids` to the official image |
| Image ID | `sha256:85ccbb91488b0fc36b361e089a1043161adcd28be829d6539fa36541580e4926` | `sha256:73b47057e2e5334c8d40778c1b854a2c05fcd787856774267cbedde847840e27` |
| Lock | Pinned in `Containerfile`, `scripts/common.sh` and docs | `images/rspamd/image.lock` |

The derived image exists so the project has a stable OCI identity (title,
description, version, revision, source, documentation, license, recipe/base
labels) that can be verified and later published, while running the exact
official Rspamd payload. Using the official image directly remains possible by
editing the Rspamd Quadlet `Image=` line; the supported project path uses the
derived image. The Unbound image and lock (`localhost/rspamd-lab-unbound:…`,
digest `sha256:62125614…`) are preserved unchanged from the homologated baseline;
the historical name is part of its locked recipe hash. Full details:
[docs/IMAGES.md](docs/IMAGES.md).

## Prerequisites

- Debian 13 (trixie) or compatible Linux distribution with `systemd` and
  **cgroup v2** (memory controller enabled). A Debian VM is recommended for
  production; WSL2 works with systemd enabled but is not a 24×7 platform.
- Rootless **Podman** (tested with **5.4.2**) and **Buildah 1.39.3**;
  `netavark`/`aardvark-dns`; non-root user with subuid/subgid mappings and
  lingering enabled (`loginctl enable-linger "$USER"`).
- Python 3, Bash 5, `tar`, `ss`, `sha256sum`, `systemd-analyze` (for tests).
- For **podman-rspamd**: network access to `docker.io` to pull the pinned
  official Rspamd base (if not present) and Redis image. No Docker/Compose is
  required.
- For **Unbound**: the external OCI archive
  `unbound_1.26.3-deb13u1-r02_oci.tar` + `.sha256` imported with
  `scripts/import-image.sh`. **Current availability:** the archive is not in
  this repository and has not been published in any release, registry or
  download URL; it is currently supplied separately by the maintainer through an
  approved channel, or can be exported on a host that already has the locked
  local image with `scripts/export-image.sh --image unbound`. Local rebuilds
  are not bit-for-bit reproducible and generally do not match the lock; see
  [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md) for the exact filename,
  availability and future distribution procedure.
- Loopback ports `11332-11334` free (or the stack already running for an
  in-place update).

## Supported versions

| Component | Version | Identity mechanism |
| --- | --- | --- |
| podman-rspamd | `4.3.5-r04` (Rspamd 4.3.5) | `images/rspamd/image.lock` (digest `sha256:7699a5bb…`) |
| Redis | `8.12.2` (Debian trixie official image) | digest `sha256:2b35f3c1…` in scripts and Quadlet |
| Unbound | `1.26.3-0+deb13u1` (Debian 13 packages) | `images/unbound/image.lock` (digest `sha256:62125614…`) |
| Build / runtime | Debian 13, Podman 5.4.2, Buildah 1.39.3, systemd 257, `linux/amd64` | recipe hash includes Buildah version; other versions not validated in R04 |

No automatic updates: images are pinned by digest and Quadlets use
`Pull=never`.

## Repository layout

| Path | Contents |
| --- | --- |
| `Containerfile` | Main build: metadata-only OCI derivative of the pinned official Rspamd image |
| `.containerignore`, `.gitignore`, `.gitattributes`, `.editorconfig` | Build context, Git hygiene and editor conventions |
| `Makefile` | Convenience targets for build, verify, checks, install and export |
| `config/rspamd/{base,deployment,lab}/` | Rspamd configuration profiles |
| `config/unbound/unbound.conf` | Locked recursive Unbound configuration |
| `config/healthchecks/` | Liveness and readiness probes |
| `images/rspamd/image.lock` | Lock for the derived podman-rspamd image |
| `images/unbound/{Containerfile,image.lock}` | Preserved homologated Unbound image definition and lock |
| `quadlet/` | Six Quadlet units (network, two volumes, three containers) and README |
| `scripts/` | `common.sh`, build/verify/ensure/export/import (`oci-archive-check.py`), install/start/stop/uninstall, backup/restore |
| `tests/` | Static checks, docs link checker, public-tree audit, Quadlet generator check, isolated end-to-end battery, probes and synthetic fixtures |
| `examples/` | Standalone run, optional systemd drop-in, MTA/Milter notes and a validation-only CI proposal (not enabled) |
| `docs/` | Architecture, configuration, images, OCI distribution, operations, security model, sources and SVG diagrams |
| `.github/` | Issue templates and pull request template (no workflow enabled) |
| `AGENTS.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CHANGELOG.md`, `NOTICE`, `LICENSE` | Project governance, contribution and licensing documents |

## Build the image

```bash
# Pull the pinned official base if needed, build the derived OCI image with a
# fixed timestamp, embed the recipe label and verify against the lock:
bash scripts/build-rspamd-image.sh

# or
make image
```

The script uses `podman build --format oci --platform linux/amd64 --pull-never
--timestamp 1798416000`, stages a minimal context under
`~/podman-rspamd/images/rspamd-build`, and prints tag, digest, Image ID and
size. It then verifies the image against `images/rspamd/image.lock` (tag,
manifest digest, Image ID, size, Created, labels, base annotations, recipe hash,
Containerfile hash, rootfs `diff_ids`). Any drift fails closed.

```bash
bash scripts/verify-image.sh --image rspamd
podman image inspect --format '{{.Id}} {{.Digest}} {{json .Labels}}' localhost/podman-rspamd:4.3.5-r04
```

A bare `podman build` without the recipe build argument does not match the lock;
use the script or `make image`. The build is deterministic with the locked base,
timestamp and Buildah version (reproducing `sha256:7699a5bb…`). See
[docs/IMAGES.md](docs/IMAGES.md) for the recipe formula and relock policy.

## Standalone installation

Standalone mode runs only the derived image (no Redis/Unbound) as a quick smoke
test: it starts the Rspamd container on loopback and checks `/ping`. It uses
upstream default configuration, including the upstream default controller
password, so **never expose it beyond loopback** and do not use it as a
production deployment. Full walkthrough:
[examples/standalone/README.md](examples/standalone/README.md).

`--network none` cannot publish a port: with that network mode Podman discards
the `-p`/`--publish` mapping (with a warning), so `127.0.0.1:11334` is never
published and the host `/ping` check fails. The standalone command therefore
uses the default rootless Podman network, publishes only `127.0.0.1:11334`, and
keeps all capabilities dropped plus `no-new-privileges`. It is not attached to
the stack's private network and has no Redis or Unbound.

```bash
podman run --rm -d --name podman-rspamd-standalone \
  --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:11334:11334 \
  localhost/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186
# /ping -> pong
python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:11334/ping', timeout=5).read().decode())"
podman rm -f podman-rspamd-standalone
```

This documented command is exercised by `tests/standalone_smoke.sh`.

## Full installation with Redis and Unbound (Quadlet)

The full stack is the supported deployment: Rspamd + Redis + Unbound + private
network + named volumes, managed by `systemd --user` through Quadlets.

```bash
# 1. Build and verify the derived podman-rspamd image
bash scripts/build-rspamd-image.sh

# 2. Make the locked Unbound image available (external OCI archive, offline import)
bash scripts/import-image.sh --image unbound --archive /path/unbound_1.26.3-deb13u1-r02_oci.tar

# 3. Install files, generated credentials, Podman secrets and Quadlets.
#    This does NOT start services. Default profile: deployment.
bash scripts/install.sh
# For a disposable test lab only: PODMAN_RSPAMD_PROFILE=lab bash scripts/install.sh

# 4. Start in dependency order and wait for health + authenticated readiness
bash scripts/start.sh
```

What `install.sh` does:

1. Preflight: non-root user, rootless Podman with systemd cgroup v2, native
   filesystem for `~/podman-rspamd` and the Quadlet directory,
   `systemctl --user` reachable, loopback ports `11332-11334` free (or owned by
   this stack during an update).
2. Ensures the official Redis image by digest, the derived podman-rspamd image
   (build + verify if absent) and the Unbound image (verify if present; build
   only if absent, which must match the lock to pass).
3. Copies `config/rspamd/base/` plus the selected profile (`deployment` by
   default) into `~/podman-rspamd/config/rspamd/local.d/` and the healthcheck
   scripts into `~/podman-rspamd/config/healthchecks/`.
4. Generates `~/podman-rspamd/secrets/redis-password` and
   `controller-password` (`0700`/`0600`, only if absent) and creates Podman
   secrets `podman-rspamd-redis-server-auth`,
   `podman-rspamd-redis-client-auth` and `podman-rspamd-controller-auth` (with a
   PBKDF2 hash produced inside the pinned image; the password is passed by
   environment only).
5. Installs the six Quadlet files into `~/.config/containers/systemd/`, runs
   `systemctl --user daemon-reload` and confirms that the three container units
   were generated.

`scripts/start.sh` starts Unbound and Redis, waits for `healthy`, starts
Rspamd, waits for `healthy` and then checks authenticated `/ready` on the
controller.

Basic verification after start:

```bash
podman ps --filter name=podman-rspamd
python3 - <<'PY'
import json, urllib.request
print("ping:", urllib.request.urlopen("http://127.0.0.1:11334/ping", timeout=5).read().decode().strip())
pw = open("/home/USER/podman-rspamd/secrets/controller-password").read().strip()  # replace USER
req = urllib.request.Request("http://127.0.0.1:11334/ready", headers={"Password": pw})
print("ready:", urllib.request.urlopen(req, timeout=5).read().decode())
PY
```

Stop without losing data: `bash scripts/stop.sh`. Default install profile:
`deployment` (Bayes upstream defaults, greylisting disabled pending MTA
policy). The `lab` profile is experimental and used by tests only.

### Stateless profile (opt-in)

`stateless` is an explicit variant of `deployment`; it never becomes the
default and does not migrate or delete existing volumes automatically. It
keeps the deployment Bayes thresholds (`min_learns=200`, `min_tokens=11`,
`new_schema=true`), disables greylisting, and adds Redis-backed state:

- `dynconf.conf`: `enabled=true; backend="redis"; key="rspamd_dynconf"` (scores,
  actions and symbols overrides survive container recreation);
- `history_redis.conf`: compressed list `podman_rspamd_history_zst`
  (TTL 432000 s, 200 rows; populated by messages scanned through the
  proxy/Milter path);
- `worker-hs_helper.inc`: Hyperscan cache backend `redis`, namespace
  `podman_rspamd_zhs:<platform_id>:<hash>`, TTL 30 days (compiled caches are
  loaded from Redis on restart);
- Rspamd `/var/lib/rspamd` is an ephemeral tmpfs
  (`PodmanArgs=--mount type=tmpfs,destination=/var/lib/rspamd,tmpfs-size=67108864,tmpfs-mode=0750,chown=true`)
  owned by `11333:11333`; local RRD/statistics and map/compiled caches are
  rebuilt after recreation (they are not persistent). Bayes, dynconf, history
  and Hyperscan caches remain in the persistent Redis volume.

```bash
# Explicit selection; existing deployment/lab installations are untouched
PODMAN_RSPAMD_PROFILE=stateless bash scripts/install.sh
bash scripts/start.sh

# Update/reinstall preserves the profile recorded in ~/podman-rspamd/INSTALL_PROFILE
bash scripts/install.sh
```

No image, digest, lock or `Containerfile` change is required: all profiles use
the same pinned images. Reserved `podman-rspamd-rspamd-data` volume, if present
from an earlier deployment, is preserved and not mounted/deleted by `stateless`.

**Profile marker and changes (R05.1):** `~/podman-rspamd/INSTALL_PROFILE` is
validated strictly (`deployment`, `lab` or `stateless` only). An
invalid/unreadable marker, a marker/Quadlet/config mismatch, or an absent marker
in an R05/R05.1 stateless state is refused before any stop/removal/change with
non-destructive repair instructions; only the proven legacy R04.1 layout
without a marker is accepted explicitly as `deployment`. A profile change
requires the stack stopped AND its containers removed
(`scripts/stop.sh` then `scripts/uninstall.sh` without `--purge`, keeping
volumes/state), followed by an explicit
`PODMAN_RSPAMD_PROFILE=<profile> bash scripts/install.sh`. `install.sh` commits
the marker atomically after validation and rolls back file/unit changes if the
install fails (volumes are never touched).

**Backup/restore metadata (R05.1):** `scripts/backup.sh` backs up only the Redis
volume for `stateless` and records `profile=stateless`; `BACKUP_INFO.txt` is now
covered by `MANIFEST.sha256` and the profile marker is archived inside
`state-config-secrets.tar.gz`. `restore.sh` strictly validates the manifest,
metadata, volume inventory, marker and config consistency before creating any
state or volume; it accepts the explicit R04.1 legacy format but refuses old
incomplete R05 backups, corrupted/divergent metadata and extra/missing files.
SHA-256 detects corruption/inconsistency when the manifest is trusted; it is
not a signature or authenticity guarantee against deliberate tampering with
both backup and manifest. `restore.sh` restores the profile's volumes and
marker; subsequent `scripts/install.sh` reuses the marker, recreates Podman
secrets from the restored files and replaces config templates/healthchecks with
the project's files (custom restored `local.d` edits must live in the project
templates to be retained).

**Readiness, rollback and limits:** `/ready` reflects the controller worker,
not Redis availability or end-to-end mail-processing health. During a Redis
outage Rspamd stays healthy with the last known dynamic state and `/ready` can
still return 200, while writes for dynconf, history, Hyperscan cache refresh and
learning/Bayes fail until Redis recovers; monitor Redis health/logs separately
and do not treat `/ready` alone as service availability. Switching explicitly
back to `PODMAN_RSPAMD_PROFILE=deployment` performs rollback to the baseline
profile without deleting Redis data, but the deployment profile's local file
backend does **not** automatically apply the Redis dynconf overrides, history
or Hyperscan cache: keeping keys in Redis is physical preservation, not
functional rollback or automatic migration. The 64 MiB tmpfs limits local
Rspamd state (large maps/compiled data can fill it); RRD/statistics, `.map` and
other local caches are ephemeral and reset. DKIM is not configured (if added,
use persistent storage/Podman secrets, never tmpfs). `history_redis` defaults to
`subject_privacy = false` and 5-day TTL/200 rows: message subjects can be kept
in Redis, so review privacy/retention and set `subject_privacy = true` if
required. Redis is a single private instance without automatic memory
limits/eviction: use a dedicated instance, monitor memory/capacity and avoid
evicting Bayes/dynconf/history keys. This project revision is lab-validated,
not a high-availability or production-certified deployment. See
[docs/OPERATIONS.md](docs/OPERATIONS.md) and
[docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Managing with Quadlet and systemd

```bash
systemctl --user status podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service
systemctl --user restart podman-rspamd-rspamd.service
systemctl --user stop podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service
systemctl --user daemon-reload                 # after changing Quadlet files
journalctl --user -u podman-rspamd-rspamd.service -n 100 --no-pager
```

- `[Install] WantedBy=default.target` is applied by the Quadlet generator; do
  not run `systemctl enable` on generated units. With lingering enabled, user
  services start at boot.
- Rspamd has `Wants=` (not `Requires=`) for Redis and Unbound: a dependency
  outage does not tear Rspamd down; it reconnects when the dependency returns.
- Optional resource limits can be added with a systemd drop-in; see
  [examples/quadlet-dropin/10-resource-limits.conf](examples/quadlet-dropin/10-resource-limits.conf).
- To change published ports, edit the `PublishPort=` lines in
  `quadlet/podman-rspamd-rspamd.container`, reinstall (`install.sh`) and
  restart. Keep loopback addresses; see [Limitations and security
  requirements](#limitations-and-security-requirements).

## Ports and protocols

| Port | Where | Protocol / purpose | Exposure |
| --- | --- | --- | --- |
| `11332/tcp` | Rspamd proxy worker | Sendmail Milter v6 for MTA integration | `127.0.0.1` only |
| `11333/tcp` | Rspamd normal worker | HTTP scan API (`/checkv2`) | `127.0.0.1` only |
| `11334/tcp` | Rspamd controller | HTTP controller/UI/API (`/ping` open; `/ready`, `/stat`, learn endpoints authenticated) | `127.0.0.1` only |
| `6379/tcp` | Redis | Redis protocol with `requirepass` | Internal Redis network `podman-rspamd-redis-net` (`10.222.1.2`) only; never published |
| `5335/tcp+udp` | Unbound | Recursive DNS + DNSSEC | Private network `10.222.0.2` only |
| `53/tcp+udp` (egress) | Unbound → Internet | Root/authoritative DNS and RBL lookups | Outbound via Podman NAT |

## Variables and configuration

Full reference: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

| Variable | Default | Purpose |
| --- | --- | --- |
| `PODMAN_RSPAMD_PROFILE` | `deployment` | Configuration profile (`deployment` or `lab`) installed by `scripts/install.sh` |
| `PODMAN_RSPAMD_DIST_DIR` | `~/podman-rspamd-dist` | External directory for OCI archives exported/imported by scripts |
| `PODMAN_RSPAMD_BACKUP_DIR` | `~/podman-rspamd-backups` | Default parent directory for `scripts/backup.sh` |
| `FORCE_REBUILD_RSPAMD` / `FORCE_REBUILD_UNBOUND` | `0` | Force rebuild in `ensure-image.sh` even when the digest-pinned image exists |
| `UNBOUND_ALLOW_NEW_DIGEST` | `0` | Reviewed-relock gate in `build-unbound-image.sh` only |
| `PODMAN_RSPAMD_HOME` | `~/podman-rspamd` | State directory (installer requires the default; tests/backup/restore may override) |
| `PODMAN_RSPAMD_QUADLET_DIR` | `~/.config/containers/systemd` | Quadlet destination directory |
| `PODMAN_RSPAMD_PODMAN` | `podman` | Optional Podman command prefix with global options (used for isolated storage in tests) |

Configuration files live in `config/` and are installed to
`~/podman-rspamd/config/`:

- `config/rspamd/base/`: `options.inc` (internal DNS `10.222.0.2:5335`,
  `task_timeout=15s`), `worker-controller.inc` (secret include, `secure_ip`
  override, no file/shm inputs), `worker-normal.inc`, `worker-proxy.inc`
  (`milter = yes`), `redis.conf`.
- `config/rspamd/deployment/`: `classifier-bayes.conf` (`min_learns=200`,
  `min_tokens=11`, `new_schema=true`) and `greylist.conf` (`enabled=false`,
  documented as an MTA policy decision).
- `config/rspamd/lab/`: experimental overrides used only by tests
  (`min_learns=1`, greylist disabled). Never select the lab profile in
  production.
- `config/unbound/unbound.conf`: baked into the locked Unbound image (recursive,
  DNSSEC validator, no forwarders, access control `10.222.0.0/24`).

`scripts/install.sh` replaces the runtime `local.d` and healthcheck copies on
every run; keep customizations in a fork's `config/rspamd/deployment/` (or back
them up) before reinstalling. Test configuration changes with:

```bash
podman exec podman-rspamd-rspamd rspamadm configtest
python3 tests/sanitized_config.py     # allow-listed fields, passwords redacted
```

Never publish raw `rspamadm configdump` output: it exposes the Redis password.

## Secure secret generation

No credential is predefined or stored in this repository. `scripts/install.sh`
creates:

| Local file (`~/podman-rspamd/secrets/`, `0700`) | Mode | Podman secret | Content |
| --- | --- | --- | --- |
| `controller-password` | `0600` | `podman-rspamd-controller-auth` | 48 hex chars from Python `secrets.token_hex(24)`, hashed inside the pinned podman-rspamd image with `rspamadm pw`; secret stores `password = "<PBKDF2 hash>";` |
| `redis-password` | `0600` | `podman-rspamd-redis-server-auth` and `podman-rspamd-redis-client-auth` | 48 hex chars; server secret stores `requirepass <password>`, client secret stores `password = "<password>";` |

Manual generation alternative (if you provision secrets yourself, never commit
them):

```bash
install -d -m 0700 ~/podman-rspamd/secrets
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > ~/podman-rspamd/secrets/redis-password)
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > ~/podman-rspamd/secrets/controller-password)
chmod 0600 ~/podman-rspamd/secrets/*-password
```

The installer reuses existing files and Podman secrets. Rotation steps are in
[docs/CONFIGURATION.md](docs/CONFIGURATION.md). The controller password file is
read by `scripts/start.sh`, `tests/http_checks.py` and
`config/healthchecks/rspamd-readiness.py` without printing or passing the value
in process arguments.

## Persistence

| Resource | Type | Mount | Owner / mode | Content |
| --- | --- | --- | --- | --- |
| `podman-rspamd-rspamd-data` | named Podman volume (`deployment`/`lab` only) | `/var/lib/rspamd` | `11333:11333` `0750` | Rspamd local state, RRD, dynconf JSON (file backend) and maps cache |
| (none in `stateless`) | ephemeral tmpfs | `/var/lib/rspamd` | `11333:11333` `0750` | RRD/statistics, maps cache and socket; lost/rebuilt on recreation |
| `podman-rspamd-redis-data` | named Podman volume | `/data` | `999:999` `0755` | Redis AOF/RDB (Bayes, dynconf, history and Hyperscan cache in `stateless`) |
| `~/podman-rspamd/config` | host directory (native Linux FS) | bind mounts read-only | `0755`/`0644` | Rspamd `local.d`, healthcheck scripts |
| `~/podman-rspamd/secrets` | host directory | via Podman secrets only | `0700`/`0600` | Generated credentials |

Volumes survive `scripts/stop.sh`, `systemctl --user stop`, container
recreation and `scripts/uninstall.sh` (without `--purge`). The isolated test
verifies that a synthetic marker in `/var/lib/rspamd`, a Redis key and Bayes
state survive container removal/recreation. Never store runtime data under
`/mnt/c` or other Windows mounts. Do not run `podman system prune/reset`.

## Backup and restore

`scripts/backup.sh` and `scripts/restore.sh` implement a consistent,
disposable-resource-tested backup flow. Backups contain local secrets: keep
them private (`0700` directories, `0600` files), encrypted at rest and out of
Git.

```bash
# Backup (stack must be stopped; backup.sh refuses running containers)
bash scripts/stop.sh
bash scripts/backup.sh                                   # -> ~/podman-rspamd-backups/backup-<UTC>
# or: bash scripts/backup.sh --output /secure/backup-dir

# Restore into a clean environment (verify checksums, volumes, config, secrets)
bash scripts/uninstall.sh --purge
bash scripts/restore.sh --from /secure/backup-dir
bash scripts/install.sh
bash scripts/start.sh
```

The backup directory contains `podman-rspamd-redis-data.tar`, plus
`podman-rspamd-rspamd-data.tar` for `deployment`/`lab` (not for `stateless`),
`state-config-secrets.tar.gz` (config, secrets and `INSTALL_PROFILE`),
`BACKUP_INFO.txt` (`backup_format=R05_1`, `profile=`, exact `volumes=` inventory)
and `MANIFEST.sha256`, which covers every required file including
`BACKUP_INFO.txt` itself. `restore.sh` validates manifest syntax/checksums and
exact file coverage, metadata/profile/volume inventory, marker inside the
archive and config/profile consistency **before** creating any state directory
or volume; it restores only the profile's volumes and marker; refuses to
overwrite existing containers, volumes, Quadlets or state; restores file modes
(`0755` config dirs, `0644` files, `0755` healthchecks, `0700`/`0600` secrets);
and fixes only the root of each restored volume inside the rootless user
namespace (`podman unshare chown 11333:11333 … && chmod 0750`, `999:999` and
`0755` for Redis) because `podman volume import` does not restore the volume
root ownership. Genuine R04.1 legacy backups (no profile metadata, two legacy
volume archives, no marker) are accepted explicitly and restored as
`deployment`; old R05 backups whose `BACKUP_INFO.txt` is not covered by the
manifest, extra/missing files, or divergent profile/marker/config are refused
with non-destructive recovery guidance. After restore, `install.sh` preserves
the restored secrets and marker but re-copies config templates and healthchecks
from the project for that profile, so custom restored `local.d` edits are not
retained unless added to the project templates. SHA-256 checks detect
accidental corruption/inconsistency when the manifest is trusted but are not a
signature/MAC; keep backups encrypted/private and do not rely on SHA-256 alone
as proof of authenticity against deliberate tampering. See
[docs/OPERATIONS.md](docs/OPERATIONS.md).

## Updating

No automatic updates are configured. To update Rspamd, Redis, Unbound or the
configuration:

1. Use a new reviewed revision with updated Containerfile/digests, rebuilt
   image, updated locks and Quadlets and updated documentation
   ([docs/IMAGES.md](docs/IMAGES.md)).
2. Run static, Quadlet and the full isolated test battery; record old/new
   digests and Image IDs.
3. On the host: `scripts/stop.sh` → `scripts/backup.sh` → deploy the new
   revision → `scripts/build-rspamd-image.sh` (or import the reviewed archive)
   → `scripts/install.sh` → `scripts/start.sh` → verify `/ping`, `/ready`,
   benign scan, GTUBE and Milter.
4. Rollback by returning to the previous revision (its lock files pin the old
   digests) and, if data changed, restoring the pre-update backup in a clean
   state.

## OCI export and import

OCI archives are distributed separately from Git and are never stored inside
the repository tree (`scripts/export-image.sh` refuses to write there).
Exports **must** use `podman save --format oci-archive --uncompressed`:
default saves recompress layers to gzip, rewrite the manifest and break the
digest pin. Compressed archives are rejected fail-closed. Full procedure:
[docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md).

```bash
# Export (default output: ~/podman-rspamd-dist/; or use --output /external/path/file.tar)
bash scripts/export-image.sh --image rspamd
bash scripts/export-image.sh --image unbound

# Verify sidecar and static OCI content against the locks
sha256sum -c ~/podman-rspamd-dist/podman-rspamd_4.3.5-r04_oci.tar.sha256
python3 scripts/oci-archive-check.py \
  --archive ~/podman-rspamd-dist/podman-rspamd_4.3.5-r04_oci.tar \
  --lock images/rspamd/image.lock

# Import on the destination host (default storage, before install.sh)
bash scripts/import-image.sh --image rspamd --archive /path/podman-rspamd_4.3.5-r04_oci.tar
bash scripts/import-image.sh --image unbound --archive /path/unbound_1.26.3-deb13u1-r02_oci.tar
bash scripts/verify-image.sh --image rspamd
bash scripts/verify-image.sh --image unbound

# Isolated validation import (does not touch default storage/containers)
bash scripts/import-image.sh --image rspamd --isolated /tmp/podman-rspamd-iso \
  --archive /path/podman-rspamd_4.3.5-r04_oci.tar
```

**Future publication (not executed):** the repository documents manual
publication via GitHub Releases (attach `.tar` + `.sha256` assets with
verification commands) and via GitHub Container Registry using the
`org.opencontainers.image.source`/`.licenses` labels (manual `podman tag` /
`podman push` after approval). No release, tag, registry login or image push
was performed for this revision; see
[docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md).

## Uninstall

```bash
# Remove units, containers, Podman secrets and network; KEEP named volumes and ~/podman-rspamd
bash scripts/uninstall.sh

# Also remove named volumes and ~/podman-rspamd (make a backup first if needed)
bash scripts/uninstall.sh --purge
```

Images are retained and no prune/reset is performed; the script prints exact
`podman rmi` commands for the project images. See
[docs/OPERATIONS.md](docs/OPERATIONS.md).

## Tests

All tests use synthetic messages (`.invalid` domains, documentation IPs) and
disposable isolated resources; they never modify the default Podman storage or
print secrets.

```bash
# Static validation (shell/Python syntax, Containerfile policy, internal links, public-tree audit)
bash tests/static_checks.sh

# Documentation links including external URLs (network required)
python3 tests/check_docs.py --online

# Quadlet generation with the real Podman generator + systemd-analyze verify (temp dir only)
bash tests/check_quadlets.sh

# Full isolated end-to-end battery (needs the external Unbound OCI archive and network)
bash tests/isolated_e2e.sh --unbound-archive /path/unbound_1.26.3-deb13u1-r02_oci.tar

# Default deployment profile in isolated storage (min_learns=200; no limit reduction)
bash tests/deployment_profile_e2e.sh --unbound-archive /path/unbound_1.26.3-deb13u1-r02_oci.tar

# Standalone smoke test of the documented command (loopback port 11334)
bash tests/standalone_smoke.sh

# Real Quadlet + systemd --user stateless/rollback E2E (disposable test user ONLY)
PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 bash tests/stateless_e2e.sh

# Stubbed safety tests (non-root, isolated temp HOME, no network/Podman storage):
# C1 fail-closed preflight/ownership cleanup + C2/C3 profile/marker/backup/restore
# + R06 two-network preflight/ownership negatives
bash tests/stateless_preflight_tests.sh
bash tests/profile_backup_tests.sh
bash tests/r06_network_tests.sh

# R06 read-only probe of a running deployment/lab/stateless stack
# (internal network/routes/no external egress/Redis alias/auth/persistence)
bash tests/redis_isolation_probe.sh
```

The isolated batteries use their own Podman storage (`--root/--runroot`),
networks `podman-rspamd-net` (`10.222.0.0/24`) and internal
`podman-rspamd-redis-net` (`10.222.1.0/24`), temporary state and loopback
ports `28132-28134`, and snapshot the default Podman storage before/after. They
cover build + lock verification, Debian base, Rspamd 4.3.5, OCI metadata and
layer/runtime identity with the official base, rootless execution, privileges
and capabilities, Redis authentication/Bayes, Unbound/DNSSEC/RBL (14/14),
HTTP/Milter/GTUBE, persistence, backup/restore, OCI export/import and compressed
archive rejection. `tests/isolated_e2e.sh` uses the test-only `lab` profile;
`tests/deployment_profile_e2e.sh` homologates the default `deployment` profile
(`min_learns=200`, `min_tokens=11`, greylist disabled as documented, `q1`
refused). Details and individual probes: [tests/README.md](tests/README.md).
The validation-only CI workflow proposal under `examples/ci/` is **not
enabled** and performs no publication.

## Troubleshooting

| Symptom | Resolution |
| --- | --- |
| Port `11332-11334` in use | Stop the conflicting process; `ss -H -ltn 'sport = :11334'` identifies it. Re-running `install.sh` while this stack runs is treated as an update. |
| `Podman rootless=true is required` | Run as an unprivileged user with rootless Podman; do not use `sudo`. |
| `systemd --user is not reachable` | Enable a user session/linger (`loginctl enable-linger "$USER"`), ensure `dbus-user-session`; on WSL set `systemd=true` in `/etc/wsl.conf`. |
| `podman-rspamd image verified ... != lock` | The local image differs from `images/rspamd/image.lock`; rebuild with the locked inputs/toolchain or import the approved archive. A build can also fail closed if the official base was previously pulled by tag (`rspamd/rspamd:4.3.5`) in the same storage, because Buildah then records the tag in `org.opencontainers.image.base.name`; build in clean rootless storage with the base pulled by digest (e.g. separate `XDG_DATA_HOME`) or import the locked archive. Never edit the lock. |
| Imported image has a different digest / pin does not resolve | The archive was exported without `--uncompressed`. Re-export with `scripts/export-image.sh` and verify with `oci-archive-check.py`. |
| Controller `/ready` returns 401 or 429 | 401: wrong password secret or unreadable `local.d` (directories `0755`, files `0644`). 429: authentication throttling after failures; wait and retry with the correct password. |
| `permission denied` reading `/etc/rspamd/local.d` | Bind-mounted config directory lacks traverse/read permissions for UID 11333; restore `0755` dirs and `0644` files. |
| No DNS/RBL symbols or `*_BLOCKED` results | Check Unbound health and UDP/TCP 53 egress; test `tests/rbl_dns_checks.py` inside the rootless netns. Public RBL test points can be blocked by the access provider. |
| Redis `NOAUTH` or Bayes not working | Redis server/client secrets mismatch; rotate/recreate secrets cleanly (see [docs/CONFIGURATION.md](docs/CONFIGURATION.md)). |
| Rspamd logs `vm.overcommit_memory` warning | Host kernel tuning; not changed by this project. Evaluate `vm.overcommit_memory=1` on a VM per platform policy. |
| `11332` refuses HTTP | Expected: the proxy port speaks Milter only; use `11333/checkv2` for HTTP scans. |
| Tests fail pulling images / DNS checks | Pulls require access to `docker.io`; DNSSEC/RBL tests need outbound DNS and access to public test points. |

More detailed runbooks: [docs/OPERATIONS.md](docs/OPERATIONS.md).

## Limitations and security requirements

- Rootless Podman with systemd/cgroup v2 only; no Docker, Compose or
  privileged containers. Read [SECURITY.md](SECURITY.md) and
  [docs/SECURITY_MODEL.md](docs/SECURITY_MODEL.md) before deployment.
- Default endpoints have **no TLS**: Milter/HTTP/controller are plaintext on
  loopback. Loopback is reachable by other local users/processes; do not publish
  the ports on external interfaces without an authenticating TLS proxy or
  tunnel and a firewall review.
- Controller `/ping` is intentionally unauthenticated; other controller
  endpoints require the generated password (the upstream default `q1` is never
  loaded; `secure_ip` does not trust loopback).
- Redis 8.x is tri-licensed upstream (AGPLv3/RSALv2/SSPLv1); validate licensing
  for your use. This repository does not redistribute Redis binaries.
- The `lab` profile (`min_learns=1`, greylist disabled) is for tests only. The
  `deployment` profile uses Bayes upstream defaults and disables greylisting by
  default; review both for your mail environment. Greylisting/autolearn/expiry
  and `task_timeout` should be tuned against your MTA timeouts.
- Rspamd may download online maps over HTTPS (upstream behaviour); review
  egress/privacy. Unbound query/reply logging is enabled for observability;
  review retention/privacy for production.
- WSL2 works when systemd is enabled but is not a 24×7 platform; production
  VMs must validate boot/network-online behaviour separately.
- Unbound rebuilds are not bit-for-bit reproducible; deploy the locked image or
  its OCI archive. Image updates require a reviewed relock and full tests.
- DNS/RBL tests depend on external DNS and public test points; restricted
  networks may need dedicated production DNS/RBL arrangements.
- **R06 Redis network isolation limits:** `Internal=true` removes the external
  route/NAT from Redis's network but is **not absolute isolation**; a
  privileged host, the rootless user/Podman socket, an authorized workload on
  the internal network, or Rspamd acting as a proxy/forwarder (Rspamd is
  intentionally dual-homed for DNS/egress) can still move traffic. R06 is
  preventive hardening without a CVE claim, keeps images/locks unchanged, and
  requires verifying `10.222.1.0/24` against production host/VPN routes before
  deployment (do not assume the lab subnet is free in production). Migration
  and rollback are stopped/backup/uninstall(no purge)/install sequences; no hot
  migration is promised. See [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md).
- **`stateless` limitations (R05.1):** `/var/lib/rspamd` is a 64 MiB
  ephemeral tmpfs, so RRD/statistics graphs and local `.map`/compiled caches
  reset on container recreation (rebuilt/recreated on start; not migrated to
  Redis) and large local maps can exhaust 64 MiB. Redis is a single private
  instance without automatic `maxmemory`/eviction tuning; if shared/constrained,
  configure memory/capacity carefully or use a dedicated instance and never
  evict Bayes/dynconf/history data. `/ready` checks only the controller worker
  (not Redis): during a Redis outage Rspamd stays healthy with cached dynamic
  state while dynconf/history/Hyperscan-refresh/learning writes fail until
  recovery; monitor Redis separately. `history_redis` defaults to
  `subject_privacy=false`, `expire=432000` (5 days) and `nrows=200`; review
  subject privacy and TTL before production use. DKIM is not configured. Rollback
  to `deployment` keeps Redis keys physically but does not apply Redis dynconf
  overrides/history to the local file backend. No high-availability/production
  certification is claimed. The controller secret keeps the baseline
  precomputed-hash Podman secret (`M0`); Lupa/mandatory/pbkdf and `--lua-env`
  were evaluated and recorded in `docs/SECURITY_MODEL.md` (precomputed hash
  retained because raw-password secret alternatives weaken at-rest protection;
  Lupa/M1/M2 are not adopted). Repository publication remains manual.

## Licensing and credits

- **Original repository content:** scripts, configuration templates, Quadlet
  units, tests, documentation and diagrams are licensed under Apache License
  2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE). The pre-existing `LICENSE`
  file is preserved unchanged. This license does not relicense third-party
  components.
- **Upstream components (not relicensed):** Rspamd (Apache-2.0; bundled
  FastText language model CC BY-SA 3.0; Debian base packages), Redis (Redis 8.x
  tri-license AGPLv3/RSALv2/SSPLv1, separate container, not redistributed),
  Unbound (BSD-3-Clause, NLnet Labs; Debian packages), Debian (various DFSG
  licenses), Podman/Buildah/PodmanHello (Apache-2.0), Podlet (MPL-2.0,
  referenced conventions only, no code copied), OCI image-spec (Apache-2.0,
  annotations/labels conventions).
- **Image labels vs upstream licenses:** the derived image label
  `org.opencontainers.image.licenses=Apache-2.0` identifies the project's own
  metadata/contribution only; the runtime layers carry Rspamd, the FastText
  model (CC BY-SA 3.0) and Debian packages under their own licenses. The
  Unbound OCI archive bundles Unbound (BSD-3-Clause) and Debian packages.
- **Binary publication gate:** no image, OCI archive, package or release is
  published in this revision. Publication of binaries is conditional on
  validating and satisfying upstream redistribution obligations (see
  [NOTICE](NOTICE) and [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md)).
- **References:** see [docs/SOURCES.md](docs/SOURCES.md) for the upstream
  projects and specifications consulted. No code or assets from those projects
  are copied into this repository.

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) - topology, units, health model, data flows and diagrams
- [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md) - R06: internal Redis network, subnet decision, fail-closed preflight, migration/rollback and limitations
- [docs/CONFIGURATION.md](docs/CONFIGURATION.md) - profiles, ports, environment variables, secrets and rotation
- [docs/IMAGES.md](docs/IMAGES.md) — image identities, official vs derived, locks, reproducibility and update policy
- [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md) — export/import, validation, fail-closed rules and future manual publication
- [docs/OPERATIONS.md](docs/OPERATIONS.md) — install, lifecycle, backup/restore, update, uninstall and troubleshooting
- [docs/SECURITY_MODEL.md](docs/SECURITY_MODEL.md) — trust boundaries, controls, residual risks
- [docs/SOURCES.md](docs/SOURCES.md) — upstream references and how they were used
- [tests/README.md](tests/README.md) — test suites, probes and isolated battery details
- [config/README.md](config/README.md), [quadlet/README.md](quadlet/README.md), [images/unbound/README.md](images/unbound/README.md), [images/README.md](images/README.md)
- [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [AGENTS.md](AGENTS.md), [CHANGELOG.md](CHANGELOG.md)
- [README.pt-BR.md](README.pt-BR.md) — documentação em português do Brasil
