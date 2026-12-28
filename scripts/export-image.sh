#!/usr/bin/env bash
# Export a locked local image to a portable OCI archive with native
# `podman save --format oci-archive --uncompressed`, compute its SHA-256
# sidecar and validate the archive against its lock.
#
# --uncompressed is mandatory: locally built images use uncompressed OCI
# layers (application/vnd.oci.image.layer.v1.tar); the default save
# recompresses to gzip, rewrites the manifest and breaks the digest pin.
#
# Output defaults to $PODMAN_RSPAMD_DIST_DIR (outside the project tree);
# writing an archive inside the repository tree is refused.
#
# Usage:
#   scripts/export-image.sh --image rspamd|unbound [--output PATH] [--force]
#                           [--isolated DIR [--storage-driver overlay|vfs]]
set -euo pipefail
umask 022
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

IMAGE=""
OUTPUT=""
FORCE=0
ISOLATED=""
STORAGE_DRIVER="overlay"
while (($#)); do
  case "$1" in
    --image) [[ $# -ge 2 ]] || die "--image requires rspamd or unbound"; IMAGE="$2"; shift 2 ;;
    --output) [[ $# -ge 2 ]] || die "--output requires a path"; OUTPUT="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --isolated) [[ $# -ge 2 ]] || die "--isolated requires a directory"; ISOLATED="$2"; shift 2 ;;
    --storage-driver) [[ $# -ge 2 ]] || die "--storage-driver requires a value"; STORAGE_DRIVER="$2"; shift 2 ;;
    *) die "Usage: $0 --image rspamd|unbound [--output PATH] [--force] [--isolated DIR [--storage-driver overlay|vfs]]" ;;
  esac
done
case "$IMAGE" in rspamd|unbound) ;; *) die "--image must be rspamd or unbound" ;; esac

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman is rootless."
require_cmd podman python3 sha256sum buildah tar

if [[ "$IMAGE" == "rspamd" ]]; then
  LOCK="$PODMAN_RSPAMD_IMAGE_LOCK"
  TAG="$(lock_required "$LOCK" PODMAN_RSPAMD_IMAGE_TAG)"
  DIGEST="$(lock_required "$LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
  ARCHIVE_NAME="$PODMAN_RSPAMD_ARCHIVE_NAME"
else
  LOCK="$UNBOUND_IMAGE_LOCK"
  TAG="$(lock_required "$LOCK" UNBOUND_IMAGE_TAG)"
  DIGEST="$(lock_required "$LOCK" UNBOUND_IMAGE_DIGEST)"
  ARCHIVE_NAME="$UNBOUND_ARCHIVE_NAME"
fi
OUTPUT="${OUTPUT:-${PODMAN_RSPAMD_DIST_DIR}/${ARCHIVE_NAME}}"
[[ "$OUTPUT" != *$'\n'* ]] || die "Invalid output path."
if [[ -e "$OUTPUT" && "$FORCE" != "1" ]]; then
  die "Output already exists: ${OUTPUT} (use --force to replace it)."
fi
out_dir="$(dirname "$OUTPUT")"
out_base="$(basename "$OUTPUT")"
install -d -m 0755 "$out_dir"
[[ -w "$out_dir" ]] || die "Output directory is not writable: $out_dir"

# Never store OCI archives inside the Git working tree.
out_dir_real="$(cd "$out_dir" && pwd -P)"
project_real="$(cd "$PROJECT_DIR" && pwd -P)"
case "$out_dir_real/" in
  "$project_real"/*) die "Refusing to write an OCI archive inside the project tree (${out_dir_real}); choose an external directory such as ${PODMAN_RSPAMD_DIST_DIR}." ;;
esac

if [[ -n "$ISOLATED" ]]; then
  [[ -d "${ISOLATED}/storage" && -d "${ISOLATED}/run" ]] \
    || die "Isolated storage not initialised: ${ISOLATED} (import/build first)."
  P=(podman --root "${ISOLATED}/storage" --runroot "${ISOLATED}/run" --storage-driver "$STORAGE_DRIVER")
else
  P=("${PODMAN_CMD[@]}")
fi

# Source image must match its lock in the selected storage.
if [[ "$IMAGE" == "rspamd" ]]; then
  rspamd_verify_image "${P[@]}"
else
  unbound_verify_image "${P[@]}"
fi

tmp_out="$(mktemp "${out_dir}/.${out_base}.XXXXXX")"
tmp_sidecar="$(mktemp "${out_dir}/.${out_base}.sha256.XXXXXX")"
cleanup() { rm -f -- "$tmp_out" "$tmp_sidecar"; }
trap cleanup EXIT

log "Exporting via native podman save --format oci-archive --uncompressed"
log "  image=${IMAGE} tag=${TAG}"
log "  source digest=${DIGEST}"
log "  output=${OUTPUT}"
"${P[@]}" save --format oci-archive --uncompressed -o "$tmp_out" "$TAG"

log "Validating OCI archive against ${LOCK}"
python3 "${SCRIPT_DIR}/oci-archive-check.py" --archive "$tmp_out" --lock "$LOCK"

archive_sha="$(sha256sum "$tmp_out" | awk '{print $1}')"
archive_size="$(stat -c '%s' "$tmp_out")"
printf '%s  %s\n' "$archive_sha" "$out_base" > "$tmp_sidecar"
chmod 0644 "$tmp_out" "$tmp_sidecar"

mv -f -- "$tmp_out" "$OUTPUT"
mv -f -- "$tmp_sidecar" "${OUTPUT}.sha256"
trap - EXIT

( cd "$out_dir" && sha256sum -c "${out_base}.sha256" )
log "OCI archive exported: ${OUTPUT}"
log "OCI archive size=${archive_size} bytes sha256=${archive_sha}"
log "Sidecar SHA-256: ${OUTPUT}.sha256 (verify with: cd '${out_dir}' && sha256sum -c '${out_base}.sha256')"
