# Configuration

All files in this directory are sanitized templates: they contain no password,
password hash, token or private key. `scripts/install.sh` copies them to
`~/podman-rspamd/config/` (native Linux filesystem) and the containers mount
read-only copies from there.

## Rspamd profiles: base, deployment and lab

| Directory | Purpose | Installed by `scripts/install.sh`? |
| --- | --- | --- |
| `rspamd/base/` | Shared baseline: `options.inc` (internal Unbound DNS + `task_timeout=15s`), `worker-controller.inc`, `worker-normal.inc`, `worker-proxy.inc`, `redis.conf` | Always → `~/podman-rspamd/config/rspamd/local.d/` |
| `rspamd/deployment/` | Default deployment profile: Bayes with upstream defaults (`min_learns=200`, `min_tokens=11`, `new_schema=true`); greylisting disabled so the MTA owns that policy | Yes when `PODMAN_RSPAMD_PROFILE=deployment` (default) |
| `rspamd/lab/` | Experimental/test-only overrides: Bayes `min_learns=1` and greylist `enabled=false` | Only when `PODMAN_RSPAMD_PROFILE=lab` (tests and disposable labs; **not** for production) |

The installer removes old `local.d/*.inc` and `local.d/*.conf` copies before
copying `base/` plus the selected profile, so the runtime directory contains
exactly the base files and one profile. The isolated end-to-end test uses the
`lab` profile; the default install uses `deployment`.

### `rspamd/base/`

| File | Function |
| --- | --- |
| `options.inc` | Rspamd DNS points only to `10.222.0.2:5335` (internal recursive Unbound); `timeout=2s`, `retransmits=3`, `sockets=8`; `task_timeout = 15s` covers the theoretical 14 s worst-case symbol cache timeout and removes the Rspamd 4.3.5 configtest warning. |
| `worker-controller.inc` | Includes `podman-rspamd-controller-auth` secret with `try=false` (fail closed); `secure_ip = "192.0.2.1"` (TEST-NET-1) so loopback/port-forwarded requests still require the controller password; `static_dir="${WWWDIR}"`; `allow_file_and_shm_inputs=false`. |
| `worker-normal.inc` | `allow_file_and_shm_inputs = false` on the normal scan worker (`11333/tcp`). |
| `worker-proxy.inc` | Keeps `milter = yes` on the proxy worker (`11332/tcp`) and disables client-named file/shared-memory inputs. |
| `redis.conf` | `servers = "podman-rspamd-redis:6379"`, `timeout=1s`, includes `podman-rspamd-redis-client-auth` secret with `try=false`. |

### `rspamd/deployment/` (default)

| File | Function |
| --- | --- |
| `classifier-bayes.conf` | Redis Bayes backend with Rspamd 4.3.5 defaults: `min_learns = 200`, `min_tokens = 11`, `new_schema = true`. Review autolearn/expiry for your traffic. |
| `greylist.conf` | `enabled = false` by default: greylisting is an MTA policy. Read the comments before enabling it and test with your MTA. |

### `rspamd/lab/` (tests only)

| File | Function |
| --- | --- |
| `classifier-bayes.conf` | `backend = "redis"; min_learns = 1; min_tokens = 11;` so synthetic learn/classify tests can exercise the Bayes↔Redis path with a few synthetic messages. |
| `greylist.conf` | `enabled = false;` keeps synthetic benign scans deterministic. |

## `unbound/unbound.conf`

Preserved byte-identical from the homologated Unbound image
(`images/unbound/image.lock`). It listens on `0.0.0.0:5335` (private network
only, never published), allows only `10.222.0.0/24` and refuses the rest, has
**no `forward-zone`/public forwarders**, recurses from Debian root hints,
validates DNSSEC (`module-config: "validator iterator"`, root trust anchor),
enables hardening options and writes nothing to disk (`chroot`, `pidfile` and
`username` empty, compatible with `--read-only`). Query/reply logging is enabled
for observability; review privacy requirements before production use.

Changing this file changes the recipe hash and is rejected against
`images/unbound/image.lock`; it requires a reviewed new image revision.

## `healthchecks/`

| Script | Where it runs | Type | Verification |
| --- | --- | --- | --- |
| `rspamd-liveness.sh` | inside `podman-rspamd-rspamd` (`/etc/podman-rspamd/rspamd-liveness.sh`, read-only) | **liveness** (Podman `HealthCmd`) | `GET /ping HTTP/1.0` on `127.0.0.1:11334`; requires `200 OK` and `pong` |
| `rspamd-readiness.py` | host (copy in `~/podman-rspamd/config/healthchecks/`) | **readiness** | reads the controller password from the local 0600 file (never printed), checks `/ping` and authenticated `GET /ready`; requires HTTP 200 `{"success":true}`; supports `--wait SECONDS` |
| `redis.sh` | inside `podman-rspamd-redis` (`/etc/podman-rspamd/redis-healthcheck.sh`) | liveness | reads `requirepass` from the mounted secret, exports `REDISCLI_AUTH` (not in argv) and requires `PONG` |
| `unbound.sh` | inside `podman-rspamd-unbound` (`/etc/podman-rspamd/unbound-healthcheck.sh`) | liveness | opens TCP connection to `127.0.0.1:5335` |

Liveness failures are handled by the container health failure action
(`HealthOnFailure=kill`) plus `Restart=on-failure`. Readiness does not kill the
container; `scripts/start.sh` waits for readiness before reporting success.

## Secrets (never stored in this tree)

`scripts/install.sh` generates `~/podman-rspamd/secrets/redis-password` and
`~/podman-rspamd/secrets/controller-password` (directory `0700`, files `0600`)
and creates three Podman secrets mounted read-only at `/run/secrets/`:

| Podman secret | Content | Consumer |
| --- | --- | --- |
| `podman-rspamd-controller-auth` | UCL `password = "<PBKDF2 hash>";` | Rspamd controller include |
| `podman-rspamd-redis-server-auth` | Redis config line `requirepass <random>` | Redis first config file |
| `podman-rspamd-redis-client-auth` | UCL `password = "<random>";` | Rspamd Redis include |

Never copy secret values, password hashes or raw `rspamadm configdump` output
into issues, logs or commits. Use `python3 tests/sanitized_config.py` (with
`PODMAN_CMD` for isolated storage if needed) for sanitized configuration
evidence.
