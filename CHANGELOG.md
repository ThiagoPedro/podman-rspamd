# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Image versions use `<rspamd-version>-r<revision>` tags; the OCI identity of
every image is pinned by digest in `images/*/image.lock`.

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
