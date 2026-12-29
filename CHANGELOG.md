# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Image versions use `<rspamd-version>-r<revision>` tags; the OCI identity of
every image is pinned by digest in `images/*/image.lock`.

## [R05.1] - 2026-12-29

Focused safety corrections C1–C4 on top of R05. R05
implementations (profiles/stateless architecture, images, digests, locks,
`Containerfile`, Unbound/Redis references, default `deployment`/`lab` behavior,
M0 secret decision, backup/restore/rollback flow) are preserved. No image,
digest, lock or default deployment profile change was made.

### Fixed

- **C1 (stateless E2E preflight/cleanup):** `tests/stateless_e2e.sh` now runs a
  fail-closed preflight (user/HOME/runtime/systemd/storage coherence and absence
  of containers, legacy volume, secrets, network/subnet `10.222.0.0/24`,
  Quadlets, units, state dir and ports) before importing/pulling images,
  installing or arming destructive cleanup. Any collision or inspection error
  aborts non-zero with no project change and no stop/uninstall/purge; cleanup
  only removes resources proven created by the execution (execution token/lock
  plus recorded IDs/labels/hashes).
- **C2 (profile marker/consistency):** strict `INSTALL_PROFILE` validation
  (`deployment|lab|stateless`); invalid/truncated/empty/unreadable marker or
  marker/Quadlet/config/mount divergence is refused before any stop/removal or
  change with non-destructive repair guidance. Proven legacy R04.1 state without
  a marker is accepted explicitly as `deployment`; absent marker in R05/R05.1
  stateless state is refused. Profile switch requires a stopped stack with
  containers removed (`stop.sh` + `uninstall.sh` without `--purge`), `install.sh`
  commits the marker atomically after validation and rolls back file/unit
  changes on failure without touching volumes; `uninstall.sh` resolves/validates
  volumes before removal; `backup.sh`/`restore.sh`/`uninstall.sh` validate
  consistency and use no error-hiding process substitution.
- **C3 (backup/restore metadata):** `backup.sh` archives `INSTALL_PROFILE`,
  covers `BACKUP_INFO.txt` in `MANIFEST.sha256`, records `backup_format=R05_1`
  and exact volume inventory; `restore.sh` (with `scripts/backup_manifest.py`)
  validates manifest syntax/checksums/exact coverage, metadata/profile/volume
  inventory, archive marker/config and volume archives before creating any
  state or volume. Genuine R04.1 legacy backups remain explicitly accepted;
  old incomplete R05 backups, corrupted/divergent metadata, omitted/missing/
  extra volumes and invalid manifests are refused. SHA-256 is documented as
  corruption/consistency detection, not signature/authenticity proof; restore
  preserves secrets/marker but `install.sh` re-copies config templates and
  healthchecks (custom restored `local.d` edits require project templates).
- **C4 (documentation/limits):** clarified that `/ready` reflects controller
  readiness only (not Redis) with impact on learning/Bayes, Dynconf, history and
  Hyperscan refresh; rollback keeps Redis keys physically but the `deployment`
  local file backend does not apply Redis dynconf overrides/history/cache;
  documented RRD/local cache ephemerality, DKIM not configured, 64 MiB tmpfs
  limit, history TTL/retention and `subject_privacy=false` privacy implications,
  Redis capacity/single-instance SPOF and memory guidance, no HA/production
  claim, and Lupa/M1/M2 not adopted. Reports/README EN/PT-BR/docs/tests updated.

### Added

- `scripts/backup_manifest.py` strict backup validator.
- `tests/stateless_preflight_tests.sh` and `tests/profile_backup_tests.sh`
  (stubbed, non-root, isolated temp HOME) with `Makefile` target `test-safety`.

### Validated

- Static checks (44 checks), Quadlet generation (114 checks), documentation
  links, standalone (33 checks), deployment-profile (82 checks), isolated
  lab (179 checks), real Quadlet stateless E2E (185 checks), C1 preflight
  negative suite (64 checks), C2/C3 profile/backup suites (163 checks) and
  real deployment/lab/stateless backup/restore validation.

## [R05] - 2026-12-28 (superseded by R05.1)

Native Rspamd configuration/stateless architecture based on R04.1.
Images, digests, locks, `Containerfile`, Unbound recipe/config, Redis image and
the R04.1 baseline were unchanged; the default profile remained `deployment`.
R05 was superseded by R05.1 before public release.

### Added

- Opt-in `stateless` profile (`config/rspamd/stateless/`,
  `quadlet/podman-rspamd-rspamd-stateless.container`): same deployment Bayes
  thresholds/greylist policy, Redis-backed dynconf
  (`rspamd_dynconf`), `history_redis` (`podman_rspamd_history_zst`, zstd,
  TTL 432000 s, 200 rows), Hyperscan Redis cache
  (`podman_rspamd_zhs:<platform>:<hash>`, TTL 30 days), and ephemeral
  `/var/lib/rspamd` tmpfs (64 MiB, `11333:11333 0750` via native
  `--mount type=tmpfs,...,chown=true`). No `rspamd-data` volume unit installed;
  legacy volume preserved and unmounted.
- Profile marker `~/podman-rspamd/INSTALL_PROFILE`; `install.sh` reuses it on
  update/restore unless `PODMAN_RSPAMD_PROFILE` is explicit. Profile-aware
  Quadlet selection, backup/restore (`profile=` in `BACKUP_INFO.txt`, Redis-only
  volume for stateless) and uninstall (stateless purge leaves legacy volume).
- `tests/stateless_e2e.sh` (real Quadlet/systemd user, guarded disposable-user
  E2E incl. dynconf/history/Hyperscan persistence, Redis outage/readiness
  limitation, secret rotation, backup/restore, rollback to `deployment`),
  `tests/stateless_checks.py`, extended `tests/sanitized_config.py`, stateless
  Quadlet checks in `tests/check_quadlets.sh` (71 -> 114 checks),
  `Makefile` target `test-stateless` and docs updates EN/PT-BR,
  ARCHITECTURE/OPERATIONS/CONFIGURATION/SECURITY_MODEL/SOURCES/config/quadlet/
  tests.
- R05 evaluation record for Lupa/`mandatory`/`pbkdf`, Podman secret `type=env`
  (M1) and Lua-table `--lua-env` (M2); **M0 precomputed-hash secret retained**
  (raw-password secret alternatives weaken at-rest protection; `--lua-env`
  requires Exec/CLI overrides and exposes Lua code execution).

### Validated

- Static checks, Quadlet generation, documentation links, existing isolated
  `lab`/`deployment`/standalone suites, and real Quadlet stateless E2E in a
  disposable user. R05 was superseded by R05.1 before public release.

## [R04.1] - 2026-12-28

Publication-readiness corrections (repository revision R04.1). Image versions,
digests, locks, the `Containerfile` recipe and the preserved R02/R03 baseline
are unchanged from R04 (`4.3.5-r04`).

### Fixed

- Standalone examples in `README.md`, `README.pt-BR.md` and
  `examples/standalone/README.md`: removed the incompatible combination of
  `--network none` with `-p` port publishing. The documented command now uses
  the default rootless Podman network with loopback-only publication
  (`127.0.0.1:11334`), `--cap-drop ALL` and `no-new-privileges`, and is
  exercised by `tests/standalone_smoke.sh`.
- Unbound OCI archive naming standardized on
  `unbound_1.26.3-deb13u1-r02_oci.tar` (+ `.sha256`) across docs and examples;
  current availability (separately supplied, not published, no download link)
  and the future manual distribution procedure are documented explicitly.
- Licensing identification clarified in `NOTICE` and READMEs: original
  repository content is Apache-2.0 (pre-existing `LICENSE` preserved
  unchanged); upstream components keep their own licenses; the derived image's
  Apache-2.0 label covers only the project's metadata/contribution; binary
  publication remains conditional on validating redistribution obligations.

### Added

- `tests/deployment_profile_e2e.sh`: isolated homologation of the default
  `deployment` profile (`min_learns=200`, `min_tokens=11`, `new_schema=true`,
  greylisting disabled as documented, configtest, authentication including
  upstream `q1` refusal, Redis, Unbound/DNSSEC/RBL, HTTP, Milter, GTUBE and
  readiness), without reducing Bayesian thresholds.
- `tests/standalone_smoke.sh`: isolated smoke test of the documented standalone
  command, including a negative control for `--network none` + `-p`.
- `Makefile` targets `test-deployment` and `test-standalone`.
- `http_checks.py` checks that the upstream default controller password `q1`
  is refused for read (`/stat`) and write (`/learnham`, `/saveactions`)
  endpoints, plus a `bayes-limited` check for the deployment threshold.

### Documentation

- Documented the fail-closed build caveat when the official Rspamd base was
  previously pulled by tag in the same Podman storage (Buildah records the tag
  in `org.opencontainers.image.base.name`); build in clean storage with the base
  pulled by digest or import the locked OCI archive.

## [4.3.5-r04] - 2026-12-28

First public repository preparation, consolidating the homologated baseline
(Rspamd 4.3.5, Redis 8.12.2, Unbound 1.26.3) into an independent, distributable
repository.

### Added

- Root `Containerfile` building the derived `podman-rspamd` OCI image as a
  metadata-only derivative of the official, digest-pinned `rspamd/rspamd:4.3.5`
  image (Debian trixie-slim base preserved; runtime layers and configuration
  unchanged).
- `images/rspamd/image.lock` with tag, manifest digest, Image ID, size,
  timestamps, labels, recipe hash and base-annotation identity.
- Preserved homologated Unbound sources (`images/unbound/Containerfile`,
  `images/unbound/image.lock`) and `config/unbound/unbound.conf`, unchanged
  from the homologated baseline.
- Quadlet units for systemd user services: private network, two named volumes,
  Rspamd, Redis and Unbound, with digest-pinned images (`Pull=never`),
  loopback-only published ports, Podman secrets, healthchecks and hardening.
- Scripts: image build/ensure/verify/export/import with static OCI archive
  validation (`oci-archive-check.py`), install/start/stop/uninstall,
  backup/restore.
- Configuration profiles: shared `base/`, default `deployment/` and
  experimental `lab/` (used by tests only), plus healthcheck scripts.
- Test suite: static checks, documentation link checker, public-tree audit,
  Quadlet generator validation and a full isolated end-to-end test covering
  build, image identity, Debian base, Rspamd version, rootless/capability
  checks, Redis/Bayes, Unbound/DNSSEC/RBL, HTTP, Milter, GTUBE, persistence,
  backup/restore and OCI roundtrip.
- Public documentation in English (`README.md`) and Brazilian Portuguese
  (`README.pt-BR.md`), plus architecture diagrams, image decisions, OCI
  distribution, operations, security model, sources and examples.
- Repository governance files: `AGENTS.md`, `CHANGELOG.md`, `CONTRIBUTING.md`,
  `SECURITY.md`, `NOTICE`, issue templates and pull request template.

### Security

- No predefined credentials: Redis and controller passwords are generated
  locally (0600 under `~/podman-rspamd/secrets/`) and delivered through Podman
  secrets; the upstream controller password is replaced and `secure_ip` does not
  trust loopback.
- Redis and Unbound ports are never published; only Rspamd workers are
  published on `127.0.0.1`.
- Containers run rootless without `--privileged` or host networking; Rspamd and
  Unbound drop all capabilities; Unbound runs with a read-only root filesystem;
  all units set `NoNewPrivileges=true`.
- OCI archives are refused inside the project tree and must be exported with
  `podman save --format oci-archive --uncompressed`; compressed archives that
  rewrite the manifest and break digest pins are rejected fail-closed.
