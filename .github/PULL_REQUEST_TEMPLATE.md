## Summary

Describe what this pull request changes and why.

## Type of change

- [ ] Documentation only
- [ ] Script / Quadlet / configuration change
- [ ] Image build or image lock change (reviewed relock)
- [ ] Test change

## Checklist

- [ ] I read `CONTRIBUTING.md`, `SECURITY.md` and (for agent-authored changes) `AGENTS.md`.
- [ ] Runtime remains rootless native Podman + Quadlet/systemd; no Docker/Compose, Alpine or privileged containers were introduced.
- [ ] All image references remain pinned by digest and `Pull=never`; no `:latest` or `AutoUpdate`.
- [ ] No credentials, password hashes, secrets, `auth.json`, OCI archives, backups, volumes or logs are included in this tree.
- [ ] No private hosts, internal paths, internal project names or real mail data are referenced.
- [ ] `bash tests/static_checks.sh` passes.
- [ ] `bash tests/check_quadlets.sh` passes.
- [ ] `bash scripts/build-rspamd-image.sh` and `bash scripts/verify-image.sh --image rspamd` pass (or not applicable for docs-only).
- [ ] `bash tests/isolated_e2e.sh --unbound-archive ...` passes (or not applicable and explained below).
- [ ] `python3 tests/check_docs.py --online` passes (or not applicable and explained below).
- [ ] English and Brazilian Portuguese READMEs/docs are updated when behaviour or commands change.

## Image lock changes (if any)

- Previous digest / Image ID:
- New digest / Image ID:
- Reason, upstream base digest and tests executed:

## Test evidence / limitations

List commands executed and results. Clearly state any test that was not run or was blocked.
