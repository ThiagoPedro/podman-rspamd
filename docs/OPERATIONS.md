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
3. copies `config/rspamd/base/` + selected profile and healthchecks to
   `~/podman-rspamd/config/`;
4. creates or preserves `~/podman-rspamd/secrets/` and the three Podman secrets
   (`podman-rspamd-controller-auth`, `podman-rspamd-redis-server-auth`,
   `podman-rspamd-redis-client-auth`);
5. installs the six Quadlet files to `~/.config/containers/systemd/`, runs
   `systemctl --user daemon-reload` and confirms the three container units were
   generated.

`scripts/start.sh` starts Unbound and Redis, waits for `healthy`, starts
Rspamd, waits for health and then polls authenticated `/ready` up to 60 s.

### Health model

- **Liveness:** Podman `HealthCmd` (`/ping` for Rspamd, authenticated `PING`
  for Redis, TCP connect for Unbound). On failure, `HealthOnFailure=kill` plus
  `Restart=on-failure` recreates the container.
- **Readiness:** host-side authenticated `GET /ready` on the controller with
  the password read from `~/podman-rspamd/secrets/controller-password` (never
  printed). `start.sh` requires readiness; a readiness failure does not kill
  the container.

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
`Requires=`); Rspamd reconnects when dependencies return.

## 4. Persistence

Named Podman volumes on the native Linux filesystem:

| Volume | Mount | Owner / mode | Content |
| --- | --- | --- | --- |
| `podman-rspamd-rspamd-data` | `/var/lib/rspamd` | `11333:11333` `0750` | Rspamd maps, history and state |
| `podman-rspamd-redis-data` | `/data` | `999:999` `0755` | Redis AOF/RDB (Bayes tokens, learned IDs, stats) |

Local state `~/podman-rspamd/config` (templates, healthchecks) and
`~/podman-rspamd/secrets` (generated credentials, `0700`/`0600`).

Never store runtime data on `/mnt/c` or other Windows mounts. Do not use
`podman system prune/reset`; remove resources by exact name/reference.

## 5. Backup and restore

`scripts/backup.sh` exports both named volumes with `podman volume export`,
archives `config/` and `secrets/` and writes `MANIFEST.sha256` and
`BACKUP_INFO.txt`. The backup directory is created `0700` and files `0600`
because it contains credentials.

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

# 2) Restore volumes, config and secrets (verifies MANIFEST.sha256 first)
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
  recreated from the restored `secrets/` files by `install.sh`.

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

## 7. Uninstall

```bash
# Remove units, containers, Podman secrets and network; KEEP volumes + ~/podman-rspamd
bash scripts/uninstall.sh

# Also remove named volumes and ~/podman-rspamd (credentials, config, backup drill separately)
bash scripts/uninstall.sh --purge
```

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
| `Podman rootless=true is required` | Run as a normal user with rootless Podman configured; do not use `sudo`. |
| `systemd --user is not reachable` / unit not generated | Ensure `dbus-user-session`, linger (`loginctl enable-linger "$USER"`), then `systemctl --user daemon-reload` and check `journalctl --user`. On WSL, `systemd=true` must be enabled in `/etc/wsl.conf`. |
| `podman-rspamd image verified ... != lock` | The local image differs from `images/rspamd/image.lock`. Rebuild with the locked Containerfile/toolchain or import the approved archive. Never edit the lock casually. |
| `Digest-pinned reference ... does not resolve` after import | The archive was probably exported without `--uncompressed` (gzip layers rewrote the manifest). Re-export with `scripts/export-image.sh` and re-import; verify with `oci-archive-check.py`. |
| Controller `/ready` returns 401 or 429 | 401: wrong password or unreadable config. Check that `~/podman-rspamd/secrets/controller-password` matches the Podman secret (`install.sh` preserves secrets) and that `local.d` is readable (`0755` dirs / `0644` files). 429: too many failed attempts triggered throttling; wait and retry with the correct password. |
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
