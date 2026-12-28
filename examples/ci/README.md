# CI proposal (validation only, not enabled)

`validate.yml` is a **proposal** for a minimal validation-only GitHub Actions
workflow. It is deliberately placed in `examples/ci/` rather than
`.github/workflows/` so it has no effect until a maintainer reviews and enables
it.

What the proposal does:

- triggers only on `pull_request` and manual `workflow_dispatch`;
- uses `permissions: contents: read` and no repository secrets;
- installs Podman/Buildah from the runner distribution;
- runs `bash tests/static_checks.sh` and `bash tests/check_quadlets.sh`.

What it does **not** do:

- no registry login, build-push-action, image publication, GitHub Release or tag
  creation;
- no runtime end-to-end tests requiring network/DNS or the external Unbound
  archive.

## Enabling (manual, after approval)

1. Review the workflow pinning/versions and runner image policy.
2. Copy `examples/ci/validate.yml` to `.github/workflows/validate.yml` in a
   reviewed pull request.
3. Confirm branch protection and Actions settings for the repository.
4. If runtime validation is added later, design it as a separate reviewed job
   with explicit prerequisites (rootless Podman, cgroup v2, network egress and
   the external Unbound OCI archive supplied by an approved mechanism) and no
   publication permissions.
