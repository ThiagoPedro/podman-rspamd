#!/usr/bin/env bash
# Build the local OCI Unbound image (preserved R02/R03 recipe) on the native
# Linux filesystem, rootless, pull-never, OCI format. A rebuild is only
# expected to succeed when it reproduces the locked digest; otherwise this
# script fails closed (relock is a reviewed operation for a new revision).
set -euo pipefail
umask 022
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; build rootless."
require_rootless_podman
require_cmd buildah sha256sum python3
[[ -f "${PROJECT_DIR}/images/unbound/Containerfile" ]] || die "Missing images/unbound/Containerfile"
[[ -f "${PROJECT_DIR}/config/unbound/unbound.conf" ]] || die "Missing config/unbound/unbound.conf"
[[ "$PODMAN_RSPAMD_HOME" != /mnt/* ]] || die "PODMAN_RSPAMD_HOME must be on the native Linux filesystem."
install -d -m 0755 "$PODMAN_RSPAMD_HOME"
require_native_fs "$PODMAN_RSPAMD_HOME"

ensure_pinned_image "$DEBIAN_BASE_IMAGE"

install -d -m 0755 "${PODMAN_RSPAMD_HOME}/images/unbound"
install -m 0644 "${PROJECT_DIR}/images/unbound/Containerfile" "${PODMAN_RSPAMD_HOME}/images/unbound/Containerfile"
install -m 0644 "${PROJECT_DIR}/config/unbound/unbound.conf" "${PODMAN_RSPAMD_HOME}/images/unbound/unbound.conf"

ctx="${PODMAN_RSPAMD_HOME}/images/unbound"
conf_sha="$(sha256sum "${ctx}/unbound.conf" | awk '{print $1}')"
containerfile_sha="$(sha256sum "${ctx}/Containerfile" | awk '{print $1}')"
recipe_sha="$(unbound_recipe_sha256 "$ctx")"

log "Building Unbound OCI image: ${UNBOUND_IMAGE_TAG}"
log "  base=${DEBIAN_BASE_IMAGE}"
log "  packages=unbound=${UNBOUND_VERSION} dns-root-data=${UNBOUND_DNS_ROOT_DATA_VERSION}"
log "  containerfile_sha256=${containerfile_sha} unbound_conf_sha256=${conf_sha}"
log "  recipe_sha256=${recipe_sha} timestamp=${UNBOUND_BUILD_TIMESTAMP}"

"${PODMAN_CMD[@]}" build --format oci --platform linux/amd64 --pull-never \
  --timestamp "${UNBOUND_BUILD_TIMESTAMP}" \
  --build-arg "UNBOUND_CONF_SHA256=${conf_sha}" \
  --build-arg "RSPAMD_LAB_RECIPE_SHA256=${recipe_sha}" \
  --build-arg "RSPAMD_LAB_REVISION=${UNBOUND_IMAGE_REVISION}" \
  -f "${ctx}/Containerfile" \
  -t "${UNBOUND_IMAGE_TAG}" "${ctx}"

actual_id="$("${PODMAN_CMD[@]}" image inspect "${UNBOUND_IMAGE_TAG}" --format '{{.Id}}')"
actual_digest="$("${PODMAN_CMD[@]}" image inspect "${UNBOUND_IMAGE_TAG}" --format '{{.Digest}}')"
log "Unbound image built: ${UNBOUND_IMAGE_TAG} id=sha256:${actual_id} digest=${actual_digest}"

if [[ -f "$UNBOUND_IMAGE_LOCK" ]]; then
  expected_digest="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_DIGEST)"
  expected_recipe="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_RECIPE_SHA256)"
  [[ "$recipe_sha" == "$expected_recipe" ]] || die "Recipe hash differs from homologated lock (${recipe_sha} != ${expected_recipe}); review inputs and update image.lock in a new revision."
  if [[ "$actual_digest" != "$expected_digest" ]]; then
    if [[ "${UNBOUND_ALLOW_NEW_DIGEST:-0}" == "1" ]]; then
      log "WARNING: rebuilt digest ${actual_digest} differs from lock ${expected_digest}; UNBOUND_ALLOW_NEW_DIGEST=1 set for a reviewed new lock."
    else
      die "Rebuilt digest ${actual_digest} differs from homologated lock ${expected_digest} (rebuilds are not bit-identical). Keep the homologated image/archive or relock in a new reviewed revision (UNBOUND_ALLOW_NEW_DIGEST=1)."
    fi
  else
    unbound_verify_image "${PODMAN_CMD[@]}"
  fi
else
  log "No image lock yet; record digest=${actual_digest} and recipe=${recipe_sha} in images/unbound/image.lock."
fi
