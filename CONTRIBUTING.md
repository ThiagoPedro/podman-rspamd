# Contributing to podman-rspamd

Thank you for considering a contribution. This project builds, installs and
documents a rootless Podman deployment of Rspamd; changes are expected to keep
the deployment reproducible, auditable and independent of any local lab.

## Ground rules

- Use only native rootless **Podman** with **Quadlet/systemd**. Do not introduce
  Docker Engine, Docker Compose, Podman Compose, `podman-docker`, a Docker
  compatibility socket, Alpine-based images or privileged containers.
- Keep all image references pinned by digest. Floating tags such as `latest`
  and `AutoUpdate` are not accepted.
- Never commit credentials, password hashes, Podman secrets, `auth.json`, local
  state directories, OCI archives, backups or logs. Credentials are generated
  locally by `scripts/install.sh`.
- Do not store binary distribution artifacts or runtime data in this tree.
- Preserve the lock files in `images/*/image.lock`. Any image update is a
  reviewed change: update the Containerfile/inputs, rebuild, retest, update the
  lock and Quadlet digests, and document the old and new digests in the pull
  request. Never edit a lock to match an unreviewed build.
- Keep `images/unbound/Containerfile`, `images/unbound/image.lock` and
  `config/unbound/unbound.conf` byte-identical unless the change explicitly
  proposes a reviewed relock for a new revision.
- Public documentation is maintained in English (`README.md`) and Brazilian
  Portuguese (`README.pt-BR.md`). Update both when behaviour or commands change.
- Do not reference private hosts, internal paths, user names or the internal
  project that seeded this repository.

## Development workflow

Prerequisites: Debian 13 (trixie) or a compatible Linux distribution with
rootless Podman (tested with Podman 5.4.2 / Buildah 1.39.3), Python 3, Bash,
`sha256sum`, `tar` and `systemd-analyze`.

```bash
# 1. Static validation (syntax, Containerfile policy, docs links, tree audit)
bash tests/static_checks.sh

# 2. Quadlet generation and validation (temporary directory only)
bash tests/check_quadlets.sh

# 3. Build and verify the derived image against the lock
bash scripts/build-rspamd-image.sh
bash scripts/verify-image.sh --image rspamd

# 4. Full isolated end-to-end test (needs the external Unbound OCI archive)
bash tests/isolated_e2e.sh --unbound-archive /path/to/unbound_1.26.3-deb13u1-r02_oci.tar
```

The isolated test creates its own Podman storage, network, secrets, volumes
and state under `~/.cache`, uses loopback ports `28132-28134`, and must leave
the default Podman storage untouched.

## Pull requests

- Keep changes focused and explain the motivation and test evidence.
- Use the repository pull request template and complete the checklist.
- Describe any change to image digests, ports, secrets, volumes or Quadlet
  behaviour explicitly.
- Network-dependent tests (DNS/DNSSEC/RBL) may be flaky on restricted networks;
  report the exact failing checks instead of weakening assertions without
  justification.

## Reporting bugs and security issues

- Functional issues: open a GitHub issue using the bug report template.
- Security vulnerabilities: follow [SECURITY.md](SECURITY.md); do not open a
  public issue with exploit details or sensitive data.

## License

By contributing, you agree that your contributions are licensed under the
Apache License 2.0, as described in [LICENSE](LICENSE).
