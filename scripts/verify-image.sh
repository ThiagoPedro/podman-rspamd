#!/usr/bin/env bash
# Verify the derived podman-rspamd image or the homologated Unbound image
# against its lock (never builds, pulls or modifies images).
# Usage:
#   scripts/verify-image.sh --image rspamd|unbound [--isolated DIR [--storage-driver overlay|vfs]]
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
require_cmd podman python3 buildah sha256sum

if [[ -n "$ISOLATED" ]]; then
  [[ -d "${ISOLATED}/storage" && -d "${ISOLATED}/run" ]] \
    || die "Isolated storage not initialised: ${ISOLATED} (import first with scripts/import-image.sh --isolated ${ISOLATED} --archive ...)."
  P=(podman --root "${ISOLATED}/storage" --runroot "${ISOLATED}/run" --storage-driver "$STORAGE_DRIVER")
else
  P=("${PODMAN_CMD[@]}")
fi

if [[ "$IMAGE" == "rspamd" ]]; then
  rspamd_verify_image "${P[@]}"
else
  unbound_verify_image "${P[@]}"
fi
