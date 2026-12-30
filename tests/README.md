# Tests

All tests use synthetic messages from `tests/fixtures/` (`.invalid` domains and
documentation IP ranges) or generate synthetic messages at runtime. No real
mail, credentials, production data or private host information is used.
Secrets are read at runtime and never printed; documented password values are
redacted by `sanitized_config.py`.

## Suites

| Command | What it validates | Resources |
| --- | --- | --- |
| `bash tests/static_checks.sh` | `bash -n`, Python compilation, Containerfile policy, internal documentation links and the public-tree audit (secrets, internal identifiers, binaries, prohibited patterns) | No Podman daemon |
| `python3 tests/check_docs.py --online` | Relative links/anchors and external HTTP(S) documentation links | Network (optional `--online`) |
| `bash tests/check_quadlets.sh` | Real Podman Quadlet generator output in a temp directory, digest pins, loopback ports, secrets, volumes, hardening, absence of prohibited options, `systemd-analyze verify` | Temp directory only |
| `bash tests/isolated_e2e.sh --unbound-archive PATH` | Full isolated end-to-end battery with the test-only `lab` profile (see below) | Dedicated isolated Podman storage/network, loopback ports `28132-28134`, external Unbound OCI archive, network egress for pulls and DNS/RBL |
| `bash tests/deployment_profile_e2e.sh --unbound-archive PATH [--rspamd-archive PATH]` | Isolated homologation of the default `deployment` profile: `min_learns=200`, greylist as documented, `rspamadm configtest`, redacted config, authentication including upstream `q1` denial, Redis, Unbound/DNSSEC/RBL, HTTP, Milter, GTUBE and readiness | Same isolated resources/ports `28132-28134`; external Unbound archive, optional Rspamd archive (otherwise isolated build), network egress |
| `bash tests/standalone_smoke.sh [--rspamd-archive PATH]` | Isolated smoke test of the documented standalone command (default rootless network + loopback `127.0.0.1:11334`, no `--network none` with `-p`), `/ping`, capabilities/network inspection and cleanup | Isolated Podman storage/runroot, loopback port `11334`, optional Rspamd archive (otherwise isolated build) |
| `PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 bash tests/stateless_e2e.sh [--rspamd-archive PATH] [--unbound-archive PATH]` | Real Quadlet + `systemd --user` E2E for the opt-in `stateless` profile and rollback to `deployment`: **fail-closed preflight** (user/HOME/systemd/storage coherence; absent containers/volumes/secrets/networks/both project subnets `10.222.0.0/24`/`10.222.1.0/24`/overlapping host routes/Quadlets/units/state/ports; inspection errors abort before image import/install with no destructive cleanup), **ownership-scoped cleanup** (execution token/lock + recorded IDs/labels/hashes), install/idempotence, tmpfs ownership/mode/no `rspamd-data` volume, auth/`q1`, configtest/sanitized config, DNSSEC/RBL 14/14, HTTP/Milter/GTUBE, Bayes thresholds, Redis dynconf/history/Hyperscan keys, warm cache, Rspamd/Redis recreation, Redis outage/recovery, M0 secret rotation, strict R05.1 backup/restore into clean state (incl. custom local.d replaced by install template while secrets/marker preserved), rollback preserving Redis data, uninstall `--purge` cleanliness | **Disposable test user ONLY** (default rootless storage, `HOME/podman-rspamd`, `systemd --user`, loopback ports `11332-11334`, networks `10.222.0.0/24` + internal `10.222.1.0/24`); locked Rspamd/Unbound archives or images and pinned Redis image |
| `bash tests/stateless_preflight_tests.sh` | **C1 negative/simulated suite (non-root, stub Podman/systemd/ss, temp HOME):** guard absent; pre-existing container, legacy volume, secret, network name/subnet overlap, Quadlet file, state directory, port; inspection failure; proof of no destructive call and fixture hash preservation; simulated partial install failure cleanup removing only owned resources and preserving unrelated files | No real Podman storage/network; temp dirs only |
| `bash tests/r06_network_tests.sh` | **R06 simulated suite (non-root, stub Podman/systemd/ip, temp HOME):** install/start fail closed on non-internal homonym, wrong subnet/labels, overlapping Podman network/subnet, overlapping host route, list/inspect/ip errors before any mutation; uninstall removes both owned networks only with identity+no-attached-container proof, refuses foreign container attached, divergent/wrong-label network, inspect/list errors (never removes foreign, explicit non-zero) | No real Podman storage/network; temp dirs only |
| `bash tests/redis_isolation_probe.sh` | **R06 read-only real stack probe:** both networks identity/config; Redis only on internal network at `10.222.1.2`, Rspamd dual-homed, Unbound original only; loopback ports only; Redis no IPv4/IPv6 default route, Rspamd default/egress retained; positive control host/Rspamd reaches authorized external TCP target while Redis fails by route unreachable; Redis external DNS fail (secondary); Rspamd resolves Redis alias; auth/no-auth/wrong-password; AOF persistence | Running deployment/lab/stateless stack; env `R06_EGRESS_TARGET_IP/PORT` default `1.1.1.1:443` |
| `bash tests/profile_backup_tests.sh` | **C2/C3 simulated suite (non-root, stub Podman/systemd, temp HOME):** invalid/truncated/empty/unreadable marker; absent marker in R05 stateless vs proven R04.1 legacy absence; divergent marker/Quadlet/config; active-stack profile switch refused; install-failure rollback restoring marker/config/Quadlets without touching volumes; legacy R04.1 idempotent update; profile switch after stack removed; R05.1 stateless/deployment/lab backup+restore; legacy R04.1 backup fixture; legacy volume preserved; old R05 incomplete backup, corrupted metadata/marker, checksum, omitted/missing/extra volume, invalid manifest and divergent profile/config refused before state/volume creation | No real Podman storage/network; temp dirs only |
| `python3 tests/stateless_checks.py MODE` | Helper for stateless tests: auth (401/401/401/200), history rows, dynconf set/reset/dump actions/scores, wait-scan-score; reads password from 0600 file, never prints it | Running `stateless` stack |

## Isolated end-to-end test (`tests/isolated_e2e.sh`)

The test uses its own Podman storage (`--root/--runroot/--storage-driver
overlay`), its own bridge networks `podman-rspamd-net` (`10.222.0.0/24`) and
internal `podman-rspamd-redis-net` (`Internal=true`, `10.222.1.0/24`; Redis
only on the internal network at `10.222.1.2`, Rspamd dual-homed at
`10.222.0.4`/`10.222.1.3`, Unbound only on the original network), its own
volumes/secrets and temporary state under `~/.cache`; loopback ports `28132`,
`28133` and `28134` avoid conflicts with a default installation (`11332-11334`).
The default Podman storage is snapshotted (containers, images, volumes, secrets,
networks, routes) before and after and must remain unchanged.

Sections and checks:

1. **Locks and isolated environment** — lock tags/digests, rootless isolated
   storage.
2. **Build derived podman-rspamd image** — pulls the official pinned Rspamd
   base, runs `scripts/build-rspamd-image.sh`, verifies the lock, and rebuilds in
   a second isolated storage to prove digest reproducibility.
3. **Image identity, Debian base, Rspamd version, OCI metadata** — Image ID,
   manifest digest, size, Created, architecture, OCI manifest type, labels
   (title/description/version/revision/source/licenses/base/recipe), manifest
   base annotations, rootfs/runtime config identical to the official base,
   Debian trixie and Rspamd 4.3.5, non-root UID 11333.
4. **Import homologated Unbound archive + pull Redis** — static OCI validation,
   identity verification against the Unbound lock, Redis 8.12.2 and Debian base
   checks.
5. **Isolated runtime** — config/secrets/network/volumes/containers, manual
   `podman healthcheck run` for all three containers (automatic healthcheck
   timers are unsupported with custom storage in Podman 5.4.2), authenticated
   readiness probe.
6. **Rootless execution, privileges and capabilities** — rootless Podman,
   container UIDs (`11333`, `unbound` 100, Redis `redis`), `CapEff/CapBnd=0` for
   Rspamd and Unbound, `privileged=false`, read-only Unbound rootfs, empty
   `CapAdd`, `no-new-privileges`, private network (not host), loopback-only
   published ports, no published Redis/Unbound ports.
7. **Configuration and configtest** — `rspamadm configtest` (`syntax OK`),
   sanitized config allows `task_timeout=15`, redacted passwords, lab profile
   `min_learns=1`, greylist off, no PBKDF2 hash in output.
8. **Redis communication** — container DNS resolution, authenticated `PING`
   (`PONG`), unauthenticated (`NOAUTH`) and wrong-password (`WRONGPASS`)
   refusals.
9. **Unbound, DNSSEC and RBL** — recursive resolution from Rspamd's private
   network, DNSSEC valid (`AD=1`) and bogus (`SERVFAIL`), `rbl_dns_checks.py`
   14/14 through Unbound.
10. **HTTP, Milter and GTUBE** — `/ping`, `/ready` (401/401/200), `/stat`,
    benign scan without `*_BLOCKED`, GTUBE reject 15.0, functional Milter
    session (benign accept, GTUBE 554 5.7.1, plain HTTP refused), Bayes learning
    and classification via Redis.
11. **Persistence and backup/restore** — synthetic Rspamd volume marker and
    Redis marker survive container removal/recreation; `scripts/backup.sh` and
    `scripts/restore.sh` (run with `PODMAN_RSPAMD_PODMAN`/`PODMAN_RSPAMD_HOME`
    pointing at the isolated storage) restore volumes, config, credentials,
    markers and Bayes state after simulated total loss.
12. **OCI export/import roundtrip and divergence probe** — archive export refused
    inside the project tree; `--uncompressed` export of Rspamd and Unbound,
    static validation, SHA-256 sidecars, import into fresh isolated storages and
    lock verification; `ensure-image.sh --isolated` accepts imported images
    without building; default `podman save` (gzip) is rejected fail-closed and
    loses the digest pin after raw `podman load`.
13. **Default environment preservation** — default Podman containers, images,
    volumes, secrets, networks and routes unchanged; no `podman-rspamd-*`
    resource leaked into default storage.

## Deployment profile and standalone tests

`tests/deployment_profile_e2e.sh` mirrors the isolated setup of the full battery
but materializes `config/rspamd/{base,deployment}` (the default install
profile) instead of `lab`. It never lowers the Bayesian thresholds: the
sanitized effective config must report `min_learns=200`, `min_tokens=11`,
`new_schema=True` and `greylist.enabled=False` (as documented in
`config/rspamd/deployment/greylist.conf`). It verifies `rspamadm configtest`
(`syntax OK`, no configuration errors), Redis authentication, Unbound
recursion/DNSSEC/RBL 14/14, HTTP `/ping`, `/ready`, `/stat`, scan and GTUBE,
Milter, and that one synthetic learn per class does not emit `BAYES_SPAM` while
the 200-sample threshold is unmet (while Redis still stores the learned Bayes
state).

`tests/standalone_smoke.sh` first confirms that Podman rejects the old
`--network none` + `-p` combination, then runs the documented standalone
command exactly (default rootless Podman network, `--cap-drop ALL`,
`--security-opt no-new-privileges`, `-p 127.0.0.1:11334:11334`) in isolated
storage and validates `/ping`, loopback-only publication, cleanup and default
storage preservation.

Both scripts use the standardized external Unbound archive filename
`unbound_1.26.3-deb13u1-r02_oci.tar` (or any path passed via
`--unbound-archive` / `UNBOUND_OCI_ARCHIVE`). That archive is currently not
published in the repository/releases; see
[docs/OCI_DISTRIBUTION.md](../docs/OCI_DISTRIBUTION.md).

## Helper probes (usable against an installed stack too)

| Command | Purpose |
| --- | --- |
| `python3 tests/http_checks.py {ping\|ready\|auth\|scan\|milter\|learn-known\|learn-fresh\|bayes-known\|bayes-limited\|all}` | HTTP controller/scan checks; environment overrides `PODMAN_RSPAMD_CONTROLLER_URL`, `PODMAN_RSPAMD_NORMAL_URL`, `PODMAN_RSPAMD_MILTER_HOST/PORT`, `PODMAN_RSPAMD_CONTROLLER_PW_FILE`. `ready`/`auth` also verify that the upstream default password `q1` gets HTTP 401 for read (`/stat`) and write (`/learnham`, `/saveactions`) endpoints; `bayes-limited` checks the deployment `min_learns=200` threshold |
| `python3 tests/milter_probe.py` | Functional Milter protocol probe (benign accept, GTUBE 554, HTTP refused) |
| `bash tests/redis_probe.sh` | Sanitized Redis probe (auth PING, Bayes key presence, key families); `PODMAN_CMD` and `REDIS_CONTAINER` overrides |
| `python3 tests/rbl_dns_checks.py` | 14 DNSSEC/RBL test-point checks; run inside the rootless network namespace (`podman unshare --rootless-netns ...`) and optionally set `PODMAN_RSPAMD_DNS_SERVER`/`PODMAN_RSPAMD_DNS_PORT` |
| `python3 tests/dns-probe.py NAME [SERVER] [PORT]` | Minimal raw DNS/DNSSEC probe |
| `python3 tests/sanitized_config.py` | Allow-listed effective Rspamd config with redacted passwords; `PODMAN_CMD` and `PODMAN_RSPAMD_CONTAINER` overrides |

Notes:

- Rspamd 4.3.5's new Bayes classifier needs enough training samples in both
  classes before emitting a decision; `learn-fresh` teaches two fresh synthetic
  messages per class to make the check deterministic on a fresh Redis.
- DNS/RBL checks depend on external DNS (UDP/TCP 53) and public test points; on
  restricted networks they can fail transiently and are retried by the isolated
  test.
- In isolated storage on Podman 5.4.2, automatic healthcheck systemd timers do
  not receive the custom `--root/--runroot` flags. The test runs the configured
  `HealthCmd` via `podman healthcheck run` with the isolated flags and resets
  only the transient units created for its own containers during cleanup.
- Cleanup removes only the exact temporary directory (`podman unshare rm -rf`)
  and the test's containers/network; it never runs `prune` or `reset`.

## Stateless / secrets / migration-rollback suites (R05.1)

`tests/stateless_e2e.sh` is the real Quadlet E2E. Because it installs into the
current user's `${HOME}/podman-rspamd`, Quadlet directory and rootless storage,
it refuses to run unless `PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1` is set and
must be run only as a disposable test user with a dedicated HOME,
`XDG_RUNTIME_DIR` and `systemd --user` manager (never the operator's real HOME
and never alongside another stack on `10.222.0.0/24`, `10.222.1.0/24` or
`11332-11334`). Before importing/pulling images, installing or arming
destructive cleanup it runs a fail-closed preflight validating
user/HOME/runtime/systemd/storage coherence and complete absence of project
resources (containers, legacy volume, secrets, networks and both project
subnets `10.222.0.0/24`/`10.222.1.0/24`, overlapping host IPv4 routes, Quadlet
files, systemd units, state dir and loopback ports); any collision or
inspection error exits non-zero with zero project changes and zero destructive
calls. Cleanup after a completed preflight uses an execution token/lock and
recorded resource IDs/labels/hashes, removing only resources proven created by
that execution (including both owned networks). It covers:

- `stateless` install/update idempotence, profile marker and no
  `rspamd-data` Quadlet/volume; ephemeral tmpfs `11333:11333 0750`; R06 two
  network Quadlets, internal Redis network/attachments and alias resolution;
- `dynconf` Redis hash `rspamd_dynconf` (action threshold and symbol score
  overrides applied via controller endpoints, persisted across Rspamd/Redis
  recreation, reset restores static values);
- `history_redis` compressed list `podman_rspamd_history_zst` (TTL 432000 s)
  populated by Milter/proxy scans and preserved;
- Hyperscan Redis cache `podman_rspamd_zhs:<platform>:<hash>` (TTL 30 days);
- Redis outage behavior (readiness stays 200, cached scan continues, writes
  fail until recovery and retry succeeds);
- M0 controller secret rotation (`podman secret create --replace` + recreate)
  with old password rejected and new accepted;
- R05.1 backup (Redis volume only, `profile=stateless`, manifest covers
  `BACKUP_INFO.txt`, marker archived), `uninstall --purge`, strict restore,
  `install.sh` reusing the restored marker and replacing custom restored
  `local.d` templates while preserving secrets/marker, data verification;
- rollback to `deployment` keeping the Redis volume/stateless keys and using
  the legacy local dynconf file backend (preservation physical only; not
  automatically applied as Redis override), then final `uninstall --purge`.

`tests/stateless_preflight_tests.sh`, `tests/profile_backup_tests.sh` and
`tests/r06_network_tests.sh` are fast non-root stub suites (no real Podman
storage/network, temporary HOME) covering C1-C3 and R06 negative/fixture cases:
destructive-command non-invocation during refused preflight, fixture
preservation, partial-install ownership cleanup, marker validation/legacy
compatibility, profile-switch refusal with active stack, install rollback,
strict backup/restore metadata/coverage/corruption, legacy R04.1 backup
compatibility and R06 two-network preflight/ownership refusals. Run the scripts
or `make test-safety` (includes the R06 stub suite); `make test-r06-probe` runs
the read-only probe against a running disposable stack. Real R05.1->R06->R05.1
migration/rollback sequence is documented in
[docs/OPERATIONS.md](../docs/OPERATIONS.md) section 6.1.

The A2 M0/M1/M2 controller-secret comparison (Lupa `mandatory`/`pbkdf`,
`type=env` secret and Lua-table `--lua-env` secret, negative/failure cases,
special characters, rotation and exposure booleans) was executed in isolated
probes; its results and the `RETAINED` M0 decision are recorded in
[docs/SECURITY_MODEL.md](../docs/SECURITY_MODEL.md).
`tests/sanitized_config.py` also reports allow-listed `dynconf`, `history_redis`
and `hs_helper` fields with secrets redacted.
