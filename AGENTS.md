# AGENTS.md — guidance for AI coding agents

This file helps AI agents contribute safely to the public **podman-rspamd**
repository. It contains public engineering rules only.

## Scope and authority

- Follow the user's request and the repository documentation. Read `README.md`,
  `CONTRIBUTING.md`, `SECURITY.md` and the relevant file under `docs/` before
  changing behaviour.
- Do not perform Git operations (commit, push, branch, tag, remote changes),
  publish images or packages, create releases, or touch any registry unless the
  user explicitly asks for that operation. Repository publication is manual.
- Do not access production systems, real mailboxes, firewalls, VPNs or DNS
  infrastructure from this project.

## Non-negotiable technical rules

- Runtime is **rootless native Podman + Quadlet/systemd** only. Never introduce
  Docker Engine, Docker Compose, Podman Compose, `podman-docker`, Docker
  compatibility sockets, Alpine images, `--privileged` or host networking.
- Keep every image reference pinned by digest (`@sha256:...`) and `Pull=never`
  in Quadlets. No `:latest`, no `AutoUpdate`.
- Do not modify `images/*/image.lock`, the Quadlet image digests, or the
  preserved Unbound sources (`images/unbound/Containerfile`,
  `images/unbound/image.lock`, `config/unbound/unbound.conf`) unless the task
  is an explicitly reviewed image update with new build, tests and lock data.
- Never add predefined credentials, password hashes, secrets, `auth.json`,
  private keys, OCI archives, backups, volumes, runtime logs or local state to
  the repository tree. Credentials are generated locally by
  `scripts/install.sh` and delivered via Podman secrets.
- Publish only the Rspamd worker ports on `127.0.0.1`. Redis and Unbound are
  private to the Podman bridge network.
- Keep configuration separated: `config/rspamd/base/` (shared),
  `config/rspamd/deployment/` (default install) and `config/rspamd/lab/`
  (experiments/tests only). Never make the lab profile the default install.
- Use synthetic test data only (`.invalid` domains, TEST-NET/documentation IPs).
- Do not add references to private hosts, internal paths, user names or internal
  projects. Public docs must stay self-contained.

## Validation before proposing changes

Run these from the repository root (Debian/Podman environment for the runtime
checks):

```bash
bash tests/static_checks.sh
bash tests/check_quadlets.sh
bash scripts/build-rspamd-image.sh
bash scripts/verify-image.sh --image rspamd
UNBOUND_OCI_ARCHIVE=/path/to/unbound_1.26.3-deb13u1-r02_oci.tar bash tests/isolated_e2e.sh
```

- Tests must use isolated Podman storage/network/resources and must not modify
  the default Podman storage or any existing workload.
- Do not use global `podman system prune`/`reset`, `podman volume prune` or
  image force-removal. Clean temporary resources by exact path/reference.
- If the environment cannot run a check (e.g. no external Unbound archive or no
  network for DNS/RBL), report it as not run/blocked instead of claiming pass.
- After changing documentation, run `python3 tests/check_docs.py --online` when
  network access is available and keep both READMEs in sync.

## Reporting results

State what changed, which commands were executed, which passed or were not
run, and any remaining limitation. Never print credential values or raw
`rspamadm configdump` output; use `tests/sanitized_config.py` for configuration
evidence.
