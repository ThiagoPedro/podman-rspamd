# Image decisions, identities and update policy

> R05/R05.1 note: these revisions are deployment/configuration/
> operational-safety changes only. No image, digest, `Containerfile`, lock,
> Unbound recipe/config or Redis reference was changed; all profiles
> (`deployment`, `lab`, `stateless`) continue to use the exact identities below.
> The original-case image label URLs remain locked in the image and
> `images/*/image.lock`; editable documentation links use
> `https://github.com/thiagopedro/podman-rspamd`.

All image identities in this repository were verified from locally built or
pulled images (`podman image inspect`, `/etc/os-release`, `rspamadm --version`,
`redis-server --version`, `unbound -V`). The locks under `images/` are the
source of truth and are enforced by build, install, verify and import scripts.

## 1. Inventory

| Component | Origin | Reference | Digest pinned | Image ID | Base | User | Version | Local build? |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Rspamd official (base) | `docker.io/rspamd/rspamd` (official project image) | `4.3.5` referenced by digest | `sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7` | `85ccbb91488b0fc36b361e089a1043161adcd28be829d6539fa36541580e4926` | Debian 13.8 trixie-slim | `11333:11333` (`_rspamd`) | Rspamd 4.3.5 | No |
| **podman-rspamd** (derived project image) | Built by root `Containerfile` `FROM` the official Rspamd digest | `localhost/podman-rspamd:4.3.5-r04` | `sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186` | `sha256:73b47057e2e5334c8d40778c1b854a2c05fcd787856774267cbedde847840e27` | Same as official (identical `diff_ids`) | `11333:11333` (`_rspamd`) | Rspamd 4.3.5 (labels `4.3.5-r04`) | Yes (metadata-only) |
| Redis | `docker.io/library/redis` (Docker Official Image) | `8.12.2-trixie` referenced by digest | `sha256:2b35f3c18edf60c6c7ba74d3f1515c2bd975b1b7b67222d6f248f63bb123da7a` | `ecbf5f004271802de91b6274f9e05aebcab31a7a82cd448a420c506f1733a1f7` | Debian 13.8 trixie | `redis-server` runs as `redis` (UID 999) via official entrypoint | Redis 8.12.2 | No |
| Unbound (homologated local image) | Built from Debian trixie-slim + pinned Debian packages (`images/unbound/Containerfile`) | `localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02` | `sha256:62125614703f84798ebc8203a415f4784070348418f386fb7b9b011f497bb5de` | `sha256:14aff6b5498fdf96e1fc79a1e5e754a31358a93e65665efbc4bd75f5891688ff` | Debian 13.8 trixie-slim | `unbound` UID 100 / GID 101 | Unbound `1.26.3-0+deb13u1` | Preserved homologated build (not rebuilt in R04) |
| Debian build base | `docker.io/library/debian` | `trixie-slim` by digest | `sha256:110eb7328fd5fe79e6ffe98b9049db1d444f645f6978f5b3575aefdf998d4dea` | `f1952adcbdce8c2687d152ce5685ae0e541bdbd73963e8a255f8f629ebf71b23` | Debian 13.8 trixie | — | — | No |

All images are `linux/amd64`. No image uses a floating tag in the deployment;
`Pull=never` is set in every Quadlet and there is no `AutoUpdate`.

## 2. Official Rspamd image vs derived `podman-rspamd` image

The root `Containerfile` exists to give the project a stable, verifiable OCI
identity **without changing the runtime**:

```dockerfile
ARG RSPAMD_BASE=docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7
FROM ${RSPAMD_BASE}
ARG PODMAN_RSPAMD_VERSION=4.3.5-r04
ARG PODMAN_RSPAMD_REVISION=R04
ARG PODMAN_RSPAMD_CREATED=2026-12-28T00:00:00Z
ARG PODMAN_RSPAMD_RECIPE_SHA256=unknown
LABEL org.opencontainers.image.title="podman-rspamd" ...
```

Technical justification for the only difference (metadata labels):

- **Project identity in registries and tools:** title, description, version
  (`4.3.5-r04`), revision (`R04`), source and documentation URLs, vendor and
  SPDX license `Apache-2.0` are visible on the package page and in
  `podman image inspect` (GitHub Container Registry uses
  `org.opencontainers.image.source`, `.description` and `.licenses` for the
  package page).
- **Traceability and fail-closed verification:** custom labels
  (`io.github.thiagopedro.podman-rspamd.revision`, `.base-image`,
  `.recipe-sha256`) plus the manifest annotations added by the OCI build
  (`org.opencontainers.image.base.name`/`.base.digest`) let
  `rspamd_verify_image` prove the image was built from the exact pinned base
  and current Containerfile.
- **No runtime change:** no `RUN`, `COPY`, package installation, user,
  entrypoint, command, environment, port or volume instruction is added. The
  build warning about `HEALTHCHECK` being unsupported in OCI format is benign:
  health management is provided by the Quadlet `HealthCmd` (liveness) and host
  readiness script.
- **License scope of the label:** the locked image label
  `org.opencontainers.image.licenses=Apache-2.0` identifies the project's own
  contribution/metadata. It does not relicense the upstream runtime layers:
  Rspamd is Apache-2.0, the bundled FastText language model is CC BY-SA 3.0 and
  Debian packages keep their own licenses. Redistributing the derived image or
  its archive requires validating and satisfying those upstream obligations;
  see `NOTICE`.
- The rootfs `diff_ids` (all layers) are identical to the official base, and
  `User`, `Cmd`, `Env`, `ExposedPorts`, `Entrypoint` and `RootFS` compare equal
  in the isolated test (`tests/isolated_e2e.sh` section 3).

Identity difference (recorded, never hidden):

| Field | Official Rspamd base | Derived podman-rspamd |
| --- | --- | --- |
| Manifest digest | `sha256:1a6c426a…` | `sha256:7699a5bb…` |
| Image ID (config digest) | `sha256:85ccbb91…` | `sha256:73b47057…` |
| Size | ≈213.73 MB (reported `Size` can vary slightly by storage inspection) | 213,732,778 bytes (locked) |
| Created | 2026-12-27T17:10:46Z (upstream) | 2026-12-28T00:00:00Z (fixed build timestamp) |
| Rootfs layers | 3 uncompressed OCI layers | identical 3 layers |
| Labels | Upstream Rspamd labels | Project labels added/overridden; upstream `com.rspamd.pkg-tag` retained |

Using the official image directly remains possible: change the Rspamd Quadlet
`Image=` line to the official digest and drop the lock verification for that
line. The supported project path uses the derived image because it carries the
project's OCI metadata and lock.

## 3. `images/rspamd/image.lock`

Recorded fields (verified by `scripts/verify-image.sh --image rspamd` and
`scripts/oci-archive-check.py`):

- `PODMAN_RSPAMD_IMAGE_TAG=localhost/podman-rspamd:4.3.5-r04`
- `PODMAN_RSPAMD_IMAGE_DIGEST=sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186`
- `PODMAN_RSPAMD_IMAGE_ID=sha256:73b47057e2e5334c8d40778c1b854a2c05fcd787856774267cbedde847840e27`
- `PODMAN_RSPAMD_IMAGE_SIZE_BYTES=213732778`
- `PODMAN_RSPAMD_IMAGE_CREATED_UTC=2026-12-28T00:00:00Z`
- `PODMAN_RSPAMD_IMAGE_VERSION=4.3.5-r04`, `PODMAN_RSPAMD_APP_VERSION=4.3.5`, `PODMAN_RSPAMD_REVISION=R04`
- `PODMAN_RSPAMD_BASE_IMAGE` (official Rspamd digest) and manifest base
  annotation name/digest
- `PODMAN_RSPAMD_RECIPE_SHA256=657fedafc1256971d8d2c5e29d72aa1a31d08f9f91de2443456510cb672da99d`
- `PODMAN_RSPAMD_CONTAINERFILE_SHA256=55daade77f00acdaa1edafc531a25fbaeca62ea2460e2eb71ce104d20421d0d5`
- `PODMAN_RSPAMD_BUILDAH_VERSION=1.39.3`, `PODMAN_RSPAMD_BUILD_TIMESTAMP=1798416000`
- `PODMAN_RSPAMD_ROOTFS_DIFF_IDS_SHA256=1408c3895185587153cec3b0c004af459fd919748ddb78bdac605ec9b754a0bf`

Recipe hash inputs (newline-joined, SHA-256):

```text
revision=R04
base=docker.io/rspamd/rspamd@sha256:1a6c426a…
version=4.3.5-r04
containerfile_sha256=<sha256 of Containerfile>
buildah=1.39.3
timestamp=1798416000
```

Rebuilding on a different Buildah version changes both the automatic
`io.buildah.version` label and the recipe hash, so verification fails closed;
that requires a reviewed relock in a new revision. With the same inputs, base
image, labels, timestamp and toolchain, the build is deterministic (the
isolated test builds twice in separate storages and verifies the same digest).

**Local base-tag caveat:** Buildah records the manifest annotation/history
`org.opencontainers.image.base.name` from the reference under which the local
base is resolved. If the official Rspamd image was previously pulled by its tag
`docker.io/rspamd/rspamd:4.3.5` in the same Podman storage, the build can
record that tag instead of the pinned digest, and lock verification fails
closed. Build in clean rootless storage where the base is pulled by digest only
(for example with a separate `XDG_DATA_HOME`), or import the locked OCI
archive with `scripts/import-image.sh`; never edit the lock to accept the
drift.

## 4. Unbound image (preserved)

The Unbound image is unchanged from the homologated baseline. Its historical
name/labels (`rspamd-lab-unbound`, `io.rspamd-lab.*`, revision `R02`) are part
of `UNBOUND_RECIPE_SHA256=172626ff…` and are intentionally kept. Sources:

- `images/unbound/Containerfile` — SHA-256 `f295a155bb3317c568c4882e37207ce7dac50ba7072567c253452b7e920a895f`
- `images/unbound/image.lock` — SHA-256 `4242093fa764a39d6032275b4a2632e03b83fd98cc6a2006f24c59354a055470`
- `config/unbound/unbound.conf` — SHA-256 `97959df53121913ca17c06be5262e736c5f2a9816c9509153d77d609c7823629`

Why it exists: Rspamd needs a recursive, DNSSEC-validating resolver inside the
private network. Public forwarders (Cloudflare/Quad9) caused antispam DNS lists
to see open-resolver queries and answer with blocked/refused codes
(`DNSWL_BLOCKED`/`URIBL_BLOCKED`/Spamhaus open-resolver responses). Recursing
from Debian root hints with local DNSSEC validation removes that dependency.
The image is small (Debian slim, no Alpine), runs as `unbound` UID 100 with a
read-only rootfs and `--cap-drop ALL`.

Reproducibility: apt installation layers are not bit-for-bit reproducible
between `--no-cache` rebuilds; identity is guaranteed by the recipe hash label
and the locked digest. Rebuilds that do not match the lock fail closed.

Distribution and availability: the archive uses the standardized filename
`unbound_1.26.3-deb13u1-r02_oci.tar` (+ `.sha256`). In R04.1 it is **not**
stored in the repository and has **not** been published to any release or
registry; there is no download link. It is supplied separately through an
approved channel or exported from a host with the locked local image
(`scripts/export-image.sh --image unbound`). Future publication is manual and
conditioned on the licensing review in `NOTICE` and
[OCI_DISTRIBUTION.md](OCI_DISTRIBUTION.md).

License identification: the Unbound image contains Unbound (BSD-3-Clause,
NLnet Labs) and Debian base/package binaries under their own licenses. The
`org.opencontainers.image.licenses="BSD-3-Clause AND Debian"` label summarizes
those components and does not replace their notice/source obligations when the
archive is redistributed.

## 5. Redis image (official, not redistributed)

- `docker.io/library/redis@sha256:2b35f3c1…` (Debian trixie, Redis 8.12.2).
- `redis-server` runs as `redis` (UID 999) via the official entrypoint; the
  named volume is owned `999:999` with mode `0755`.
- Authentication is mandatory: the secret `podman-rspamd-redis-server-auth`
  (first configuration file) provides `requirepass`; `protected-mode yes` and
  binding only to the private network.
- **License:** Redis 8.x is tri-licensed upstream under AGPLv3, RSALv2 or
  SSPLv1. This repository does not redistribute Redis binaries; validate the
  applicable license for your deployment.

## 6. Update and relock policy

1. Open a new reviewed revision; never edit a lock silently.
2. Update the base/dependency digest, Containerfile or package versions.
3. Rebuild in an isolated storage, run the full isolated test battery and
   record old/new digest, Image ID, size and recipe hash.
4. Update `images/<image>/image.lock`, the digest in the affected Quadlet(s)
   and the documentation; update `docs/CHANGELOG`/`CHANGELOG.md`.
5. For Unbound, rebuilds are not bit-identical: only a reviewed relock
   (`UNBOUND_ALLOW_NEW_DIGEST=1` plus updated lock, `scripts/common.sh`
   constants if changed, Quadlet digest and tests) may accept a new digest.
6. Never use `AutoUpdate`, floating tags, `:latest` or automatic pulls in
   deployed units.
