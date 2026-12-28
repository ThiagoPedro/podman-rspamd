#!/usr/bin/env bash
# Build the derived podman-rspamd OCI image (metadata-only derivative of the
# pinned official Rspamd image) on the native Linux filesystem, rootless.
# - stages a minimal build context under $PODMAN_RSPAMD_HOME/images/rspamd-build
# - uses --pull-never after ensuring the pinned base is present
# - embeds the recipe hash label and a fixed timestamp
# - verifies the result against images/rspamd/image.lock when the lock exists
set -euo pipefail
umask 022
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman must run rootless."
require_rootless_podman
require_cmd buildah python3 sha256sum
[[ -f "$RSPAMD_CONTAINERFILE" ]] || die "Missing Containerfile: $RSPAMD_CONTAINERFILE"
[[ "$PODMAN_RSPAMD_HOME" != /mnt/* ]] || die "PODMAN_RSPAMD_HOME must be on the native Linux filesystem."
install -d -m 0755 "$PODMAN_RSPAMD_HOME"
require_native_fs "$PODMAN_RSPAMD_HOME"

ensure_pinned_image "$RSPAMD_BASE_IMAGE"

ctx="${PODMAN_RSPAMD_HOME}/images/rspamd-build"
install -d -m 0755 "$ctx"
install -m 0644 "$RSPAMD_CONTAINERFILE" "${ctx}/Containerfile"
cfile_sha="$(sha256sum "${ctx}/Containerfile" | awk '{print $1}')"
recipe_sha="$(rspamd_recipe_sha256_from_file "${ctx}/Containerfile")"
buildah_ver="$(buildah --version | awk '{print $3}')"

log "Building derived podman-rspamd OCI image: ${PODMAN_RSPAMD_IMAGE_TAG}"
log "  base=${RSPAMD_BASE_IMAGE}"
log "  version=${PODMAN_RSPAMD_VERSION} revision=${PROJECT_REVISION}"
log "  containerfile_sha256=${cfile_sha}"
log "  recipe_sha256=${recipe_sha} buildah=${buildah_ver} timestamp=${PODMAN_RSPAMD_BUILD_TIMESTAMP}"

"${PODMAN_CMD[@]}" build --format oci --platform linux/amd64 --pull-never \
  --timestamp "${PODMAN_RSPAMD_BUILD_TIMESTAMP}" \
  --build-arg "PODMAN_RSPAMD_RECIPE_SHA256=${recipe_sha}" \
  --build-arg "PODMAN_RSPAMD_REVISION=${PROJECT_REVISION}" \
  --build-arg "PODMAN_RSPAMD_VERSION=${PODMAN_RSPAMD_VERSION}" \
  --build-arg "PODMAN_RSPAMD_CREATED=${PODMAN_RSPAMD_BUILD_TIME_UTC}" \
  -f "${ctx}/Containerfile" -t "${PODMAN_RSPAMD_IMAGE_TAG}" "$ctx"

actual_id="$("${PODMAN_CMD[@]}" image inspect "${PODMAN_RSPAMD_IMAGE_TAG}" --format '{{.Id}}')"
actual_digest="$("${PODMAN_CMD[@]}" image inspect "${PODMAN_RSPAMD_IMAGE_TAG}" --format '{{.Digest}}')"
actual_size="$("${PODMAN_CMD[@]}" image inspect "${PODMAN_RSPAMD_IMAGE_TAG}" --format '{{.Size}}')"
log "Built: tag=${PODMAN_RSPAMD_IMAGE_TAG} id=sha256:${actual_id} digest=${actual_digest} size=${actual_size}"

if [[ -f "$PODMAN_RSPAMD_IMAGE_LOCK" ]]; then
  rspamd_verify_image "${PODMAN_CMD[@]}"
else
  diff_sha="$(rootfs_diff_ids_sha256 "${PODMAN_CMD[@]}" "${PODMAN_RSPAMD_IMAGE_TAG}")"
  log "No image lock yet: ${PODMAN_RSPAMD_IMAGE_LOCK}"
  log "Record these values in a reviewed lock before publishing:"
  log "  PODMAN_RSPAMD_IMAGE_DIGEST=${actual_digest}"
  log "  PODMAN_RSPAMD_IMAGE_ID=sha256:${actual_id}"
  log "  PODMAN_RSPAMD_IMAGE_SIZE_BYTES=${actual_size}"
  log "  PODMAN_RSPAMD_RECIPE_SHA256=${recipe_sha}"
  log "  PODMAN_RSPAMD_CONTAINERFILE_SHA256=${cfile_sha}"
  log "  PODMAN_RSPAMD_ROOTFS_DIFF_IDS_SHA256=${diff_sha}"
fi
