# Operations guide

This guide covers installation, lifecycle, backup/restore, updates,
uninstallation, troubleshooting and the operational limits verified in the
isolated test suite.

## 1. Prerequisites

- Debian 13 (trixie) or compatible Linux with systemd, cgroup v2, a native
  Linux filesystem for runtime data and rootless Podman/Buildah (tested with
  Podman 5.4.2 and Buildah 1.39.3).
- A non-root user with subuid/subgid mappings and lingering enabled so user
  services can start at boot: `loginctl enable-linger "$USER"`.
- `systemd --user` reachable (`systemctl --user show-environment`), cgroup v2
  with memory controller, Python 3, Bash, `ss`, `tar`, `sha256sum`.
- Loopback ports `11332-11334` free (or the stack already running).
- Network egress on UDP/TCP 53 for recursive Unbound/RBL lookups; HTTPS for
  pulling pinned official images when they are not already present.
- Unbound: the external OCI archive `unbound_1.26.3-deb13u1-r02_oci.tar`
  (+ `.sha256`) imported with `scripts/import-image.sh --image unbound
  --archive ...`, or an existing locked image. The archive is currently not
  published in this repository, any release or registry and is supplied
  separately through an approved channel; see
  [OCI_DISTRIBUTION.md](OCI_DISTRIBUTION.md) for availability and future
  distribution. Building from source must reproduce the locked digest, which is
  unlikely across rebuilds (not bit-identical), so use the archive for
  reproducible deployments.

No Docker Engine, Docker Compose, Podman Compose or `podman-docker` is needed or
supported.

## 2. Install, start and inspect

```bash
# 1) Derived podman-rspamd image (requires the pinned official Rspamd base)
bash scripts/build-rspamd-image.sh

# 2) Unbound image (choose one)
bash scripts/import-image.sh --image unbound --archive /path/unbound_1.26.3-deb13u1-r02_oci.tar
# or, only if the local build reproduces the locked digest:
# bash scripts/ensure-image.sh --image unbound    # builds when absent; fails closed on digest drift

# 3) Install files, generated secrets, Podman secrets and Quadlets (does not start)
bash scripts/install.sh                          # deployment profile (default)

# 4) Start and wait for health + authenticated readiness
bash scripts/start.sh

# 5) Inspect
systemctl --user status podman-rspamd-rspamd.service
podman ps --filter name=podman-rspamd
python3 config/healthchecks/rspamd-readiness.py
```

`scripts/install.sh`:

1. checks rootless Podman, cgroup v2, `systemctl --user`, native filesystem,
   free loopback ports and systemd user state (warns without hiding degraded
   state);
2. ensures the official Redis image by digest and calls `ensure-image.sh` for
   `rspamd` (builds/verifies lock) and `unbound` (verifies lock; builds only if
   the digest-pinned image is absent);
3. validates the profile marker/state/Quadlet/config consistency before
   changing files (invalid/unreadable/ambiguous marker or mismatch is refused
   with non-destructive repair guidance); a profile change requires the stack
   stopped and containers removed (`stop.sh` then `uninstall.sh` without
   `--purge`, preserving volumes/state) and an explicit
   `PODMAN_RSPAMD_PROFILE=<profile>`;
4. copies `config/rspamd/base/` + selected profile and healthchecks to
   `~/podman-rspamd/config/` (this replaces restored/custom `local.d` and
   healthcheck files with project templates);
5. creates or preserves `~/podman-rspamd/secrets/` and the three Podman secrets
   (`podman-rspamd-controller-auth`, `podman-rspamd-redis-server-auth`,
   `podman-rspamd-redis-client-auth`);
6. installs the Quadlet files to `~/.config/containers/systemd/`, runs
   `systemctl --user daemon-reload` and confirms the three container units were
   generated; `INSTALL_PROFILE` is committed atomically only after validation,
   and any install failure rolls back file/unit changes (volumes are never
   touched).

`scripts/start.sh` starts Unbound and Redis, waits for `healthy`, starts
Rspamd, waits for health and then polls authenticated `/ready` up to 60 s.

### Health model

- **Liveness:** Podman `HealthCmd` (`/ping` for Rspamd, authenticated `PING`
  for Redis, TCP connect for Unbound). On failure, `HealthOnFailure=kill` plus
  `Restart=on-failure` recreates the container.
- **Readiness:** host-side authenticated `GET /ready` on the controller with
  the password read from `~/podman-rspamd/secrets/controller-password` (never
  printed). `start.sh` requires readiness; a readiness failure does not kill
  the container. `/ready` indicates controller readiness only: it does **not**
  verify Redis availability (nor end-to-end mail/policy health). Monitor Redis
  health, memory and Rspamd Redis error logs separately and do not treat
  `/ready` alone as service availability.

### Logs

```bash
journalctl --user -u podman-rspamd-rspamd.service -n 100 --no-pager
journalctl --user -u podman-rspamd-redis.service -n 50 --no-pager
journalctl --user -u podman-rspamd-unbound.service -n 50 --no-pager
podman logs podman-rspamd-rspamd
```

Review and sanitize logs before sharing: never publish secrets, raw
`rspamadm configdump`, `podman inspect` environment/secret values or real mail.

## 3. Stop and restart

```bash
bash scripts/stop.sh      # stops Rspamd, Redis, Unbound; keeps containers' volumes/secrets/config
bash scripts/start.sh
```

Or with systemd directly:

```bash
systemctl --user restart podman-rspamd-rspamd.service
systemctl --user stop podman-rspamd-redis.service
```

A Redis or Unbound outage does not tear down Rspamd (`Wants=`, not
`Requires=`); Rspamd reconnects when dependencies return. The host readiness
probe only checks controller `/ready` and `/ping`, so it stays 200 during a
Redis outage; monitor Redis health and Rspamd Redis error logs separately.

### 2.1 Stateless profile (R05.1, explicit opt-in)

```bash
# Select once explicitly; default deployment/lab installations are unchanged
# (profile switch requires the stack stopped and containers removed first)
bash scripts/stop.sh
bash scripts/uninstall.sh            # without --purge: keeps volumes/state
PODMAN_RSPAMD_PROFILE=stateless bash scripts/install.sh
bash scripts/start.sh
# Later updates/restores reuse ~/podman-rspamd/INSTALL_PROFILE (stateless)
bash scripts/install.sh
```

- Installs the stateless Rspamd Quadlet as the canonical
  `podman-rspamd-rspamd.container` with an ephemeral tmpfs at
  `/var/lib/rspamd` (64 MiB, `11333:11333 0750` via
  `PodmanArgs=--mount type=tmpfs,...,chown=true`); no
  `podman-rspamd-rspamd-data` volume unit is installed. A legacy
  `podman-rspamd-rspamd-data` volume is preserved and not mounted/deleted.
- Enables Redis-backed `dynconf` (`rspamd_dynconf`), `history_redis`
  (`podman_rspamd_history_zst`, TTL 432000 s, zstd, 200 rows) and the Hyperscan
  cache backend (`podman_rspamd_zhs:<platform_id>:<hash>`, TTL 30 days, `GETEX`
  refresh). Redis remains the persistent `podman-rspamd-redis-data` volume;
  credentials are inherited from the global authenticated `redis` section.
- State inventory/limits: Bayes/dynconf/history/Hyperscan cache persist in
  Redis; local RRD/statistics, `.map` caches, `symbols.cache`/`stats.ucl` and
  sockets are ephemeral and recreated (graph history resets). The local tmpfs
  is limited to 64 MiB; large local maps/compiled state can fill it. DKIM keys
  are not configured; if added, store them in Podman secrets/persistent
  storage, never in tmpfs. Redis is a single private instance without automatic
  `maxmemory`/eviction tuning; use a dedicated instance, monitor memory/capacity
  and avoid evicting Bayes/dynconf/history data (keep `noeviction` semantics
  and size the instance; if shared, this is a capacity/SPOF risk).
- History privacy/retention: `history_redis.conf` ships
  `subject_privacy = false`, `expire = 432000` (5-day TTL) and `nrows = 200`;
  message subjects can therefore be stored in Redis. Review privacy/retention
  requirements and set `subject_privacy = true` in your fork/templates if
  subjects must not be retained. The R05 default (`false`) is intentionally kept
  unchanged in R05.1 (no behavior change to the homologated profile) and its
  privacy impact is documented/tested via config checks; changing it in a fork
  requires configtest + functional history/privacy retest. No high-availability,
  replication or production certification is claimed: the single Redis instance
  is a SPOF for Redis-backed state.
- Verified lifecycle: `systemctl --user restart podman-rspamd-rspamd.service`
  creates a new container ID/new tmpfs; auth, history, dynconf overrides and the
  Hyperscan Redis keyset persist and warm cache loads issue `GETEX` on Redis.
  `systemctl --user restart podman-rspamd-redis.service` preserves Redis keys
  via the named volume (`AOF yes`, `save 60 1`).
- Redis outage: Rspamd stays healthy, `/ready` stays HTTP 200 (controller-only),
  scans continue using the last cached dynconf state; Redis writes and cache
  refresh (`/plugins/dynconf/set|reset`, learning/Bayes writes, history writes,
  Hyperscan cache refresh) return 5xx/timeouts or degrade until Redis is healthy
  again and reconnection succeeds (retry; verified recovery). Monitor Redis
  independently; `/ready` is not a Redis readiness signal.
- Backup/restore/rollback: `backup.sh` backs up only the Redis volume for
  `stateless` and records `profile=stateless`; `BACKUP_INFO.txt` is covered by
  `MANIFEST.sha256` and `INSTALL_PROFILE` is archived in the state archive;
  `restore.sh` strictly validates before creating state/volumes, restores only
  that volume and writes the `stateless` marker; `install.sh` without
  `PODMAN_RSPAMD_PROFILE` reuses the marker. Validate restore in clean storage
  or on a disposable test user first. Rollback to baseline:
  stop -> `scripts/uninstall.sh` (no purge, keeps volumes/state) ->
  `PODMAN_RSPAMD_PROFILE=deployment bash scripts/install.sh` -> `start.sh`;
  this creates/uses the legacy `rspamd-data` volume and local dynconf file
  backend **while keeping the Redis volume and its keys physically intact**.
  The deployment profile's local file backend does **not** automatically apply
  Redis dynconf overrides, `history_redis` history or Hyperscan Redis cache;
  rollback is not a functional restoration or automatic migration of Redis
  state. No automatic data migration between local files and Redis is
  performed.

## 4. Persistence

Named Podman volumes on the native Linux filesystem:

| Volume | Mount | Owner / mode | Content |
| --- | --- | --- | --- |
| `podman-rspamd-rspamd-data` (`deployment`/`lab` only) | `/var/lib/rspamd` | `11333:11333` `0750` | Rspamd local state, RRD, maps and dynconf JSON (file backend) |
| `podman-rspamd-redis-data` (all profiles) | `/data` | `999:999` `0755` | Redis AOF/RDB (Bayes, learned IDs; dynconf/history/Hyperscan cache in `stateless`) |

In `stateless`, `/var/lib/rspamd` is an ephemeral tmpfs owned by
`11333:11333` mode `0750`; no `rspamd-data` volume is created or mounted.

Local state `~/podman-rspamd/config` (templates, healthchecks) and
`~/podman-rspamd/secrets` (generated credentials, `0700`/`0600`).

Never store runtime data on `/mnt/c` or other Windows mounts. Do not use
`podman system prune/reset`; remove resources by exact name/reference.

## 5. Backup and restore

`scripts/backup.sh` validates profile/state/Quadlet/config consistency first,
exports the active profile's named volumes with `podman volume export` (both
for `deployment`/`lab`; Redis only for `stateless`, never the legacy volume),
archives `config/`, `secrets/` and `INSTALL_PROFILE`, and writes `BACKUP_INFO.txt`
(`backup_format=R05_1`, `profile=`, exact `volumes=` inventory) and
`MANIFEST.sha256` covering **all** required files including `BACKUP_INFO.txt`.
The backup directory is created `0700` and files `0600` because it contains
credentials. `restore.sh` validates manifest syntax/checksums and exact file
coverage, metadata/profile/volume inventory, marker inside the state archive
and config/profile consistency **before** creating any state directory or
volume; it restores only that profile's volumes and marker, and the restored
marker lets `install.sh` reuse the same profile without repeating
`PODMAN_RSPAMD_PROFILE`. Genuine R04.1 legacy backups (no profile/format
metadata, two legacy volume archives, no marker in the archive) are accepted
explicitly and restored as `deployment` with the compatibility marker. Old R05
backups whose `BACKUP_INFO.txt` is not covered by the manifest, corrupted or
divergent metadata/marker, extra/missing/unexpected files and invalid manifests
are refused with non-destructive recovery guidance (recreate from the source
stack with R05.1 or use matching R05 tooling only after manual verification).
SHA-256 verifies corruption/inconsistency when the manifest is trusted but is
not a signature/MAC; keep backups encrypted/private and do not treat SHA-256
alone as authenticity proof against deliberate tampering. After restore,
`install.sh` preserves restored secrets and marker but replaces `local.d` and
healthchecks with the project templates for the selected profile; custom
restored local configuration edits are not retained unless carried in the
project templates.

```bash
# 1) Stop the stack for a consistent backup (required; backup.sh refuses running containers)
bash scripts/stop.sh

# 2) Backup (default: ~/podman-rspamd-backups/backup-UTC)
bash scripts/backup.sh
# or: bash scripts/backup.sh --output /secure/path/backup-2026-12-28

# 3) Copy the backup to encrypted/approved storage.
```

Restore (clean environment only; fail-closed if containers, volumes or
`~/podman-rspamd` already exist):

```bash
# 1) Ensure a clean state: remove the stack and its volumes/state (keeps images)
bash scripts/uninstall.sh --purge

# 2) Restore volumes, config, secrets and marker (strict pre-validation:
#    manifest/checksum/exact coverage, metadata/profile/volume inventory,
#    marker/config consistency BEFORE creating any state or volume)
bash scripts/restore.sh --from /secure/path/backup-2026-12-28

# 3) Reinstall templates/Quadlets/Podman secrets from restored credential files and start
bash scripts/install.sh
bash scripts/start.sh
```

Technical notes verified by the isolated test:

- Volume archives produced by `podman volume export` do not preserve owner/mode
  of the **volume root directory**. `restore.sh` fixes only the root
  non-recursively inside the rootless user namespace:
  `podman unshare chown 11333:11333 <mountpoint>; chmod 0750` for Rspamd and
  `999:999 0755` for Redis. Do not use recursive `chown -R`.
- Restored configuration directories must be `0755` and files `0644` (scripts
  `0755`) so the non-root container users can read bind-mounted `local.d` and
  healthchecks; secrets stay `0700`/`0600`.
- Restore works into a fresh environment; after restoring, Podman secrets are
  recreated from the restored `secrets/` files by `install.sh`. `install.sh`
  re-copies config templates and healthchecks for the profile, so custom
  restored `local.d` edits are replaced unless added to the project templates.
- For `stateless`, a pre-existing legacy `podman-rspamd-rspamd-data` volume is
  preserved untouched; it is not part of the stateless backup or restore.

Test drill (isolated storage only, synthetic data):

```bash
UNBOUND_OCI_ARCHIVE=/path/unbound_1.26.3-deb13u1-r02_oci.tar bash tests/isolated_e2e.sh
```

## 6. Updating

There is no automatic update (`Pull=never`, no `AutoUpdate`). A reviewed
revision is required for any image or configuration change:

1. Read the release notes/advisories for Rspamd, Redis, Unbound and the Debian
   base.
2. Update digests/Containerfile/recipes and locks per
   [IMAGES.md](IMAGES.md); never edit a lock to match an unreviewed build.
3. Run static, Quadlet and the full isolated test battery; record old/new
   digests and Image IDs.
4. On the deployment host:
   ```bash
   bash scripts/stop.sh
   bash scripts/backup.sh --output /secure/path/pre-update-backup
   # deploy the new repository revision
   bash scripts/build-rspamd-image.sh          # or import the reviewed archive
   bash scripts/install.sh
   bash scripts/start.sh
   ```
5. Verify `/ping`, `/ready`, a benign scan, a GTUBE rejection and Milter.
6. Rollback: restore the previous repository revision and images
   (`images/*/image.lock` pins), run `install.sh`/`start.sh`; if data migration
   required it, use the pre-update backup with `restore.sh` in a clean state.

### 6.1 R06 migration (R05.1 -> R06) and rollback (R06 -> R05.1)

R06 adds the internal Redis network `podman-rspamd-redis-net`
(`Internal=true`, `10.222.1.0/24`, Redis `10.222.1.2`) and moves Rspamd to
dual-homed per-network IPs (`10.222.0.4` original + `10.222.1.3` internal).
Images/locks, Redis auth, volumes, profiles and backup format are unchanged.
There is **no hot migration**: use the stopped, verified sequence for each
profile (`deployment`, `stateless`; `lab` for tests):

```bash
bash scripts/stop.sh
bash scripts/backup.sh --output /secure/path/pre-profile-change-backup
python3 scripts/backup_manifest.py --from /secure/path/pre-profile-change-backup
bash scripts/uninstall.sh            # no --purge: keeps volumes, state and secret files
# deploy the target tree (R06 for migration, baseline R05.1 for rollback)
bash scripts/install.sh              # same profile marker is reused; do not mix old/new containers
bash scripts/start.sh
```

- Migration R05.1 -> R06: R05.1's single network/Redis `10.222.0.3` is replaced
  by `podman-rspamd-net` + internal `podman-rspamd-redis-net`; data volumes,
  `~/podman-rspamd` config/marker and local secret files are preserved.
- Rollback R06 -> R05.1: same sequence with the preserved R05.1 tree; R05.1
  recreates only `podman-rspamd-net` (`10.222.0.3` for Redis). Redis data keys
  and Rspamd data volumes stay; R06 network is not part of backup data.
- Backups remain format `R05_1`; a backup made by R05.1 restores into R06 and a
  backup made by R06 restores into R05.1 (install/start recreate the target
  revision's networks). `restore.sh` itself does not create networks.
- Before install/start, fail-closed network preflight refuses an existing
  project network with divergent identity/config (for example a same-name
  non-internal network), a Podman network/host IPv4 route overlapping either
  project subnet, or an inspection error. Quadlet does not update existing
  networks; resolve a conflict manually without deleting foreign resources.
- Verify `podman-rspamd-redis-net` against production VPN/routes before
  deployment; do not assume the lab subnet is free in production.
- After start, `bash tests/redis_isolation_probe.sh` verifies routes, alias,
  external-egress negative/positive controls, auth and AOF on the running stack.
- Limitations: profile functional differences are the same as R05.1 (rollback
  `stateless` -> `deployment` does not make deployment apply Redis
  dynconf/history/Hyperscan); `Internal=true` is not absolute isolation
  (privileged host/Podman socket/authorized internal workloads/Rspamd proxy).
  See [NETWORK_ISOLATION.md](NETWORK_ISOLATION.md).

## 7. Uninstall

```bash
# Remove units, containers, Podman secrets and project networks (R06: both, only with identity/no-container proof); KEEP volumes + ~/podman-rspamd
bash scripts/uninstall.sh

# Also remove the active profile's named volumes and ~/podman-rspamd
# (deployment/lab: both volumes; stateless: Redis only, legacy rspamd-data kept)
bash scripts/uninstall.sh --purge
```

`uninstall.sh` resolves and validates the installed profile (strict marker or
proven R04.1 legacy layout) and checks config/Quadlet consistency **before**
stopping or removing anything. An invalid/unreadable/ambiguous marker or a
profile/Quadlet/config mismatch aborts with non-destructive repair guidance and
zero changes; it never guesses `deployment` and never deletes the legacy volume
on a corrupted stateless profile. For R06, each project network
(`podman-rspamd-net`, `podman-rspamd-redis-net`) is removed only after strict
inspection proves the expected project labels/bridge/internal/subnet/gateway
and enumeration shows **no** container (including foreign containers) is
attached. A divergent/foreign network or any list/inspect error is reported
explicitly, left untouched, and makes uninstall exit non-zero; it is never
removed or adopted by name guessing and no `--force` network removal is used.
Images are never removed automatically and no prune/reset is used. When an
image is no longer needed, remove it by exact reference printed by the script:

```bash
podman rmi localhost/podman-rspamd:4.3.5-r04
podman rmi localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02
# Official shared images only if nothing else on the host uses them.
```

## 8. Troubleshooting

| Symptom | Checks and resolution |
| --- | --- |
| `install.sh`: port already in use | `ss -H -ltn 'sport = :11332 or sport = :11333 or sport = :11334'`. Stop the conflicting process or keep this stack running (reinstall is then treated as an update). |
| R06 network preflight refused (divergent project network, subnet overlap, host route overlap, inspect/list/ip error) | Do not delete or force-remove the conflicting/foreign resource. Inspect `podman network inspect podman-rspamd-net podman-rspamd-redis-net`, `podman network ls -q`, `ip -4 route show table all`; an existing project network must match labels/bridge/internal/subnet/gateway exactly (Quadlet does not update existing networks). Resolve divergences manually with operator approval; no image/state/secret/Quadlet was changed by the refused command. |
| `uninstall.sh` exits non-zero with network refusal/error | An owned-looking project network could not be proven (wrong labels/config) or still has an attached container (possibly foreign), or network list/inspect failed. Nothing unsafe was removed; inspect the reported network/containers and clean up only proven resources manually. |
| `Podman rootless=true is required` | Run as a normal user with rootless Podman configured; do not use `sudo`. |
| `systemd --user is not reachable` / unit not generated | Ensure `dbus-user-session`, linger (`loginctl enable-linger "$USER"`), then `systemctl --user daemon-reload` and check `journalctl --user`. On WSL, `systemd=true` must be enabled in `/etc/wsl.conf`. |
| `podman-rspamd image verified ... != lock` | The local image differs from `images/rspamd/image.lock`. Rebuild with the locked Containerfile/toolchain or import the approved archive. Never edit the lock casually. |
| `Digest-pinned reference ... does not resolve` after import | The archive was probably exported without `--uncompressed` (gzip layers rewrote the manifest). Re-export with `scripts/export-image.sh` and re-import; verify with `oci-archive-check.py`. |
| Controller `/ready` returns 401 or 429 | 401: wrong password or unreadable config. Check that `~/podman-rspamd/secrets/controller-password` matches the Podman secret (`install.sh` preserves secrets) and that `local.d` is readable (`0755` dirs / `0644` files). 429: too many failed attempts triggered throttling; wait and retry with the correct password. |
| `/ready` returns 200 during Redis outage or wrong dynconf/history behavior | `/ready` indicates only controller readiness; it does not check Redis. Monitor `podman-rspamd-redis` health/logs and Redis memory separately; Redis writes/cache refresh fail until reconnection. After rollback to `deployment`, Redis dynconf/history keys are preserved physically but not applied by the local file backend. |
| Invalid/unreadable/absent `INSTALL_PROFILE` or marker/Quadlet/config mismatch | Scripts refuse before stopping/removing/changing anything and print non-destructive repair guidance. Stop the stack, inspect the Quadlet mount (`/var/lib/rspamd` tmpfs => stateless; named volume `podman-rspamd-rspamd-data` => deployment/lab) and `local.d` files (`dynconf.conf`/`history_redis.conf`/`worker-hs_helper.inc` => stateless), fix permissions or restore from a verified backup, then run `install.sh` with an explicit profile after verifying volumes. Never delete volumes to fix metadata. |
| Backup validation refused (old R05 incomplete, manifest/coverage/metadata/marker/corruption) | Do not edit checksums. Recreate the backup with R05.1 from the source stack, or recover with matching R05 tooling after manual verification. R04.1 legacy backups (no profile metadata, both volume archives) remain accepted explicitly. Keep in mind SHA-256 is not a signature/authenticity proof. |
| `rspamadm configtest`: permission denied under `/etc/rspamd/local.d` | The bind-mounted config directory is not traversable by uid 11333. Restore modes `0755` for `config` directories and `0644` for files (see backup/restore notes). |
| Rspamd `/ping` OK but scans have no DNS/RBL symbols | Check Unbound health and UDP/TCP 53 egress. Test from the host namespace: `podman unshare --rootless-netns python3 tests/rbl_dns_checks.py`. If public DNS/RBL test points are blocked by the access provider, `*_BLOCKED` results can occur; production may need dedicated DNS/RBL arrangements. |
| `DNSWL_BLOCKED`/`URIBL_BLOCKED`/open-resolver answers | A public forwarder is in use somewhere. This project's Unbound has no `forward-zone`; verify the running image matches the lock and that Rspamd `dns.nameserver` is `10.222.0.2:5335` via `tests/sanitized_config.py`. |
| Redis `NOAUTH` / Rspamd cannot use Bayes | The Redis server/client secrets are missing or mismatched. Recreate secrets in a clean sequence: stop, remove the three Podman secrets and password files if intentionally rotating, run `install.sh`, `start.sh`. |
| Redis logs `vm.overcommit_memory` warning | Host kernel setting; the project does not change global sysctls. Evaluate `vm.overcommit_memory=1` on a VM deployment according to your platform policy. |
| Milter port refuses HTTP / returns no HTTP | Expected: `11332` is Milter-only. Use `11333 /checkv2` for HTTP scans and `11334` for the controller. |
| Tests fail pulling images | Pulling the pinned official base/Redis requires network access to `docker.io`; ensure egress/proxy settings for rootless Podman. |
| `tests/isolated_e2e.sh` cannot find storage/tmp | `TMPDIR`/`HOME` must be on a native Linux filesystem with enough space (~2 GB for images/archives). |

## 9. Platform notes and limitations

- **WSL2:** works when systemd is enabled, but WSL may stop the distribution
  after idle periods; it is not a 24x7 production platform. The Quadlets use
  `[Quadlet] DefaultDependencies=false` so they do not depend on the WSL-only
  network-online behaviour; production VMs should be validated for boot
  start-up separately.
- **No TLS by default:** Milter, HTTP and controller endpoints are plaintext on
  loopback/private bridge. See [SECURITY_MODEL.md](SECURITY_MODEL.md) before
  exposing anything beyond the host.
- **Rspamd online maps:** the official image may download reputation maps over
  HTTPS; ensure egress policy and privacy review for your environment.
- **Resource sizing:** see `examples/quadlet-dropin/10-resource-limits.conf` for
  an optional drop-in with illustrative limits; size according to measured
  mail volume.
- **Stateless profile:** `/var/lib/rspamd` tmpfs (64 MiB) is lost on container
  recreation; only Redis state (Bayes, dynconf, history, Hyperscan cache)
  persists. Readiness does not include Redis; during a Redis outage scans use
  cached dynconf values while Redis writes/cache refresh fail. Rollback to
  `deployment` keeps keys in Redis physically but does not apply Redis
  dynconf/history to the local file backend. `subject_privacy=false` is the
  default for history Redis, DKIM is not configured, and the single Redis
  instance/capacity is a SPOF/memory-sizing consideration; no high availability
  or production certification is claimed. The stateless profile is part of
  R05.1 (explicit opt-in) and does not change the default `deployment` profile
  or images.
