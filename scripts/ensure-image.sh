#!/usr/bin/env bash
# Ensure the locked image is present and verified in the selected rootless
# Podman storage.
#
# Default storage (used by scripts/install.sh):
#   - image present and FORCE_REBUILD_<IMAGE> != 1: never rebuilds; verifies
#     the full identity against the lock and exits 0;
#   - otherwise builds with scripts/build-<image>-image.sh and verifies it.
# --isolated DIR (validation/tests; never builds):
#   - requires an image previously imported with scripts/import-image.sh
#     --isolated DIR and verifies the full identity.
#
# Usage:
#   scripts/ensure-image.sh --image rspamd|unbound
#   scripts/ensure-image.sh --image rspamd|unbound --isolated DIR [--storage-driver overlay|vfs]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

IMAGE=""
ISOLATED=""
STORAGE_DRIVER="overlay"
while (($#)); do
  case "$1" in
    --image) [[ $# -ge 2 ]] || die "--image requires rspamd or unbound"; IMAGE="$2"; shift 2 ;;
    --isolated) [[ $# -ge 2 ]] || die "--isolated requires a directory"; ISOLATED="$2"; shift 2 ;;
    --storage-driver) [[ $# -ge 2 ]] || die "--storage-driver requires a value"; STORAGE_DRIVER="$2"; shift 2 ;;
    *) die "Usage: $0 --image rspamd|unbound [--isolated DIR [--storage-driver overlay|vfs]]" ;;
  esac
done
case "$IMAGE" in rspamd|unbound) ;; *) die "--image must be rspamd or unbound" ;; esac

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman is rootless."

if [[ -n "$ISOLATED" ]]; then
  require_cmd podman python3 buildah sha256sum
  [[ -d "${ISOLATED}/storage" && -d "${ISOLATED}/run" ]] \
    || die "Isolated storage not initialised: ${ISOLATED} (import first with scripts/import-image.sh --isolated ${ISOLATED} --archive ...)."
  P=(podman --root "${ISOLATED}/storage" --runroot "${ISOLATED}/run" --storage-driver "$STORAGE_DRIVER")
  if [[ "$IMAGE" == "rspamd" ]]; then
    ref="$(rspamd_image_ref)"
    if "${P[@]}" image exists "$ref" >/dev/null 2>&1; then
      log "Image present in isolated storage: ${ref} (imported image; no build attempted)"
    else
      die "Locked podman-rspamd image is absent in isolated storage ${ISOLATED}; import the OCI archive with scripts/import-image.sh --isolated ${ISOLATED} --archive ... (this script never rebuilds in isolated mode)."
    fi
    rspamd_verify_image "${P[@]}"
  else
    ref="$(unbound_image_ref)"
    if "${P[@]}" image exists "$ref" >/dev/null 2>&1; then
      log "Image present in isolated storage: ${ref} (imported image; no build attempted)"
    else
      die "Locked Unbound image is absent in isolated storage ${ISOLATED}; import the OCI archive with scripts/import-image.sh --isolated ${ISOLATED} --archive ... (this script never rebuilds in isolated mode)."
    fi
    unbound_verify_image "${P[@]}"
  fi
  exit 0
fi

require_rootless_podman
require_cmd buildah sha256sum
if [[ "$IMAGE" == "rspamd" ]]; then
  ref="$(rspamd_image_ref)"
  if "${PODMAN_CMD[@]}" image exists "$ref" >/dev/null 2>&1 && [[ "${FORCE_REBUILD_RSPAMD:-0}" != "1" ]]; then
    log "Image present: ${ref} (set FORCE_REBUILD_RSPAMD=1 to rebuild)"
  else
    log "podman-rspamd image absent or rebuild requested; building with scripts/build-rspamd-image.sh"
    bash "${PROJECT_DIR}/scripts/build-rspamd-image.sh"
  fi
  rspamd_verify_image "${PODMAN_CMD[@]}"
else
  ref="$(unbound_image_ref)"
  if "${PODMAN_CMD[@]}" image exists "$ref" >/dev/null 2>&1 && [[ "${FORCE_REBUILD_UNBOUND:-0}" != "1" ]]; then
    log "Image present: ${ref} (set FORCE_REBUILD_UNBOUND=1 to rebuild)"
  else
    log "Unbound image absent or rebuild requested; building with scripts/build-unbound-image.sh"
    bash "${PROJECT_DIR}/scripts/build-unbound-image.sh"
  fi
  unbound_verify_image "${PODMAN_CMD[@]}"
fi
