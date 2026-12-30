# Security model

## 1. Assets and trust boundaries

| Asset | Protection |
| --- | --- |
| Controller password and Redis password | Generated locally with 192 bits of randomness (`secrets.token_hex(24)`), stored `0600` in `~/podman-rspamd/secrets`, delivered as Podman secrets (`0444` mount), never in repository/logs |
| Controller password hash | Generated inside the pinned podman-rspamd image via `rspamadm pw` (default `catena`, `$2$...`; PBKDF2-blake2b `$1$...` is optional upstream); password passed by environment only; mounted via Podman secret; config include uses `try=false` |
| Bayes/history data and Redis AOF/RDB | Named volumes on native Linux filesystem; Redis authentication required; ports never published |
| Image integrity | Digest-pinned images, lock verification of digest/Image ID/size/Created/labels/recipe/rootfs, static OCI archive validation, `Pull=never` |
| Configuration | Versioned templates; bind mounts read-only; Unbound config locked into the image |
| Backups | `scripts/backup.sh` creates `0700` directory and `0600` files; must be stored encrypted/access-controlled because they contain secrets and message metadata |

Trust boundaries:

1. **Host user session (`systemd --user`)** — rootless Podman runs inside the
   user namespace; container root maps to the unprivileged host user. Root on
   the host/VM is outside this boundary.
2. **Private bridge network `10.222.0.0/24`** - Unbound and Rspamd attach
   (Rspamd also for default route/egress); Unbound is reachable only here, not
   from the host.
3. **Internal bridge network `podman-rspamd-redis-net`
   (`10.222.1.0/24`, `Internal=true`, R06)** - only Rspamd (`10.222.1.3`) and
   Redis (`10.222.1.2`) attach; Redis has no external default route/NAT and
   is reachable only here (not from the original network or host). This blocks
   direct external routing from the Redis network, but is not absolute
   isolation against a privileged host, Podman socket/rootless user,
   authorized workloads on the internal network, or Rspamd acting as a proxy.
4. **Loopback published ports `127.0.0.1:11332-11334`** - reachable by any local
   process/user on the host; loopback is not a multi-tenant security boundary.
5. **External DNS/Internet** - Unbound recursion and RBL queries exit through
   Podman NAT from the original network; responses are validated by DNSSEC
   where signed.

## 2. Controls implemented

- **Rootless only:** scripts refuse `uid 0`; `require_rootless_podman` checks
  `rootless=true` and systemd cgroup v2 with the memory controller.
- **No privileged containers:** `Privileged=false` verified; no `--privileged`,
  no `--cap-add`, no host network, no host devices.
- **Capabilities:** Rspamd and Unbound use `DropCapability=ALL`; runtime
  `CapEff`/`CapBnd` for PID 1 are `0000000000000000` (verified in isolated
  tests). Redis is hardened with `NoNewPrivileges=true`; its official entrypoint
  drops to user `redis` (UID 999).
- **Read-only filesystems and secrets:** Unbound rootfs is read-only; Rspamd
  config and healthcheck scripts are read-only bind mounts; secrets are mounted
  read-only. `allow_file_and_shm_inputs = false` on all Rspamd TCP workers to
  prevent reading arbitrary container files on behalf of clients.
- **Controller authentication:** upstream default password (`q1`) is never
  loaded; `worker-controller.inc` includes the generated secret with `try=false`
  and sets `secure_ip = "192.0.2.1"` so loopback requests require the password.
  `/ping` is intentionally unauthenticated; `/ready`, `/stat` and learn endpoints
  require the password (verified 401 without/wrong password, 200 with correct
  password).
- **Network exposure:** only Rspamd workers are published, on `127.0.0.1`;
  Redis (`6379`) and Unbound (`5335`) have no published ports (verified).
  Unbound access-control allows only `10.222.0.0/24` and refuses the rest.
  **R06:** Redis is attached exclusively to the internal bridge
  `podman-rspamd-redis-net` (`Internal=true`, `10.222.1.0/24`); direct external
  IPv4 TCP from Redis fails with route unreachable while positive controls from
  Rspamd/host succeed; Redis has no IPv4/IPv6 default route; Rspamd stays
  dual-homed with original network first for egress/default route and Rspamd
  resolves the Redis alias to `10.222.1.2`. Install/start preflight fails closed
  on same-name divergent/project foreign networks, subnet overlap with other
  Podman networks or host IPv4 routes, and inspection errors; uninstall removes
  each network only after identity/config and no-attached-container proof.
- **Redis authentication:** `requirepass` from Podman secret as first config
  file, `protected-mode yes`, bound only on the private network; no-auth and
  wrong-password requests are refused during tests.
- **Supply chain:** all executable image references are `@sha256:` digests with
  `Pull=never`; OCI archives are accepted only with byte-identical manifests and
  uncompressed layers; compressed archives are rejected fail-closed.
- **Secret-free tree:** public-tree audit checks for password hashes, tokens,
  private keys, internal identifiers and binary artifacts; CI proposal runs
  static checks only with read-only permissions.

## 3. Residual risks and operator responsibilities

| Risk | Mitigation / responsibility |
| --- | --- |
| Local users can reach loopback ports | Run on a single-user host or isolate with host firewall/netns; do not expose beyond loopback without TLS/reverse proxy and access control |
| No TLS on Milter/HTTP/controller | Use loopback or private tunnel/reverse proxy with authentication for remote access |
| Controller password stored on host (`0600`) | Protect user account/home directory; rotate credentials if exposed; use full-disk encryption where appropriate |
| Backups contain secrets and metadata | Encrypt at rest, restrict access, delete obsolete backups securely. R05.1 covers `BACKUP_INFO.txt` and the profile marker with `MANIFEST.sha256` and validates strictly before restore, but SHA-256 is not a signature/MAC or authenticity proof against deliberate tampering with both backup and manifest |
| Upstream vulnerabilities (Rspamd, Redis, Unbound, Debian, Podman) | Track advisories; perform reviewed image updates with new locks and regression tests |
| Third-party DNS/RBL policies and availability | Unbound recurses directly (no public forwarders); public RBL free tiers may change; production may need dedicated DNS/egress policy and list subscriptions |
| Logs contain recipient/domain metadata | Configure log retention/privacy per policy; Unbound query/reply logging is enabled in the image for observability and should be reviewed for production privacy |
| WSL not 24x7 | Use Debian VM for production; validate boot/autostart/network-online in that VM |
| Redis license | Redis 8.x tri-license (AGPLv3/RSALv2/SSPLv1); confirm compliance before use |
| Stateless: `/var/lib/rspamd` 64 MiB tmpfs | RRD/statistics and `.map`/local caches reset on container recreation and large maps/local state can exhaust 64 MiB; no secrets/DKIM keys may be placed there; keep DKIM keys in Podman secrets/persistent store if added (DKIM is not configured by default) |
| Stateless: shared Redis or memory pressure | `podman-rspamd-redis` is a single instance/SPOF with no automatic `maxmemory`/eviction tuning; use a dedicated Redis instance, monitor memory/capacity and do not evict Bayes/dynconf/history keys; review before sharing; no HA claim |
| Stateless: Redis outage | `/ready` and liveness remain HTTP 200/healthy (controller-only); Rspamd uses last cached dynconf state and scans continue, while Redis writes/cache refresh fail until recovery (validated). Do not treat `/ready` as dependency health; monitor Redis health/memory/logs (learning, Dynconf and history are impacted) |
| Stateless: history privacy | `history_redis` defaults to `subject_privacy=false` with `expire=432000` (5 days)/`nrows=200`; subjects can be retained in Redis. R05.1 keeps this homologated default unchanged (evaluated/documented, no silent behavior change); review privacy/retention and set `subject_privacy=true` in a reviewed fork if required, then re-run configtest/history tests; apply Redis access controls/private network |
| Stateless: rollback misunderstanding | Rollback to `deployment` keeps Redis keys physically, but the deployment local file backend does not apply Redis dynconf overrides/history/Hyperscan cache; not automatic migration/functional restore. Export/apply overrides explicitly if needed |
| Profile marker/file tampering or corruption | R05.1 validates `INSTALL_PROFILE` strictly and refuses invalid/unreadable/mismatched states before stop/remove/change; a proven legacy R04.1 layout without marker is accepted explicitly. `install.sh` commits the marker atomically and rolls back file/unit changes on failure; `uninstall.sh` validates before removal and preserves legacy volumes. A local attacker who can write the user's home can still alter marker/config; protect the user/HOME |
| Backup metadata manipulation/old R05 backups | R05.1 manifest covers `BACKUP_INFO.txt` and the archive carries/validates the marker; restore validates profile/volume inventory/marker/config before creating state/volumes and refuses incomplete R05 backups. Keep manifest and backup together in trusted storage; SHA-256 is not a signature |
| R05.1/R06 revision scope | R05.1 and R06 are homologated repository revisions; R06 adds network isolation on top of R05.1. Validation results are laboratory/disposable-user evidence, not high-availability or production certification. Publication of images, OCI archives, packages or releases remains a manual operator decision |
| R06 Redis network isolation limits | `Internal=true` removes external routing/NAT from Redis but is not absolute isolation: privileged host/root, rootless user/Podman socket, authorized workloads on the internal network, or Rspamd acting as a proxy/forwarder can still move traffic. Project networks are IPv4-only (`ipv6_enabled=false`, link-local IPv6 only). Verify `10.222.1.0/24` against production host/VPN routes before deployment; the lab-free subnet is not assumed production-free. R06 is preventive hardening with no CVE claim and changes no image/lock/auth/backup format |

## 3.1 Controller secret alternatives evaluated in R05 (A2)

Three implementations were tested against the pinned Rspamd 4.3.5 and Podman
5.4.2 with synthetic secrets (special characters included), checking `/ready`
and `/stat` without/wrong/`q1`/correct password, missing/invalid outputs,
restart/recreate, rotation and exposure with boolean marker checks (values never
logged):

| Variant | Mechanism | Functional result | Exposure / security observations | Decision |
| --- | --- | --- | --- | --- |
| **M0** (baseline) | Podman secret file with UCL fragment `password = "<precomputed hash>";` + `.include(try=false)` | PASS; auth 401/200, recreate and rotation (`secret create --replace` + recreate) PASS; configtest PASS | Secret file contains only salted KDF hash (`$2$...`, 0444); no raw password in container env, argv, logs or secret file; rootless owner/host root can read Podman secret store by design | **RETAINED** (adopted) |
| M1 | `Secret=...,type=env,target=RSPAMD_PASSWORD` + Lupa `env.PASSWORD \| mandatory(...) \| pbkdf` | PASS; auth 401/200, recreate/rotation PASS; missing/empty env fails closed; `rspamadm configtest` in container gets Podman-injected secret env | Raw password stored in Podman secret and injected into environment; Rspamd clears/overwrites PID 1 environment after load (observed), but `podman exec` re-injects `RSPAMD_PASSWORD` into every exec process (observed), exposing plaintext to `/proc/<pid>/environ` during exec/startup; new hash/salt per load | Not adopted |
| M2 (investigated first) | Podman secret file with Lua table `return { PASSWORD = "..." }` + `--lua-env /run/secrets/...` + same Lupa template | PASS; auth 401/200, recreate/rotation PASS; missing file, invalid syntax, non-table return, missing key, empty value and missing `--lua-env` fail closed; matches 401/200 with special characters (safe Lua escaping) | Secret file contains password material in Lua source (0444, readable by container processes and rootless owner), not in env/argv/logs; executes secret file as Lua code (`luaL_loadfile`/`lua_pcall`); requires `Exec=/usr/bin/rspamd -f --lua-env /run/secrets/...` override and `rspamadm --lua-env=PATH` (`=` form required by rspamadm parser; without flag configtest fails closed); numeric `PASSWORD` is coerced/read as stdin passphrase by upstream `pbkdf` (configtest still `syntax OK`, daemon logs unencrypted-password warning) — extra type validation would be required | Not adopted |

Upstream Lupa `mandatory` only rejects nil/empty and `pbkdf` defaults to
`catena` (`$2$`, complex 10) although the documentation calls it PBKDF2;
explicit `rspamadm pw --type pbkdf2` yields `$1$`. Applying the `pbkdf` filter to
the Redis client password would be wrong (Redis server needs the original
credential); Redis keeps its baseline UCL secret (`requirepass` / client
`password`) unchanged.

**Decision (A2): `RETAINED` M0.** M1/M2 work functionally, but both store the
raw password in the Podman secret store (M2 as plaintext-equivalent Lua source
readable in-container; M1 in environment and `podman exec`) while M0 stores only
a salted hash, which is strictly better at rest for a single-use controller
password. M2 additionally adds a Lua code-execution surface and CLI/admin
caveats without a proportional operational gain; M0 already has tested rotation
and needs no image/entrypoint/wrapper change. Upstream Lupa remains a documented
option for future evaluations, not enabled in production templates.

## 4. Validation evidence (isolated battery and R05 real Quadlet flow)

`tests/isolated_e2e.sh` verifies, using disposable isolated resources and
synthetic data only:

- rootless mode, container UIDs (`11333`, `100`), Redis process user;
- `privileged=false`, `CapAdd=[]`, `CapEff/CapBnd=0` for Rspamd/Unbound,
  read-only Unbound rootfs, `no-new-privileges`, private network attachment;
- loopback-only published ports and absent Redis/Unbound host ports;
- Redis auth success/failure paths; controller `/ping`, `/ready` (401/401/200)
  and `/stat` auth;
- DNSSEC valid/bogus and RBL test points through Unbound;
- Milter/HTTP/GTUBE behaviour, persistence and backup/restore with restored
  `0600` secret mode;
- OCI export/import identity preservation, compressed-archive rejection and
  refusal to write archives inside the project tree;
- default Podman storage/containers/volumes/secrets/networks/routes unchanged.

R05.1 stateless additions (`tests/stateless_e2e.sh`, real Quadlet/systemd user
in a disposable user): stateless tmpfs ownership/mode
(`11333:11333 0750`) and no `rspamd-data` volume, M0 auth/rotation, Redis
dynconf/history/Hyperscan keys and warm `GETEX` cache use, Rspamd and Redis
recreation persistence, Redis outage/readiness limitation, backup/restore and
rollback to `deployment` preserving Redis data, and the M0/M1/M2 comparison in
section 3.1. These are laboratory/disposable-user validation results, not a
high-availability or production certification.

R05.1 security corrections (isolated stub suites plus real disposable-user
E2E): C1 `tests/stateless_e2e.sh` runs a fail-closed preflight covering user/
HOME/systemd/storage coherence, containers, volumes, secrets, networks/subnet,
Quadlets, units, state dir and ports, aborts before image import/install with no
destructive call on any collision/inspection error, and cleans only resources
proven created by the execution (execution token/lock + recorded IDs/labels/
hashes). C2 `INSTALL_PROFILE` is strictly validated; invalid/unreadable/
divergent/ambiguous states are refused before stop/remove/change with repair
guidance, proven R04.1 legacy state without marker remains accepted as
deployment, profile changes require stopped stack with containers removed,
marker commit is atomic after validation and install failure rolls back file/
unit changes without touching volumes. C3 backup/restore metadata and marker
are covered by the manifest, strict validation (manifest/checksum/coverage,
metadata/profile/volume inventory, archive marker/config) happens before state
or volume creation, explicit R04.1 legacy compatibility is preserved, old
incomplete R05 backups are refused, and SHA-256 is documented as integrity/
consistency (not signature/authenticity) protection. Lupa/M1/M2 remain not
adopted; M0 retained.
