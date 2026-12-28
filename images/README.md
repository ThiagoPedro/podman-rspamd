# Images and locks

This directory records the identity of the images used by podman-rspamd. A lock
file is the source of truth for a locally built image: scripts verify the image
digest, Image ID, size, timestamps, labels, recipe hashes and rootfs layers
against it. Regenerate a lock only in a reviewed new revision with new tests.

| Image | Kind | Reference / lock | Base |
| --- | --- | --- | --- |
| `podman-rspamd` | **Derived project image** (metadata-only) | `localhost/podman-rspamd:4.3.5-r04`, digest `sha256:7699a5bb…`, `images/rspamd/image.lock` | `docker.io/rspamd/rspamd@sha256:1a6c426a…` (official, Debian trixie-slim) |
| `rspamd-lab-unbound` | **Homologated local image** (preserved) | `localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02`, digest `sha256:62125614…`, `images/unbound/image.lock` | `docker.io/library/debian:trixie-slim@sha256:110eb732…` |
| Redis | Official upstream image (pulled by digest) | `docker.io/library/redis@sha256:2b35f3c1…` | Debian trixie (Docker Official Image) |

## Official Rspamd image vs derived podman-rspamd image

- **Official Rspamd image:** `docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7`
  (`rspamd/rspamd:4.3.5`, Debian trixie-slim, Rspamd 4.3.5, user `11333:11333`).
  This is the upstream runtime payload. Its manifest digest is **not** the
  digest of the derived image.
- **Derived podman-rspamd image:** built by the root `Containerfile` `FROM` the
  official digest above and adding only OCI labels. No package, user,
  entrypoint, command, environment variable, port or layer is changed; the
  rootfs `diff_ids` are identical to the official image. Adding labels changes
  the config and therefore the manifest digest
  (`sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186`,
  Image ID `sha256:73b47057e2e5334c8d40778c1b854a2c05fcd787856774267cbedde847840e27`).
  Both digests are recorded separately in `images/rspamd/image.lock`; the
  official base digest is never replaced by the derived digest.
- **Unchanged Unbound image:** the homologated Unbound image uses the historical
  tag/title `rspamd-lab-unbound` and `io.rspamd-lab.*` labels because those
  values are part of its locked recipe hash and digest. It is preserved without
  any change; see `images/unbound/README.md`.

## Licenses

- **Original repository content** (scripts, configuration, Quadlets, tests,
  documentation, diagrams): Apache-2.0 (`LICENSE` preserved unchanged); it does
  not relicense upstream components.
- **Rspamd** official/derived image: Apache-2.0 (Rspamd); the upstream image
  also bundles the FastText language model under CC BY-SA 3.0 and Debian base
  packages under their own licenses. The derived image's
  `org.opencontainers.image.licenses=Apache-2.0` label identifies the project's
  metadata/contribution only.
- **Unbound** image: BSD-3-Clause (Unbound, NLnet Labs) and Debian package/base
  licenses. Its OCI archive (`unbound_1.26.3-deb13u1-r02_oci.tar`) is not in
  this repository and is not published in any release/registry in R04.1.
- **Redis** image: official Redis 8.x image under the upstream tri-license
  (AGPLv3 / RSALv2 / SSPLv1), referenced by digest and not redistributed by
  this repository; validate licensing for your use.
- **Binary publication:** publishing any OCI archive or image remains
  conditional on validating redistribution obligations (see [NOTICE](../NOTICE)).

See [docs/IMAGES.md](../docs/IMAGES.md) for full technical details and update
policy, [docs/OCI_DISTRIBUTION.md](../docs/OCI_DISTRIBUTION.md) for
export/import procedures and future publication guidance, and [NOTICE](../NOTICE)
for credits.
