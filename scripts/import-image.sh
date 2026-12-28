#!/usr/bin/env bash
# Import a locked OCI archive with native `podman load`, optionally into a
# dedicated isolated Podman storage, and verify the full image identity
# against its lock. Never builds or pulls.
#
# Usage:
#   scripts/import-image.sh --image rspamd|unbound --archive PATH
#                           [--isolated DIR [--storage-driver overlay|vfs]]
# Default storage: current rootless Podman storage of the user.
# --isolated DIR: uses DIR/storage as graphroot and DIR/run as runroot; the
#   default storage, its images and running containers are never touched.
set -euo pipefail
umask 022
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

IMAGE=""
ARCHIVE=""
ISOLATED=""
STORAGE_DRIVER="overlay"
while (($#)); do
  case "$1" in
    --image) [[ $# -ge 2 ]] || die "--image requires rspamd or unbound"; IMAGE="$2"; shift 2 ;;
    --archive) [[ $# -ge 2 ]] || die "--archive requires a path"; ARCHIVE="$2"; shift 2 ;;
    --isolated) [[ $# -ge 2 ]] || die "--isolated requires a directory"; ISOLATED="$2"; shift 2 ;;
    --storage-driver) [[ $# -ge 2 ]] || die "--storage-driver requires a value"; STORAGE_DRIVER="$2"; shift 2 ;;
    *) die "Usage: $0 --image rspamd|unbound [--archive PATH] [--isolated DIR [--storage-driver overlay|vfs]]" ;;
  esac
done
case "$IMAGE" in rspamd|unbound) ;; *) die "--image must be rspamd or unbound" ;; esac

if [[ "$IMAGE" == "rspamd" ]]; then
  LOCK="$PODMAN_RSPAMD_IMAGE_LOCK"
  TAG="$(lock_required "$LOCK" PODMAN_RSPAMD_IMAGE_TAG)"
  DIGEST="$(lock_required "$LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
  ARCHIVE="${ARCHIVE:-${PODMAN_RSPAMD_DIST_DIR}/${PODMAN_RSPAMD_ARCHIVE_NAME}}"
else
  LOCK="$UNBOUND_IMAGE_LOCK"
  TAG="$(lock_required "$LOCK" UNBOUND_IMAGE_TAG)"
  DIGEST="$(lock_required "$LOCK" UNBOUND_IMAGE_DIGEST)"
  ARCHIVE="${ARCHIVE:-${PODMAN_RSPAMD_DIST_DIR}/${UNBOUND_ARCHIVE_NAME}}"
fi

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman is rootless."
require_cmd podman python3 sha256sum buildah tar
[[ -f "$ARCHIVE" ]] || die "OCI archive not found: $ARCHIVE"

# 1) Archive integrity: optional SHA-256 sidecar + static OCI validation.
archive_sha="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
archive_size="$(stat -c '%s' "$ARCHIVE")"
if [[ -f "${ARCHIVE}.sha256" ]]; then
  expected_sha="$(awk 'NR==1 {print $1}' "${ARCHIVE}.sha256")"
  [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || die "Malformed SHA-256 sidecar: ${ARCHIVE}.sha256"
  [[ "$archive_sha" == "$expected_sha" ]] || die "Archive SHA-256 ${archive_sha} != sidecar ${expected_sha} (${ARCHIVE}.sha256)."
  log "Archive SHA-256 matches sidecar: ${archive_sha}"
else
  log "WARNING: no SHA-256 sidecar next to ${ARCHIVE}; relying on static OCI validation against the lock."
fi
log "Validating OCI archive: ${ARCHIVE} (${archive_size} bytes)"
python3 "${SCRIPT_DIR}/oci-archive-check.py" --archive "$ARCHIVE" --lock "$LOCK"

# 2) Native podman load into the selected rootless storage.
if [[ -n "$ISOLATED" ]]; then
  install -d -m 0700 "${ISOLATED}/storage" "${ISOLATED}/run"
  P=(podman --root "${ISOLATED}/storage" --runroot "${ISOLATED}/run" --storage-driver "$STORAGE_DRIVER")
  log "Importing into ISOLATED Podman storage: graphroot=${ISOLATED}/storage runroot=${ISOLATED}/run driver=${STORAGE_DRIVER}"
else
  P=("${PODMAN_CMD[@]}")
  log "Importing into the default rootless Podman storage"
fi
"${P[@]}" load -i "$ARCHIVE"

# 3) Full identity verification against the lock.
if [[ "$IMAGE" == "rspamd" ]]; then
  rspamd_verify_image "${P[@]}"
else
  unbound_verify_image "${P[@]}"
fi
if [[ -n "$ISOLATED" ]]; then
  log "Imported image=${IMAGE} tag=${TAG} digest=${DIGEST} (isolated storage ${ISOLATED}; no rebuild, no pull)"
else
  log "Imported image=${IMAGE} tag=${TAG} digest=${DIGEST} (default storage; no rebuild, no pull)"
fi
