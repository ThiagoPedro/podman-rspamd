# Unbound image (preserved homologated baseline)

This directory is the **unchanged** homologated Unbound image definition
(R02/R03 baseline) reused by podman-rspamd:

- `Containerfile`: minimal Debian `trixie-slim` OCI image with pinned
  `unbound=1.26.3-0+deb13u1` and `dns-root-data=2025080400~deb13u1` packages,
  `unbound.conf` validated at build time, `USER unbound`.
- `image.lock`: locked tag/digest/Image ID, recipe/config/Containerfile hashes,
  base digest, package versions, build timestamp and size.

| Field | Value |
| --- | --- |
| Tag | `localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02` |
| Manifest digest | `sha256:62125614703f84798ebc8203a415f4784070348418f386fb7b9b011f497bb5de` |
| Image ID | `sha256:14aff6b5498fdf96e1fc79a1e5e754a31358a93e65665efbc4bd75f5891688ff` |
| Base | `docker.io/library/debian:trixie-slim@sha256:110eb7328fd5fe79e6ffe98b9049db1d444f645f6978f5b3575aefdf998d4dea` |
| Version | Unbound `1.26.3-0+deb13u1`, `dns-root-data 2025080400~deb13u1` |
| User | `unbound` (UID 100, GID 101) |
| Recipe hash | `172626ff6ad48851f39ddbaba86a364a098a2dbb025427032fd950eeef7d8c02` |

**License:** BSD-3-Clause (Unbound, NLnet Labs) and Debian package/base
licenses; see [NOTICE](../../NOTICE).

The file `config/unbound/unbound.conf` in this repository is byte-identical to
the configuration baked into that image and is part of the recipe hash. The
historical `rspamd-lab-unbound` name and `io.rspamd-lab.*` labels are retained
intentionally: changing them would change the recipe hash and digest and break
the preserved identity.

Rebuilds are not bit-for-bit reproducible (apt layer differs). A rebuild that
does not match the locked digest fails closed; relocking requires a reviewed
new revision. The image is distributed as an OCI archive exported with
`podman save --format oci-archive --uncompressed` under the standardized name
`unbound_1.26.3-deb13u1-r02_oci.tar` (+ `.sha256`). **Current availability
(R04.1):** the archive is not in this repository, has not been published in any
release or registry, and there is no download URL; authorized environments
receive it separately through an approved channel or export it on a host that
already has the locked local image with `scripts/export-image.sh --image
unbound`. Future distribution is a manual release step after approval and
licensing review (see [docs/OCI_DISTRIBUTION.md](../../docs/OCI_DISTRIBUTION.md)).
