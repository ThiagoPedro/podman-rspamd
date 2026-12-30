# Configuration reference

## Ports and protocols

| Port | Component | Bind address (default) | Protocol / purpose |
| --- | --- | --- | --- |
| 11332 | `podman-rspamd-rspamd` (proxy worker) | `127.0.0.1` only | Milter v6 for MTA integration (plain HTTP is refused) |
| 11333 | `podman-rspamd-rspamd` (normal worker) | `127.0.0.1` only | HTTP scan API (`/checkv2`) |
| 11334 | `podman-rspamd-rspamd` (controller worker) | `127.0.0.1` only | HTTP controller/UI/API; `/ping` unauthenticated, `/ready`/`/stat`/learn endpoints authenticated |
| 6379 | `podman-rspamd-redis` | internal network `podman-rspamd-redis-net` (`10.222.1.2`, `Internal=true`) only | Redis protocol with `requirepass`; never published on the host; no external default route (R06) |
| 5335 | `podman-rspamd-unbound` | private network `10.222.0.2` only | DNS over TCP/UDP, recursive + DNSSEC; never published on the host |

Outbound: Unbound reaches Internet root/authoritative DNS servers on UDP/TCP 53
through Podman NAT; the Rspamd image pull/map downloads also use outbound HTTPS
when the deployment enables online maps. Inbound traffic from outside the host
is not accepted by the default Quadlets.

The isolated test suite uses loopback ports `28132-28134` instead of
`11332-11334` and its own isolated Podman storage/network. The real Quadlet
stateless test (`tests/stateless_e2e.sh`) uses the default ports `11332-11334`
and requires a disposable test user (`PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1`).

## Configuration profiles

`scripts/install.sh` selects the profile with `PODMAN_RSPAMD_PROFILE`
(`deployment` default, `lab` tests only, or `stateless` opt-in). If the
variable is omitted and `~/podman-rspamd/INSTALL_PROFILE` exists (update or
restore), that recorded profile is reused after strict validation
(`deployment|lab|stateless` only); invalid/unreadable markers or
marker/Quadlet/config mismatches are refused before changes, while a proven
legacy R04.1 layout without a marker is accepted explicitly as `deployment`.
Switching profiles requires the stack stopped and containers removed
(`stop.sh` then `uninstall.sh` without `--purge`, preserving volumes/state) and
an explicit `PODMAN_RSPAMD_PROFILE`; `install.sh` validates the resulting state
and commits the marker atomically (rolling back file/unit changes on failure,
never touching volumes). It copies `config/rspamd/base/` plus the selected
profile (`*.conf` and `*.inc`) into `~/podman-rspamd/config/rspamd/local.d/`,
replacing any previous `*.inc`/`*.conf` files in that directory (including
restored/custom edits), and records the profile marker.

| Profile | Files | Intended use |
| --- | --- | --- |
| `base/` (always) | `options.inc`, `redis.conf`, `worker-controller.inc`, `worker-normal.inc`, `worker-proxy.inc` | Shared baseline for any profile |
| `deployment/` | `classifier-bayes.conf`, `greylist.conf` | Default installation; persistent `rspamd-data` volume |
| `lab/` | `classifier-bayes.conf`, `greylist.conf` | Tests and disposable labs only; never use in production |
| `stateless/` | `classifier-bayes.conf`, `greylist.conf`, `dynconf.conf`, `history_redis.conf`, `worker-hs_helper.inc` | Opt-in deployment variant with ephemeral tmpfs `/var/lib/rspamd` and Redis-backed dynconf/history/Hyperscan cache; same thresholds as `deployment` |

Key values:

- **DNS:** Rspamd scoring DNS uses only `10.222.0.2:5335` (internal Unbound).
  `timeout=2s`, `retransmits=3`, `sockets=8`.
- **`task_timeout = 15s`:** covers the 14 s theoretical worst-case symbol cache
  timeout and removes the Rspamd 4.3.5 `configtest` warning. Recalibrate against
  your MTA's timeouts if you change symbol sets.
- **Controller security:** `worker-controller.inc` includes the secret
  `podman-rspamd-controller-auth` with `try=false`, sets `secure_ip = "192.0.2.1"`
  (so loopback requests still need the password) and
  `allow_file_and_shm_inputs = false`.
- **Redis client:** `redis.conf` points to `podman-rspamd-redis:6379` and
  includes `podman-rspamd-redis-client-auth` with `try=false`. R06 keeps this
  name unchanged: Rspamd resolves the alias on the internal network
  `podman-rspamd-redis-net` to `10.222.1.2`; no Redis IP is hard-coded in
  Rspamd configuration. Rspamd's DNS still points to Unbound `10.222.0.2:5335`
  on the original network `10.222.0.0/24`.
- **Bayes:** `deployment/classifier-bayes.conf` uses `backend = "redis"`,
  `min_learns = 200`, `min_tokens = 11`, `new_schema = true`. The `lab/` file
  lowers `min_learns` to `1` for synthetic tests.
- **Greylisting:** all profiles ship `enabled = false`; `deployment` documents
  how to review and enable it. Greylisting is an MTA-level policy decision.
- **Stateless dynconf:** `dynconf.conf` sets `enabled = true`,
  `backend = "redis"`, `key = "rspamd_dynconf"`, `policy = "interval"`,
  `interval = 10s`, `ttl = 10s`, `jitter = 0.2`; servers/password are inherited
  from the global `redis` section. Controller `/plugins/dynconf/set|reset|dump`
  (and legacy `/saveactions`, `/savesymbols`) require the controller password
  (`enable_password` falls back to `password`; upstream warns if unset) and
  persist overrides in the Redis hash `rspamd_dynconf` (`v` and `m:<module>`
  fields). Precedence remains `override.d` > dynamic > `local.d`.
- **Stateless history:** `history_redis.conf` sets
  `key_prefix = "podman_rspamd_history{{COMPRESS}}"`, `expire = 432000`
  (5-day TTL), `nrows = 200`, `compress = true`, `subject_privacy = false`;
  Redis servers/password inherit from global `redis`. Keys are zstd-compressed
  Redis lists; validated via Milter/proxy scans (`podman_rspamd_history_zst`).
  `subject_privacy = false` means message subjects can be retained in Redis;
  review privacy/retention requirements and set `subject_privacy = true` in
  your templates if subjects must not be stored. History is populated via the
  proxy/Milter path and survives Rspamd/Redis recreation; during a Redis outage
  history writes fail while `/ready` can still return 200 (controller-only).
- **Stateless Hyperscan cache:** `worker-hs_helper.inc` sets
  `cache_backend = "redis"` and `redis { prefix="podman_rspamd_zhs";
  ttl=2592000; refresh_ttl=true; compression=true; }` (no servers duplicated;
  global Redis auth inherited by upstream fallback). Keys are
  `podman_rspamd_zhs:<platform_id>:<hash>`; warm start loads via `GETEX`.
- **Readiness and rollback limits:** `/ready` reflects the controller worker,
  not Redis availability; monitor Redis health/memory separately. Rollback from
  `stateless` to `deployment` keeps Redis keys physically but the deployment
  local file backend does not apply Redis dynconf overrides/history/Hyperscan
  cache; it is not automatic migration/functional restore. The 64 MiB tmpfs
  limits local state; DKIM is not configured; no high-availability/production
  claim is made.
- **Controller secret decision (R05 A2, retained in R05.1):** baseline `M0` (Podman secret UCL
  fragment with precomputed `rspamadm pw` hash, `try=false` include) is
  retained. Lupa `mandatory`/`pbkdf`, `M1` env secret and `M2` Lua table +
  `--lua-env` were tested and rejected for production because raw-password
  secrets weaken at-rest protection; see [SECURITY_MODEL.md](SECURITY_MODEL.md).
  `rspamadm pw` default (and Lupa `pbkdf`) uses Catena `$2$`; PBKDF2-blake2b
  `$1$` is available with `--type pbkdf2`. Never apply `pbkdf` to the Redis
  connection password.
- **R06 network isolation:** Redis joins only
  `podman-rspamd-redis-net` (`Internal=true`, `10.222.1.0/24`, Redis
  `10.222.1.2`); Rspamd joins `podman-rspamd-net` (`10.222.0.4`) and the
  internal network (`10.222.1.3`); Unbound stays only on `podman-rspamd-net`
  (`10.222.0.2`). Static IPs are set per network in Quadlet
  (`Network=...network:ip=...`) because Podman 5.4.2 rejects global `IP=` across
  multiple networks; network order keeps Rspamd default route via
  `10.222.0.1`. `Internal=true` is not absolute isolation; see
  [NETWORK_ISOLATION.md](NETWORK_ISOLATION.md). Images/locks, Redis auth and
  backup format are unchanged.
- **Unbound:** `config/unbound/unbound.conf` is locked into the image
  (recursive, DNSSEC validator, access-control only `10.222.0.0/24`). It cannot
  be changed at runtime through the Quadlet; any change requires a reviewed
  image rebuild/relock.

### Customizing configuration

`scripts/install.sh` overwrites `~/podman-rspamd/config/rspamd/local.d/` and
`~/podman-rspamd/config/healthchecks/` on every run. To keep custom Rspamd
configuration across reinstalls, add it to
`config/rspamd/deployment/` in a fork (or manage the state directory
independently and stop rerunning `install.sh`). Validate changes before
restarting:

```bash
podman exec podman-rspamd-rspamd rspamadm configtest
python3 tests/sanitized_config.py        # allow-listed fields, passwords redacted
```

Never run or publish raw `rspamadm configdump` output: it exposes the Redis
password.

## Script environment variables

| Variable | Default | Used by | Purpose |
| --- | --- | --- | --- |
| `PODMAN_RSPAMD_PROFILE` | `deployment` | `install.sh` | Selects `deployment`, `lab` or `stateless`; changing an existing profile requires stack stopped and containers removed |
| `PODMAN_RSPAMD_DIST_DIR` | `~/podman-rspamd-dist` | `export-image.sh`, `import-image.sh` | External directory for OCI archives (must stay outside the repository) |
| `PODMAN_RSPAMD_BACKUP_DIR` | `~/podman-rspamd-backups` | `backup.sh` | Default parent for timestamped backups |
| `FORCE_REBUILD_RSPAMD` | `0` | `ensure-image.sh --image rspamd` | Rebuild even if the locked digest reference exists |
| `FORCE_REBUILD_UNBOUND` | `0` | `ensure-image.sh --image unbound` | Rebuild even if the locked digest reference exists |
| `UNBOUND_ALLOW_NEW_DIGEST` | `0` | `build-unbound-image.sh` | Only for a reviewed relock; allows a non-matching rebuilt digest to pass the build script check (verification against the old lock still fails until the lock/Quadlet are updated in a new revision) |
| `PODMAN_RSPAMD_HOME` | `~/podman-rspamd` | scripts | State directory. `install.sh` requires the default because Quadlets mount `%h/podman-rspamd`; tests/backup/restore use temporary overrides |
| `PODMAN_RSPAMD_QUADLET_DIR` | `~/.config/containers/systemd` | `install.sh`, `uninstall.sh` | Quadlet destination directory |
| `PODMAN_RSPAMD_PODMAN` | `podman` | scripts | Optional Podman command prefix with global options (used by tests for isolated storage, e.g. `"podman --root DIR/storage --runroot DIR/run --storage-driver overlay"`) |

### Test/probe environment variables

| Variable | Default | Used by | Purpose |
| --- | --- | --- | --- |
| `UNBOUND_OCI_ARCHIVE` | — | `tests/isolated_e2e.sh`, `tests/deployment_profile_e2e.sh`, `make test-isolated`, `make test-deployment` | Path to the external Unbound OCI archive (alternative to `--unbound-archive`); standardized filename `unbound_1.26.3-deb13u1-r02_oci.tar` (not published; see `docs/OCI_DISTRIBUTION.md`) |
| `RSPAMD_OCI_ARCHIVE` | — | `tests/deployment_profile_e2e.sh`, `tests/standalone_smoke.sh` | Optional path to a locked `podman-rspamd` OCI archive (imported into isolated storage instead of building) |
| `PODMAN_CMD` | `podman` | `tests/redis_probe.sh`, `tests/sanitized_config.py` | Podman command prefix (may include isolated storage flags) |
| `REDIS_CONTAINER` | `podman-rspamd-redis` | `tests/redis_probe.sh` | Target Redis container name |
| `PODMAN_RSPAMD_CONTAINER` | `podman-rspamd-rspamd` | `tests/sanitized_config.py` | Target Rspamd container name |
| `PODMAN_RSPAMD_CONTROLLER_URL` | `http://127.0.0.1:11334` | `http_checks.py`, `rspamd-readiness.py` | Controller base URL (tests use `:28134`) |
| `PODMAN_RSPAMD_NORMAL_URL` | `http://127.0.0.1:11333` | `http_checks.py` | Normal worker base URL (tests use `:28133`) |
| `PODMAN_RSPAMD_MILTER_HOST` / `PODMAN_RSPAMD_MILTER_PORT` | `127.0.0.1` / `11332` | `http_checks.py`, `milter_probe.py` | Milter endpoint (tests use port `28132`) |
| `PODMAN_RSPAMD_CONTROLLER_PW_FILE` | `~/podman-rspamd/secrets/controller-password` | `http_checks.py`, `rspamd-readiness.py` | Controller password file (0600); value is never printed or passed in argv |
| `PODMAN_RSPAMD_DNS_SERVER` / `PODMAN_RSPAMD_DNS_PORT` | `10.222.0.2` / `5335` | `dns-probe.py`, `rbl_dns_checks.py` | DNS resolver queried from the rootless network namespace |
| `R06_EGRESS_TARGET_IP` / `R06_EGRESS_TARGET_PORT` | `1.1.1.1` / `443` | `tests/redis_isolation_probe.sh` | Neutral authorized IPv4 TCP reachability control: must succeed from host/Rspamd (positive control) and fail by unreachable route from Redis; not a spam/abuse service |

## Secrets and rotation

Generated at install time (never in the repository):

```text
~/podman-rspamd/secrets/                 0700
├── controller-password                  0600  (48 hex chars from Python secrets.token_hex(24))
└── redis-password                       0600  (48 hex chars)
```

Podman secrets created from these files:

| Secret | Content | Consumed by |
| --- | --- | --- |
| `podman-rspamd-controller-auth` | `password = "<PBKDF2 hash>";` (hash generated by `rspamadm pw` inside the pinned podman-rspamd image; password passed by environment only) | Rspamd `worker-controller.inc` include |
| `podman-rspamd-redis-server-auth` | `requirepass <redis-password>` | Redis first configuration file |
| `podman-rspamd-redis-client-auth` | `password = "<redis-password>";` | Rspamd `redis.conf` include |

The Redis password is shared between the server and client secrets; the
controller password is independent. Existing credential files and secrets are
preserved on reinstall.

### Rotating credentials manually

1. Stop the stack: `bash scripts/stop.sh`.
2. Remove the old Podman secrets and credential files you want to rotate:
   ```bash
   podman secret rm podman-rspamd-controller-auth podman-rspamd-redis-server-auth podman-rspamd-redis-client-auth
   rm -f ~/podman-rspamd/secrets/controller-password ~/podman-rspamd/secrets/redis-password
   ```
3. Run `bash scripts/install.sh` (generates new files and secrets) then
   `bash scripts/start.sh`.
4. Existing backups made with the old credentials still restore the old
   passwords; rotate again after restoring them if needed.

## Standalone vs full stack

- **Standalone:** run only the derived image (`podman run ...`); see
  [examples/standalone/README.md](../examples/standalone/README.md). Useful as
  an image smoke test; no Redis/Unbound wiring, no deployment profile, and the
  upstream default controller password remains in effect. Never expose it
  beyond loopback.
- **Full stack (recommended):** `deployment` profile + Quadlets for Rspamd,
  Redis, Unbound, network and named volumes. Provides generated secrets,
  internal DNS, Bayes/Redis persistence and liveness/readiness checks.
