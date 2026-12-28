# OCI distribution, export and import

This project distributes locally built images as **OCI archives** created with
native `podman save --format oci-archive --uncompressed` and imported with
`podman load`. No registry push is performed by this repository.

## 1. Why `--uncompressed` is mandatory

Locally built images in this project have **uncompressed OCI layers**
(`application/vnd.oci.image.layer.v1.tar`). `podman save --format oci-archive`
without `--uncompressed` recompresses the layers to gzip
(`application/vnd.oci.image.layer.v1.tar+gzip`) and rewrites the manifest:

- the **manifest digest** (the digest pinned in Quadlet and lock) changes;
- the digest-pinned reference `localhost/podman-rspamd@sha256:7699a5bb…` or
  `localhost/rspamd-lab-unbound@sha256:62125614…` no longer resolves after
  import;
- Image ID, labels, architecture and `diff_ids` are preserved, but the pin is
  lost.

With `--uncompressed`, the manifest remains byte-identical and `podman load`
restores the locked digest, Image ID, size, labels and digest-pinned reference.
`scripts/oci-archive-check.py` and `scripts/import-image.sh` reject compressed
or otherwise mismatching archives **fail-closed**.

The SHA-256 of the outer `.tar` file is not reproducible between exports
(tar member mtimes change); it is protected by a `.sha256` sidecar for the
specific delivered file, while the OCI content identity is checked against the
lock (manifest, config, layer blobs and sizes).

## 2. Artifacts and default location

Default export directory: `${PODMAN_RSPAMD_DIST_DIR:-$HOME/podman-rspamd-dist}`
(outside the repository). `scripts/export-image.sh` refuses to write an archive
inside the project tree.

| Image | Default archive name | Lock |
| --- | --- | --- |
| Derived podman-rspamd | `podman-rspamd_4.3.5-r04_oci.tar` (+ `.sha256`) | `images/rspamd/image.lock` |
| Homologated Unbound | `unbound_1.26.3-deb13u1-r02_oci.tar` (+ `.sha256`) | `images/unbound/image.lock` |

Official Rspamd base and Redis images are pulled directly from their registries
by digest on the destination host (network required) or can be mirrored
separately by the operator; they are not project-built artifacts.

### Current availability of the Unbound archive (R04.1)

`unbound_1.26.3-deb13u1-r02_oci.tar` (plus `.sha256`) is the single standardized
name used by `scripts/export-image.sh`, `scripts/import-image.sh`,
documentation, tests and examples. Its status in this revision:

- **Not in the repository and not published:** the archive is not committed,
  is not attached to any release, and is not available from any registry or
  download URL; this document intentionally creates no download link.
- **Current availability:** authorized maintainer/test environments receive
  the archive separately through an approved channel (the homologated R02/R03
  artifact is byte-identical to the standardized export). On a host that
  already contains the locked image, it can be generated outside the repository
  with `bash scripts/export-image.sh --image unbound`, which defaults to
  `~/podman-rspamd-dist/unbound_1.26.3-deb13u1-r02_oci.tar`.
- **Do not rename dependencies:** `--unbound-archive` / `UNBOUND_OCI_ARCHIVE`
  accept any path, but published docs and release assets must use the
  standardized filename so sidecars and verification commands stay consistent.
- **Future distribution:** after approval and the licensing/redistribution
  review in section 7, a maintainer may attach this exact archive and sidecar
  to a GitHub Release or distribute it through an approved artifact channel.
  Until then the archive remains separately supplied; a local rebuild is not
  bit-for-bit reproducible and normally fails lock verification.

Never commit `.tar`, `.tar.sha256`, backups, volumes or extracted blobs to the
repository; `.gitignore` excludes them, and the export script blocks writing
inside the project directory.

## 3. Export (source host, rootless Podman)

Prerequisites: locked image present in default rootless storage (or in an
isolated storage selected with `--isolated DIR`), Python 3, `sha256sum`, `tar`.

```bash
# Derived podman-rspamd image (build first if needed: bash scripts/build-rspamd-image.sh)
bash scripts/export-image.sh --image rspamd
# default: ~/podman-rspamd-dist/podman-rspamd_4.3.5-r04_oci.tar + .sha256

# Homologated Unbound image (after build or import of the locked image)
bash scripts/export-image.sh --image unbound
# default: ~/podman-rspamd-dist/unbound_1.26.3-deb13u1-r02_oci.tar + .sha256

# Custom external directory:
bash scripts/export-image.sh --image rspamd --output /srv/artifacts/podman-rspamd_4.3.5-r04_oci.tar
```

The script verifies the source image against the lock first, saves to a
temporary file, runs `oci-archive-check.py` against the lock, writes the
sidecar SHA-256 and moves the files atomically. It never builds, pulls, prunes
or touches containers.

## 4. Distribute

Transfer both the `.tar` and `.tar.sha256` through an approved channel
(internal artifact repository, controlled media, administrative copy). Never
distribute `~/podman-rspamd/secrets`, Podman `auth.json`, volumes or raw logs.

Verify integrity on the destination **before** importing:

```bash
sha256sum -c podman-rspamd_4.3.5-r04_oci.tar.sha256
python3 scripts/oci-archive-check.py --archive podman-rspamd_4.3.5-r04_oci.tar \
  --lock images/rspamd/image.lock
```

A compressed archive (created without `--uncompressed`) is rejected with
`RESULT=FAIL`; re-export it correctly instead of bypassing validation.

## 5. Import and verify (destination host, rootless Podman, no rebuild)

```bash
# Default rootless storage (before scripts/install.sh):
bash scripts/import-image.sh --image rspamd --archive /path/podman-rspamd_4.3.5-r04_oci.tar
bash scripts/import-image.sh --image unbound --archive /path/unbound_1.26.3-deb13u1-r02_oci.tar
bash scripts/verify-image.sh --image rspamd
bash scripts/verify-image.sh --image unbound
bash scripts/install.sh && bash scripts/start.sh
```

`install.sh` calls `ensure-image.sh` for both images: when the digest-pinned
reference exists, the image is **verified, never rebuilt**. If it is absent in
default storage, the ensure script builds it (which must reproduce the locked
digest to pass; the Rspamd metadata-only build is deterministic with the locked
toolchain, while an Unbound rebuild is generally not bit-identical and will
fail closed unless the archive/import path is used or a reviewed relock is
performed).

### Isolated validation import

```bash
bash scripts/import-image.sh --image rspamd --isolated /tmp/podman-rspamd-iso \
  --archive /path/podman-rspamd_4.3.5-r04_oci.tar
bash scripts/verify-image.sh --image rspamd --isolated /tmp/podman-rspamd-iso
bash scripts/ensure-image.sh --image rspamd --isolated /tmp/podman-rspamd-iso
```

`--isolated DIR` uses `DIR/storage` as graphroot and `DIR/run` as runroot with
the selected storage driver (`overlay` default, `vfs` optional). It never
touches default storage, containers or networks. Remove the exact temporary
directory afterwards with `podman unshare rm -rf /tmp/podman-rspamd-iso`
(never `podman system prune/reset`).

## 6. What the static validator checks

`scripts/oci-archive-check.py --archive FILE --lock LOCK` (no extraction, no
Podman call, no network):

- `oci-layout` version `1.0.0`; single manifest in `index.json`; index
  annotation `org.opencontainers.image.ref.name` equals the locked tag;
- manifest blob SHA-256 equals the locked manifest digest (byte-identical) and
  descriptor size matches;
- config blob SHA-256 equals the locked Image ID; config architecture `amd64`,
  OS `linux`, `created` timestamp equals the locked UTC timestamp;
- required labels (title, version, revision, created, source, documentation,
  vendor, licenses, base/recipe/project labels, Buildah version and upstream
  `com.rspamd.pkg-tag` for the derived Rspamd image; recipe/config/revision/
  version/title/licenses/buildah labels for Unbound);
- manifest base annotations (`org.opencontainers.image.base.name` and
  `.base.digest`) match the lock;
- every layer has media type `application/vnd.oci.image.layer.v1.tar`
  (uncompressed), the blob exists with matching digest and size, and layer
  digests equal the config `rootfs.diff_ids`; for Rspamd the SHA-256 of the
  ordered `diff_ids` equals the locked value (layers identical to the official
  base).

## 7. Future publication (documented only — NOT executed in R04/R04.1)

No archive has been uploaded and no image/tag/release has been published.
**Licensing gate:** publication of binary OCI archives or published images is
conditional on validating the redistribution obligations of every bundled
upstream component (Rspamd Apache-2.0, the bundled FastText language model
CC BY-SA 3.0, Debian base/package licenses, Unbound BSD-3-Clause and Debian
licenses; Redis is not redistributed). See `NOTICE` and `LICENSE`. The OCI
`org.opencontainers.image.licenses=Apache-2.0` label identifies the project's
own contribution and does not relicense upstream layers. Do not publish assets
until that review is approved.

Future publication is a manual maintainer operation after audit approval and
that licensing review:

### GitHub Releases

1. Create a GitHub Release from the approved tag using the GitHub web UI.
2. After the licensing gate above is cleared, attach the exported `.tar` and
   `.tar.sha256` files (for example `podman-rspamd_4.3.5-r04_oci.tar` and
   `unbound_1.26.3-deb13u1-r02_oci.tar` with sidecars) as release assets; do
   not commit them to the Git tree.
3. Include the digests, Image IDs and verification commands from
   `images/rspamd/image.lock` and `images/unbound/image.lock` in the release
   notes.
4. Downloaders verify with `sha256sum -c` and `scripts/oci-archive-check.py`
   before `scripts/import-image.sh`.

### GitHub Container Registry (GHCR)

The OCI labels `org.opencontainers.image.source`, `.description` and
`.licenses` are present on the derived image so a future package can be linked
to the repository. The exact registry namespace is not fixed in this revision;
if published later it would follow `ghcr.io/<owner>/podman-rspamd:<tag>` (for
example by the repository owner). Manual steps, after approval:

```bash
# Example only — placeholder owner; not executed in this project's preparation.
podman tag localhost/podman-rspamd:4.3.5-r04 ghcr.io/<owner>/podman-rspamd:4.3.5-r04
podman push ghcr.io/<owner>/podman-rspamd:4.3.5-r04
# Optionally also push by digest:
podman push ghcr.io/<owner>/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186
```

- Authenticate with a token limited to `write:packages` (and `read:packages`
  for private pulls); never store tokens in the repository or in scripts.
- Package visibility defaults to private; set the intended visibility and
  connect the package to the repository manually.
- GHCR reference pulls use `ghcr.io/<owner>/podman-rspamd@sha256:<digest>`;
  update locks/Quadlets and documentation in a reviewed revision if the
  project decides to distribute from GHCR.
- The derived image is `linux/amd64` only; do not push a multi-arch manifest
  list claiming untested architectures.
- No GHCR image push may occur before the licensing gate above is approved;
  pushing the derived image republishes its upstream runtime layers.

The proposed validation-only CI under `examples/ci/` performs no publication
and does not log in to GHCR.

## 8. Quick verification checklist

```bash
sha256sum -c <archive>.sha256
python3 scripts/oci-archive-check.py --archive <archive> --lock images/rspamd/image.lock
bash scripts/import-image.sh --image rspamd --archive <archive> --isolated /tmp/import-check
bash scripts/verify-image.sh --image rspamd --isolated /tmp/import-check
```
