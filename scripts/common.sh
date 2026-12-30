#!/usr/bin/env bash
# Shared constants and helpers for the podman-rspamd scripts.
# Source this file from bash scripts; do not execute it directly.
# shellcheck shell=bash

set -euo pipefail

: "${PROJECT_DIR:?PROJECT_DIR must be set before sourcing common.sh}"

PROJECT_REVISION="R04"
PODMAN_RSPAMD_VERSION="4.3.5-r04"
PROJECT_SOURCE_URL="https://github.com/ThiagoPedro/podman-rspamd"
PROJECT_DOCS_URL="${PROJECT_SOURCE_URL}/blob/main/README.md"

# Runtime paths (override only for testing/advanced use; the Quadlets mount
# %h/podman-rspamd, so scripts/install.sh requires the default state directory).
PODMAN_RSPAMD_HOME="${PODMAN_RSPAMD_HOME:-${HOME}/podman-rspamd}"
PODMAN_RSPAMD_QUADLET_DIR="${PODMAN_RSPAMD_QUADLET_DIR:-${HOME}/.config/containers/systemd}"
PODMAN_RSPAMD_DIST_DIR="${PODMAN_RSPAMD_DIST_DIR:-${HOME}/podman-rspamd-dist}"
PODMAN_RSPAMD_BACKUP_DIR="${PODMAN_RSPAMD_BACKUP_DIR:-${HOME}/podman-rspamd-backups}"

# Podman command prefix. PODMAN_RSPAMD_PODMAN may carry global options such as
# "--root DIR/storage --runroot DIR/run --storage-driver overlay" for isolated
# test storage; by default the current user's rootless Podman storage is used.
PODMAN_CMD=()
if [[ -n "${PODMAN_RSPAMD_PODMAN:-}" ]]; then
  read -r -a PODMAN_CMD <<<"${PODMAN_RSPAMD_PODMAN}"
else
  PODMAN_CMD=(podman)
fi

# Official upstream images, pinned by manifest digest (linux/amd64).
RSPAMD_VERSION="4.3.5"
RSPAMD_BASE_IMAGE="docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7"
REDIS_VERSION="8.12.2"
REDIS_IMAGE="docker.io/library/redis@sha256:2b35f3c18edf60c6c7ba74d3f1515c2bd975b1b7b67222d6f248f63bb123da7a"
DEBIAN_BASE_IMAGE="docker.io/library/debian:trixie-slim@sha256:110eb7328fd5fe79e6ffe98b9049db1d444f645f6978f5b3575aefdf998d4dea"

# Derived project image (metadata-only OCI derivative of RSPAMD_BASE_IMAGE).
PODMAN_RSPAMD_IMAGE_TAG="localhost/podman-rspamd:4.3.5-r04"
PODMAN_RSPAMD_BUILD_TIMESTAMP="1798416000"
PODMAN_RSPAMD_BUILD_TIME_UTC="2026-12-28T00:00:00Z"
PODMAN_RSPAMD_IMAGE_LOCK="${PROJECT_DIR}/images/rspamd/image.lock"
PODMAN_RSPAMD_ARCHIVE_NAME="podman-rspamd_4.3.5-r04_oci.tar"
RSPAMD_CONTAINERFILE="${PROJECT_DIR}/Containerfile"

# Homologated local Unbound image (preserved unchanged from the R02/R03 baseline).
UNBOUND_IMAGE_TAG="localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02"
# Revision embedded in the locked image recipe/labels. Do not bump it: it is
# part of UNBOUND_RECIPE_SHA256 and of the homologated image identity.
UNBOUND_IMAGE_REVISION="R02"
UNBOUND_BUILD_TIMESTAMP="1798416000"
UNBOUND_BUILD_TIME_UTC="2026-12-28T00:00:00Z"
UNBOUND_VERSION="1.26.3-0+deb13u1"
UNBOUND_DNS_ROOT_DATA_VERSION="2025080400~deb13u1"
UNBOUND_IMAGE_LOCK="${PROJECT_DIR}/images/unbound/image.lock"
UNBOUND_ARCHIVE_NAME="unbound_1.26.3-deb13u1-r02_oci.tar"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "Required command not found: $c"
  done
}

# Read a KEY=VALUE line from a lock file.
lock_value() {
  local file="$1" key="$2" value
  [[ -f "$file" ]] || return 1
  value="$(sed -n "s/^${key}=//p" "$file" | head -1)"
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}

lock_required() {
  local file="$1" key="$2" value
  value="$(lock_value "$file" "$key")" || die "Missing ${key} in ${file}"
  printf '%s\n' "$value"
}

# Recipe hash for the local Unbound OCI image. It must stay byte-compatible
# with the recipe hash embedded in the homologated image (revision R02).
unbound_recipe_sha256_from_files() {
  local cfile="$1" conf="$2" c_sha f_sha buildah_ver
  [[ -f "$cfile" && -f "$conf" ]] || return 1
  c_sha="$(sha256sum "$cfile" | awk '{print $1}')"
  f_sha="$(sha256sum "$conf" | awk '{print $1}')"
  buildah_ver="$(buildah --version 2>/dev/null | awk '{print $3}' || true)"
  printf 'revision=%s\nbase=%s\npackages=unbound=%s dns-root-data=%s\ncontainerfile_sha256=%s\nunbound_conf_sha256=%s\nbuildah=%s\ntimestamp=%s\n' \
    "$UNBOUND_IMAGE_REVISION" "$DEBIAN_BASE_IMAGE" "$UNBOUND_VERSION" "$UNBOUND_DNS_ROOT_DATA_VERSION" \
    "$c_sha" "$f_sha" "${buildah_ver:-unknown}" "$UNBOUND_BUILD_TIMESTAMP" \
    | sha256sum | awk '{print $1}'
}

unbound_recipe_sha256() {
  unbound_recipe_sha256_from_files "${1}/Containerfile" "${1}/unbound.conf"
}

# Recipe hash for the derived podman-rspamd image (Containerfile + pinned base
# + project version/revision + build timestamp + Buildah version).
rspamd_recipe_sha256_from_file() {
  local cfile="$1" c_sha buildah_ver
  [[ -f "$cfile" ]] || return 1
  c_sha="$(sha256sum "$cfile" | awk '{print $1}')"
  buildah_ver="$(buildah --version 2>/dev/null | awk '{print $3}' || true)"
  printf 'revision=%s\nbase=%s\nversion=%s\ncontainerfile_sha256=%s\nbuildah=%s\ntimestamp=%s\n' \
    "$PROJECT_REVISION" "$RSPAMD_BASE_IMAGE" "$PODMAN_RSPAMD_VERSION" "$c_sha" \
    "${buildah_ver:-unknown}" "$PODMAN_RSPAMD_BUILD_TIMESTAMP" \
    | sha256sum | awk '{print $1}'
}

unbound_image_ref() {
  printf 'localhost/rspamd-lab-unbound@%s\n' "$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_DIGEST)"
}

rspamd_image_ref() {
  printf 'localhost/podman-rspamd@%s\n' "$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
}

# SHA-256 of the ordered rootfs diff_ids list (proves layer identity).
rootfs_diff_ids_sha256() {
  local podman_args=("$@")
  local image="${podman_args[-1]}"
  local -a p=("${podman_args[@]:0:${#podman_args[@]}-1}")
  "${p[@]}" image inspect "$image" --format '{{json .RootFS}}' 2>/dev/null \
    | python3 -c 'import hashlib,json,sys; d=json.load(sys.stdin); layers=d.get("Layers") or []; print(hashlib.sha256("\n".join(layers).encode()).hexdigest())'
}

# Fail-closed verification of the derived podman-rspamd image against
# images/rspamd/image.lock and the current Containerfile.
# Usage: rspamd_verify_image <podman command> [podman global options ...]
rspamd_verify_image() {
  (($# >= 1)) || die "rspamd_verify_image: podman command required"
  local -a p=("$@")
  local lock="$PODMAN_RSPAMD_IMAGE_LOCK"
  local tag digest id size created ver rev base recipe cfile_sha buildah ts diff_sha
  local title description source_url docs_url vendor licenses
  tag="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_TAG)"
  digest="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_DIGEST)"
  id="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_ID)"
  size="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_SIZE_BYTES)"
  created="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_CREATED_UTC)"
  ver="$(lock_required "$lock" PODMAN_RSPAMD_IMAGE_VERSION)"
  rev="$(lock_required "$lock" PODMAN_RSPAMD_REVISION)"
  base="$(lock_required "$lock" PODMAN_RSPAMD_BASE_IMAGE)"
  recipe="$(lock_required "$lock" PODMAN_RSPAMD_RECIPE_SHA256)"
  cfile_sha="$(lock_required "$lock" PODMAN_RSPAMD_CONTAINERFILE_SHA256)"
  buildah="$(lock_required "$lock" PODMAN_RSPAMD_BUILDAH_VERSION)"
  ts="$(lock_required "$lock" PODMAN_RSPAMD_BUILD_TIMESTAMP)"
  diff_sha="$(lock_required "$lock" PODMAN_RSPAMD_ROOTFS_DIFF_IDS_SHA256)"
  title="$(lock_required "$lock" PODMAN_RSPAMD_TITLE)"
  description="$(lock_required "$lock" PODMAN_RSPAMD_DESCRIPTION)"
  source_url="$(lock_required "$lock" PODMAN_RSPAMD_SOURCE_URL)"
  docs_url="$(lock_required "$lock" PODMAN_RSPAMD_DOCS_URL)"
  vendor="$(lock_required "$lock" PODMAN_RSPAMD_VENDOR)"
  licenses="$(lock_required "$lock" PODMAN_RSPAMD_LICENSES)"

  # The lock must agree with the constants pinned in common.sh.
  [[ "$tag" == "$PODMAN_RSPAMD_IMAGE_TAG" ]] || die "image.lock tag ${tag} != common.sh ${PODMAN_RSPAMD_IMAGE_TAG}"
  [[ "$ver" == "$PODMAN_RSPAMD_VERSION" ]] || die "image.lock version ${ver} != common.sh ${PODMAN_RSPAMD_VERSION}"
  [[ "$rev" == "$PROJECT_REVISION" ]] || die "image.lock revision ${rev} != common.sh ${PROJECT_REVISION}"
  [[ "$base" == "$RSPAMD_BASE_IMAGE" ]] || die "image.lock base image ${base} != common.sh ${RSPAMD_BASE_IMAGE}"
  [[ "$ts" == "$PODMAN_RSPAMD_BUILD_TIMESTAMP" ]] || die "image.lock timestamp ${ts} != common.sh ${PODMAN_RSPAMD_BUILD_TIMESTAMP}"
  [[ "$created" == "$PODMAN_RSPAMD_BUILD_TIME_UTC" ]] || die "image.lock created ${created} != common.sh ${PODMAN_RSPAMD_BUILD_TIME_UTC}"
  [[ "$title" == "podman-rspamd" ]] || die "image.lock title '${title}' != podman-rspamd"
  [[ "$source_url" == "$PROJECT_SOURCE_URL" ]] || die "image.lock source URL '${source_url}' != ${PROJECT_SOURCE_URL}"
  [[ "$docs_url" == "$PROJECT_DOCS_URL" ]] || die "image.lock documentation URL '${docs_url}' != ${PROJECT_DOCS_URL}"
  [[ "$licenses" == "Apache-2.0" ]] || die "image.lock licenses '${licenses}' != Apache-2.0"

  # Current Containerfile must still be the locked recipe input.
  [[ -f "$RSPAMD_CONTAINERFILE" ]] || die "Missing Containerfile under ${PROJECT_DIR}"
  local src_cfile_sha src_recipe
  src_cfile_sha="$(sha256sum "$RSPAMD_CONTAINERFILE" | awk '{print $1}')"
  [[ "$src_cfile_sha" == "$cfile_sha" ]] || die "Containerfile ${src_cfile_sha} != lock ${cfile_sha}; review and relock in a new revision."
  src_recipe="$(rspamd_recipe_sha256_from_file "$RSPAMD_CONTAINERFILE")" || die "Failed to compute podman-rspamd recipe hash."
  [[ "$src_recipe" == "$recipe" ]] || die "Recipe hash from current Containerfile/buildah (${src_recipe}) != lock (${recipe}); review and relock in a new revision."
  [[ "$buildah" == "$(buildah --version 2>/dev/null | awk '{print $3}')" ]] || die "Buildah version $(buildah --version 2>/dev/null | awk '{print $3}') != locked ${buildah}."

  # Inspect the image in the selected Podman storage.
  local lock_id_hex info observed_id observed_digest arch os observed_size observed_created
  lock_id_hex="${id#sha256:}"
  info="$("${p[@]}" image inspect "$tag" --format '{{.Id}}|{{.Digest}}|{{.Architecture}}|{{.Os}}|{{.Size}}|{{.Created.Unix}}' 2>/dev/null || true)"
  [[ -n "$info" ]] || die "podman-rspamd image tag not found in selected Podman storage: ${tag}"
  IFS='|' read -r observed_id observed_digest arch os observed_size observed_created <<<"$info"
  [[ "$observed_id" == "$lock_id_hex" ]] || die "podman-rspamd image ID ${observed_id:-unknown} != locked ${id}."
  [[ "$observed_digest" == "$digest" ]] || die "podman-rspamd manifest digest ${observed_digest:-unknown} != locked ${digest}. If loaded from an OCI archive saved WITHOUT --uncompressed, Podman rewrote the manifest (gzip layers); re-export with scripts/export-image.sh (see docs/OCI_DISTRIBUTION.md)."
  [[ "$arch" == "amd64" ]] || die "podman-rspamd architecture '${arch}' != 'amd64'."
  [[ "$os" == "linux" ]] || die "podman-rspamd OS '${os}' != 'linux'."
  [[ "$observed_size" == "$size" ]] || die "podman-rspamd image size ${observed_size} != locked ${size}."
  [[ "$observed_created" == "$ts" ]] || die "podman-rspamd Created ${observed_created} != locked build timestamp ${ts} (${created})."

  local l_title l_desc l_ver l_rev l_created l_source l_docs l_vendor l_lic l_base l_recipe l_orev l_buildah l_pkgtag
  l_title="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.title"}}' 2>/dev/null || true)"
  l_desc="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.description"}}' 2>/dev/null || true)"
  l_ver="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.version"}}' 2>/dev/null || true)"
  l_rev="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.revision"}}' 2>/dev/null || true)"
  l_created="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.created"}}' 2>/dev/null || true)"
  l_source="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.source"}}' 2>/dev/null || true)"
  l_docs="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.documentation"}}' 2>/dev/null || true)"
  l_vendor="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.vendor"}}' 2>/dev/null || true)"
  l_lic="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.licenses"}}' 2>/dev/null || true)"
  l_base="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.github.thiagopedro.podman-rspamd.base-image"}}' 2>/dev/null || true)"
  l_recipe="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.github.thiagopedro.podman-rspamd.recipe-sha256"}}' 2>/dev/null || true)"
  l_orev="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.github.thiagopedro.podman-rspamd.revision"}}' 2>/dev/null || true)"
  l_buildah="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.buildah.version"}}' 2>/dev/null || true)"
  l_pkgtag="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "com.rspamd.pkg-tag"}}' 2>/dev/null || true)"
  [[ "$l_title" == "$title" ]] || die "Label title '${l_title}' != '${title}'."
  [[ "$l_desc" == "$description" ]] || die "Label description '${l_desc}' != locked description."
  [[ "$l_ver" == "$ver" ]] || die "Label version '${l_ver}' != '${ver}'."
  [[ "$l_rev" == "$rev" ]] || die "Label revision '${l_rev}' != '${rev}'."
  [[ "$l_created" == "$created" ]] || die "Label created '${l_created}' != '${created}'."
  [[ "$l_source" == "$source_url" ]] || die "Label source '${l_source}' != '${source_url}'."
  [[ "$l_docs" == "$docs_url" ]] || die "Label documentation '${l_docs}' != '${docs_url}'."
  [[ "$l_vendor" == "$vendor" ]] || die "Label vendor '${l_vendor}' != '${vendor}'."
  [[ "$l_lic" == "$licenses" ]] || die "Label licenses '${l_lic}' != '${licenses}'."
  [[ "$l_base" == "$base" ]] || die "Label base-image '${l_base}' != '${base}'."
  [[ "$l_recipe" == "$recipe" ]] || die "Label recipe '${l_recipe}' != '${recipe}'."
  [[ "$l_orev" == "$rev" ]] || die "Label project revision '${l_orev}' != '${rev}'."
  [[ "$l_buildah" == "$buildah" ]] || die "Label io.buildah.version '${l_buildah}' != '${buildah}'."
  [[ "$l_pkgtag" == "pkg-${RSPAMD_VERSION}-0-amd64" ]] || die "Upstream label com.rspamd.pkg-tag '${l_pkgtag}' unexpected."

  # Manifest annotations added by the OCI build for the FROM image.
  local ann_name ann_digest lock_ann_name lock_ann_digest
  lock_ann_name="$(lock_required "$lock" PODMAN_RSPAMD_BASE_ANNOTATION_NAME)"
  lock_ann_digest="$(lock_required "$lock" PODMAN_RSPAMD_BASE_ANNOTATION_DIGEST)"
  ann_name="$("${p[@]}" image inspect "$tag" --format '{{index .Annotations "org.opencontainers.image.base.name"}}' 2>/dev/null || true)"
  ann_digest="$("${p[@]}" image inspect "$tag" --format '{{index .Annotations "org.opencontainers.image.base.digest"}}' 2>/dev/null || true)"
  [[ "$ann_name" == "$lock_ann_name" ]] || die "Manifest base.name '${ann_name}' != locked '${lock_ann_name}'."
  [[ "$ann_digest" == "$lock_ann_digest" ]] || die "Manifest base.digest '${ann_digest}' != locked '${lock_ann_digest}'."
  [[ "$ann_digest" == "sha256:${base##*@sha256:}" ]] || die "Manifest base.digest '${ann_digest}' does not match base image ${base}."

  local observed_diff_sha
  observed_diff_sha="$("${p[@]}" image inspect "$tag" --format '{{json .RootFS}}' 2>/dev/null | python3 -c 'import hashlib,json,sys; d=json.load(sys.stdin); layers=d.get("Layers") or []; print(hashlib.sha256("\n".join(layers).encode()).hexdigest())')"
  [[ "$observed_diff_sha" == "$diff_sha" ]] || die "RootFS diff_ids hash ${observed_diff_sha} != locked ${diff_sha} (layers changed vs official base)."

  # The digest-pinned reference used by the Quadlet must resolve to the same image.
  local pinned_id
  pinned_id="$("${p[@]}" image inspect "localhost/podman-rspamd@${digest}" --format '{{.Id}}' 2>/dev/null || true)"
  [[ "$pinned_id" == "$lock_id_hex" ]] || die "Digest-pinned reference localhost/podman-rspamd@${digest} does not resolve to locked image ID ${id} (got '${pinned_id:-missing}')."

  log "podman-rspamd image verified: digest=${digest} id=sha256:${observed_id} arch=${arch} size=${observed_size} recipe=${l_recipe} (lock match)"
}

# Fail-closed verification of the local Unbound image against
# images/unbound/image.lock and the current sources (preserved R02/R03 image).
# Usage: unbound_verify_image <podman command> [podman global options ...]
unbound_verify_image() {
  (($# >= 1)) || die "unbound_verify_image: podman command required"
  local -a p=("$@")
  local lock="$UNBOUND_IMAGE_LOCK"
  local tag digest id size ts ver recipe cfile_sha conf_sha base buildah
  tag="$(lock_required "$lock" UNBOUND_IMAGE_TAG)"
  digest="$(lock_required "$lock" UNBOUND_IMAGE_DIGEST)"
  id="$(lock_required "$lock" UNBOUND_IMAGE_ID)"
  size="$(lock_required "$lock" UNBOUND_IMAGE_SIZE_BYTES)"
  ts="$(lock_required "$lock" UNBOUND_BUILD_TIMESTAMP)"
  ver="$(lock_required "$lock" UNBOUND_PACKAGE_UNBOUND)"
  recipe="$(lock_required "$lock" UNBOUND_RECIPE_SHA256)"
  cfile_sha="$(lock_required "$lock" UNBOUND_CONTAINERFILE_SHA256)"
  conf_sha="$(lock_required "$lock" UNBOUND_CONF_SHA256)"
  base="$(lock_required "$lock" UNBOUND_BASE_IMAGE)"
  buildah="$(lock_required "$lock" UNBOUND_BUILDAH_VERSION)"
  local lock_ts_utc
  lock_ts_utc="$(lock_required "$lock" UNBOUND_BUILD_TIME_UTC)"

  [[ "$tag" == "$UNBOUND_IMAGE_TAG" ]] || die "image.lock tag ${tag} != common.sh ${UNBOUND_IMAGE_TAG}"
  [[ "$base" == "$DEBIAN_BASE_IMAGE" ]] || die "image.lock base ${base} != common.sh ${DEBIAN_BASE_IMAGE}"
  [[ "$ver" == "$UNBOUND_VERSION" ]] || die "image.lock unbound package ${ver} != common.sh ${UNBOUND_VERSION}"
  [[ "$(lock_required "$lock" UNBOUND_PACKAGE_DNS_ROOT_DATA)" == "$UNBOUND_DNS_ROOT_DATA_VERSION" ]] || die "image.lock dns-root-data version mismatch."
  [[ "$ts" == "$UNBOUND_BUILD_TIMESTAMP" ]] || die "image.lock timestamp ${ts} != common.sh ${UNBOUND_BUILD_TIMESTAMP}"

  local src_cfile="$PROJECT_DIR/images/unbound/Containerfile"
  local src_conf="$PROJECT_DIR/config/unbound/unbound.conf"
  local src_cfile_sha src_conf_sha src_recipe
  [[ -f "$src_cfile" && -f "$src_conf" ]] || die "Missing Unbound image sources under ${PROJECT_DIR}"
  src_cfile_sha="$(sha256sum "$src_cfile" | awk '{print $1}')"
  src_conf_sha="$(sha256sum "$src_conf" | awk '{print $1}')"
  [[ "$src_cfile_sha" == "$cfile_sha" ]] || die "images/unbound/Containerfile ${src_cfile_sha} != lock ${cfile_sha}; review and relock in a new revision."
  [[ "$src_conf_sha" == "$conf_sha" ]] || die "config/unbound/unbound.conf ${src_conf_sha} != lock ${conf_sha}; review and relock in a new revision."
  src_recipe="$(unbound_recipe_sha256_from_files "$src_cfile" "$src_conf")" || die "Failed to compute Unbound recipe hash from project sources."
  [[ "$src_recipe" == "$recipe" ]] || die "Recipe hash from current sources/buildah (${src_recipe}) != lock (${recipe}); review and relock in a new revision."

  local info observed_id observed_digest arch os observed_size created_ts lock_id_hex
  lock_id_hex="${id#sha256:}"
  info="$("${p[@]}" image inspect "$tag" --format '{{.Id}}|{{.Digest}}|{{.Architecture}}|{{.Os}}|{{.Size}}|{{.Created.Unix}}' 2>/dev/null || true)"
  [[ -n "$info" ]] || die "Unbound image tag not found in selected Podman storage: ${tag}"
  IFS='|' read -r observed_id observed_digest arch os observed_size created_ts <<<"$info"
  [[ "$observed_id" == "$lock_id_hex" ]] || die "Unbound image ID ${observed_id:-unknown} != locked ${id}."
  [[ "$observed_digest" == "$digest" ]] || die "Unbound image manifest digest ${observed_digest:-unknown} != locked ${digest}. If loaded from an OCI archive saved WITHOUT --uncompressed, Podman rewrote the manifest (gzip layers); re-export with scripts/export-image.sh (see docs/OCI_DISTRIBUTION.md)."
  [[ "$arch" == "amd64" ]] || die "Unbound image architecture '${arch}' != 'amd64'."
  [[ "$os" == "linux" ]] || die "Unbound image OS '${os}' != 'linux'."
  [[ "$observed_size" == "$size" ]] || die "Unbound image size ${observed_size} != locked ${size}."
  [[ "$created_ts" == "$ts" ]] || die "Unbound image Created ${created_ts} != locked build timestamp ${ts} (${lock_ts_utc})."

  local l_recipe l_conf l_rev l_oci_rev l_ver l_title l_lic l_buildah pinned_id
  l_recipe="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.rspamd-lab.recipe-sha256"}}' 2>/dev/null || true)"
  l_conf="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.rspamd-lab.unbound-conf-sha256"}}' 2>/dev/null || true)"
  l_rev="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.rspamd-lab.revision"}}' 2>/dev/null || true)"
  l_oci_rev="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.revision"}}' 2>/dev/null || true)"
  l_ver="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.version"}}' 2>/dev/null || true)"
  l_title="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.title"}}' 2>/dev/null || true)"
  l_lic="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "org.opencontainers.image.licenses"}}' 2>/dev/null || true)"
  l_buildah="$("${p[@]}" image inspect "$tag" --format '{{index .Labels "io.buildah.version"}}' 2>/dev/null || true)"
  [[ "$l_recipe" == "$recipe" ]] || die "Unbound label io.rspamd-lab.recipe-sha256 '${l_recipe}' != locked recipe ${recipe}."
  [[ "$l_conf" == "$conf_sha" ]] || die "Unbound label io.rspamd-lab.unbound-conf-sha256 '${l_conf}' != locked config ${conf_sha}."
  [[ "$l_rev" == "$UNBOUND_IMAGE_REVISION" ]] || die "Unbound label io.rspamd-lab.revision '${l_rev}' != ${UNBOUND_IMAGE_REVISION}."
  [[ "$l_oci_rev" == "$UNBOUND_IMAGE_REVISION" ]] || die "Unbound label org.opencontainers.image.revision '${l_oci_rev}' != ${UNBOUND_IMAGE_REVISION}."
  [[ "$l_ver" == "$ver" ]] || die "Unbound label org.opencontainers.image.version '${l_ver}' != ${ver}."
  [[ "$l_title" == "rspamd-lab-unbound" ]] || die "Unbound label org.opencontainers.image.title '${l_title}' != rspamd-lab-unbound."
  [[ "$l_lic" == "BSD-3-Clause AND Debian" ]] || die "Unbound label org.opencontainers.image.licenses '${l_lic}' unexpected."
  [[ "$l_buildah" == "$buildah" ]] || die "Unbound label io.buildah.version '${l_buildah}' != locked ${buildah}."

  pinned_id="$("${p[@]}" image inspect "localhost/rspamd-lab-unbound@${digest}" --format '{{.Id}}' 2>/dev/null || true)"
  [[ "$pinned_id" == "$lock_id_hex" ]] || die "Digest-pinned reference localhost/rspamd-lab-unbound@${digest} does not resolve to locked image ID ${id} (got '${pinned_id:-missing}')."

  log "Unbound image verified: digest=${digest} id=sha256:${observed_id} arch=${arch} size=${observed_size} recipe=${l_recipe} (lock match)"
}

require_rootless_podman() {
  require_cmd podman systemctl python3
  local rootless cg
  rootless="$("${PODMAN_CMD[@]}" info --format '{{.Host.Security.Rootless}}' 2>/dev/null || true)"
  [[ "$rootless" == "true" ]] || die "Podman rootless=true is required (got: '${rootless:-unknown}')."
  cg="$("${PODMAN_CMD[@]}" info --format '{{.Host.CgroupManager}}/{{.Host.CgroupControllers}}' 2>/dev/null || true)"
  [[ "$cg" == systemd/*memory* ]] || die "systemd cgroup v2 manager with controllers is required (got: '${cg:-unknown}')."
}

require_native_fs() {
  local path="$1" fstype
  case "$path" in
    /mnt/*) die "Refusing runtime path on Windows mount: $path" ;;
  esac
  fstype="$(df -T "$path" 2>/dev/null | awk 'NR==2 {print $2}')"
  case "$fstype" in
    ""|9p|drvfs|cifs|vfat|ntfs|fuseblk) die "Runtime path must be on native Linux FS (got '$fstype' for $path)" ;;
  esac
}

ensure_pinned_image() {
  local ref="$1"
  if "${PODMAN_CMD[@]}" image exists "$ref" >/dev/null 2>&1; then
    log "Image present: $ref"
  else
    log "Pulling pinned image: $ref"
    "${PODMAN_CMD[@]}" pull --platform linux/amd64 "$ref"
  fi
}

# Wait until a container's Podman health status is "healthy".
wait_for_health() {
  local name="$1" timeout="${2:-90}" start=$SECONDS
  local health state
  while (( SECONDS - start < timeout )); do
    health="$("${PODMAN_CMD[@]}" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || true)"
    state="$("${PODMAN_CMD[@]}" inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)"
    if [[ "$health" == "healthy" ]]; then
      return 0
    fi
    if [[ "$state" == "exited" || "$state" == "dead" || "$state" == "stopped" ]]; then
      return 1
    fi
    sleep 2
  done
  return 1
}

container_health_summary() {
  local name state health
  for name in "$@"; do
    if "${PODMAN_CMD[@]}" container exists "$name" >/dev/null 2>&1; then
      state="$("${PODMAN_CMD[@]}" inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)"
      health="$("${PODMAN_CMD[@]}" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || true)"
      printf '%s: state=%s health=%s\n' "$name" "${state:-unknown}" "${health:-unknown}"
    else
      printf '%s: absent\n' "$name"
    fi
  done
}

CONTAINERS=(
  "podman-rspamd-rspamd"
  "podman-rspamd-redis"
  "podman-rspamd-unbound"
)
SECRETS=(
  "podman-rspamd-controller-auth"
  "podman-rspamd-redis-client-auth"
  "podman-rspamd-redis-server-auth"
)
VOLUMES=(
  "podman-rspamd-rspamd-data"
  "podman-rspamd-redis-data"
)
# R06 network topology:
#   podman-rspamd-net (10.222.0.0/24, external/NAT egress, DNS) -> Unbound, Rspamd
#   podman-rspamd-redis-net (10.222.1.0/24, Internal=true, no external route)
#       -> Rspamd + Redis only; Redis is attached exclusively to this network.
NETWORK="podman-rspamd-net"
NETWORK_SUBNET="10.222.0.0/24"
NETWORK_GATEWAY="10.222.0.1"
REDIS_NETWORK="podman-rspamd-redis-net"
REDIS_NETWORK_SUBNET="10.222.1.0/24"
REDIS_NETWORK_GATEWAY="10.222.1.1"
REDIS_NETWORK_REDIS_IP="10.222.1.2"
REDIS_NETWORK_RSPAMD_IP="10.222.1.3"
PROJECT_LABEL_KEY="io.github.thiagopedro.podman-rspamd.project"
REVISION_LABEL_KEY="io.github.thiagopedro.podman-rspamd.revision"
NETWORKS=(
  "$NETWORK"
  "$REDIS_NETWORK"
)
NETWORK_SUBNETS=(
  "$NETWORK_SUBNET"
  "$REDIS_NETWORK_SUBNET"
)
REDIS_NETWORK_QUADLET="podman-rspamd-redis-net.network"
QUADLET_FILES=(
  "podman-rspamd-net.network"
  "$REDIS_NETWORK_QUADLET"
  "podman-rspamd-rspamd-data.volume"
  "podman-rspamd-redis-data.volume"
  "podman-rspamd-unbound.container"
  "podman-rspamd-redis.container"
  "podman-rspamd-rspamd.container"
)
UNIT_SERVICES=(
  "podman-rspamd-rspamd.service"
  "podman-rspamd-redis.service"
  "podman-rspamd-unbound.service"
  "podman-rspamd-net-network.service"
  "podman-rspamd-redis-net-network.service"
  "podman-rspamd-rspamd-data-volume.service"
  "podman-rspamd-redis-data-volume.service"
)

# Expected project network specifications (consumed by the fail-closed Python
# preflight helpers below). Any error in list/inspect or any divergence refuses.
project_networks_spec_json() {
  printf '[{"name":"%s","subnet":"%s","gateway":"%s","internal":false},{"name":"%s","subnet":"%s","gateway":"%s","internal":true}]' \
    "$NETWORK" "$NETWORK_SUBNET" "$NETWORK_GATEWAY" \
    "$REDIS_NETWORK" "$REDIS_NETWORK_SUBNET" "$REDIS_NETWORK_GATEWAY"
}

# Validate one network inspect JSON object (passed in R06_NET_JSON, because
# this python helper uses stdin for its own heredoc) against the exact expected
# identity/config for <name>. Prints a refusal reason and returns non-zero on
# any mismatch, inspection shape error, or foreign identity.
network_json_matches_expected() {
  local name="$1"
  R06_NET_NAME="$name" \
  R06_NET_SPEC="$(project_networks_spec_json)" \
  R06_PROJECT_LABEL_KEY="$PROJECT_LABEL_KEY" \
  R06_REVISION_LABEL_KEY="$REVISION_LABEL_KEY" \
  R06_PROJECT_REVISION="$PROJECT_REVISION" \
  python3 - <<'PY'
import ipaddress, json, os, sys

name = os.environ["R06_NET_NAME"]
specs = {s["name"]: s for s in json.loads(os.environ["R06_NET_SPEC"])}
if name not in specs:
    print(f"unexpected project network name: {name}")
    sys.exit(1)
spec = specs[name]
raw = os.environ.get("R06_NET_JSON", "")
try:
    data = json.loads(raw)
except Exception as exc:
    print(f"invalid JSON from podman network inspect {name}: {exc}")
    sys.exit(1)
if isinstance(data, list):
    if len(data) != 1:
        print(f"expected exactly one network object for {name}, got {len(data)}")
        sys.exit(1)
    net = data[0]
elif isinstance(data, dict):
    net = data
else:
    print(f"invalid network inspect shape for {name}")
    sys.exit(1)
problems = []
if net.get("name") != name:
    problems.append(f"name={net.get('name')!r} expected {name!r}")
if net.get("driver") != "bridge":
    problems.append(f"driver={net.get('driver')!r} expected 'bridge'")
if bool(net.get("internal", False)) is not bool(spec["internal"]):
    problems.append(f"internal={net.get('internal')!r} expected {spec['internal']!r}")
labels = net.get("labels") or {}
if labels.get(os.environ["R06_PROJECT_LABEL_KEY"]) != "podman-rspamd":
    problems.append("missing/foreign project label")
if labels.get(os.environ["R06_REVISION_LABEL_KEY"]) != os.environ["R06_PROJECT_REVISION"]:
    problems.append("missing/foreign project revision label")
subnets = net.get("subnets") or []
if len(subnets) != 1 or not isinstance(subnets[0], dict):
    problems.append(f"expected exactly one subnet, got {subnets!r}")
else:
    try:
        got = ipaddress.ip_network(str(subnets[0].get("subnet", "")), strict=False)
        exp = ipaddress.ip_network(spec["subnet"], strict=False)
        if got != exp:
            problems.append(f"subnet={got} expected {exp}")
    except Exception as exc:
        problems.append(f"invalid subnet {subnets[0].get('subnet')!r}: {exc}")
    if str(subnets[0].get("gateway", "")) != spec["gateway"]:
        problems.append(f"gateway={subnets[0].get('gateway')!r} expected {spec['gateway']!r}")
if net.get("ipv6_enabled"):
    problems.append("unexpected IPv6 enabled on IPv4-only project network")
if problems:
    print(f"{name}: " + "; ".join(problems))
    sys.exit(1)
PY
}

# Full fail-closed preflight used by install.sh/start.sh before any mutation:
# - every existing project network must match its exact identity/config;
# - every other Podman network must not overlap either project subnet;
# - host IPv4 routes must not overlap either project subnet;
# - any list/inspect/route-parse error refuses (errors are never treated as absence).
validate_project_networks_preflight() {
  R06_NET_SPEC="$(project_networks_spec_json)" \
  R06_PROJECT_LABEL_KEY="$PROJECT_LABEL_KEY" \
  R06_REVISION_LABEL_KEY="$REVISION_LABEL_KEY" \
  R06_PROJECT_REVISION="$PROJECT_REVISION" \
  python3 - "${PODMAN_CMD[@]}" <<'PY'
import ipaddress, json, os, subprocess, sys

podman = list(sys.argv[1:])
if not podman:
    print("REFUSED: empty Podman command")
    sys.exit(1)
specs = json.loads(os.environ["R06_NET_SPEC"])
expected = {s["name"]: s for s in specs}

def fail(msg):
    print(msg)
    sys.exit(1)

def run(args):
    try:
        r = subprocess.run(podman + args, capture_output=True, text=True)
    except FileNotFoundError as exc:
        fail(f"network preflight command not found: {args[0] if args else 'podman'}: {exc}")
    return r.returncode, r.stdout, r.stderr.strip()

rc, out, err = run(["network", "ls", "--format", "{{.Name}}"])
if rc != 0:
    fail(f"podman network ls failed (rc={rc}): {err or out.strip()}")
names = [line.strip() for line in out.splitlines() if line.strip()]
networks = {}
for name in names:
    rc, jout, jerr = run(["network", "inspect", name])
    if rc != 0:
        fail(f"podman network inspect failed for {name} (rc={rc}): {jerr or jout.strip()}")
    try:
        data = json.loads(jout)
    except Exception as exc:
        fail(f"invalid JSON from podman network inspect {name}: {exc}")
    if not isinstance(data, list) or len(data) != 1 or not isinstance(data[0], dict):
        fail(f"unexpected inspect shape for network {name}")
    networks[name] = data[0]

validated_project = set()
all_targets = [ipaddress.ip_network(s["subnet"], strict=False) for s in specs]
for name, spec in expected.items():
    if name not in networks:
        continue
    net = networks[name]
    problems = []
    if net.get("name") != name:
        problems.append(f"name={net.get('name')!r}")
    if net.get("driver") != "bridge":
        problems.append(f"driver={net.get('driver')!r} expected 'bridge'")
    if bool(net.get("internal", False)) is not bool(spec["internal"]):
        problems.append(f"internal={net.get('internal')!r} expected {spec['internal']!r}")
    labels = net.get("labels") or {}
    if labels.get(os.environ["R06_PROJECT_LABEL_KEY"]) != "podman-rspamd":
        problems.append("missing/foreign project label")
    if labels.get(os.environ["R06_REVISION_LABEL_KEY"]) != os.environ["R06_PROJECT_REVISION"]:
        problems.append("missing/foreign project revision label")
    subs = net.get("subnets") or []
    if len(subs) != 1 or not isinstance(subs[0], dict):
        problems.append(f"expected exactly one subnet, got {subs!r}")
    else:
        try:
            got = ipaddress.ip_network(str(subs[0].get("subnet", "")), strict=False)
            exp = ipaddress.ip_network(spec["subnet"], strict=False)
            if got != exp:
                problems.append(f"subnet={got} expected {exp}")
        except Exception as exc:
            problems.append(f"invalid subnet {subs[0].get('subnet')!r}: {exc}")
        if str(subs[0].get("gateway", "")) != spec["gateway"]:
            problems.append(f"gateway={subs[0].get('gateway')!r} expected {spec['gateway']!r}")
    if net.get("ipv6_enabled"):
        problems.append("unexpected IPv6 enabled on IPv4-only project network")
    if problems:
        fail(f"existing project network '{name}' diverges from R06 identity/config: " + "; ".join(problems))
    validated_project.add(name)

for name, net in networks.items():
    if name in validated_project:
        continue
    subs = net.get("subnets") or []
    for s in subs:
        raw_sub = s.get("subnet") if isinstance(s, dict) else s
        if not raw_sub:
            continue
        try:
            net_obj = ipaddress.ip_network(str(raw_sub), strict=False)
        except Exception as exc:
            fail(f"invalid subnet {raw_sub!r} reported for network '{name}': {exc}")
        for target in all_targets:
            if net_obj.overlaps(target):
                fail(f"Podman network '{name}' subnet {net_obj} overlaps project subnet {target}")

try:
    r = subprocess.run(["ip", "-j", "-4", "route", "show", "table", "all"], capture_output=True, text=True)
except FileNotFoundError as exc:
    fail(f"host IPv4 route inspection command not found: {exc}")
if r.returncode != 0:
    fail(f"host IPv4 route inspection failed (rc={r.returncode}): {r.stderr.strip()}")
try:
    routes = json.loads(r.stdout or "[]")
except Exception as exc:
    fail(f"invalid JSON from host IPv4 route inspection: {exc}")
if not isinstance(routes, list):
    fail("unexpected host IPv4 route inspection shape")
for route in routes:
    if not isinstance(route, dict):
        fail("unexpected host IPv4 route entry")
    dst = str(route.get("dst", "default"))
    if dst == "default":
        continue
    try:
        net_obj = ipaddress.ip_network(dst, strict=False)
    except Exception as exc:
        fail(f"invalid host route destination {dst!r}: {exc}")
    for target in all_targets:
        if net_obj.overlaps(target):
            fail(f"host route {net_obj} overlaps project subnet {target}")

existing = ", ".join(sorted(validated_project)) if validated_project else "none"
print(f"NETWORK_PREFLIGHT_OK existing_project_networks={existing} target_subnets={','.join(str(x) for x in all_targets)}")
PY
}

# Profiles: deployment (default), lab (tests only), stateless (opt-in variant
# of deployment with ephemeral /var/lib/rspamd and Redis-backed dynamic state).
# R05/R05.1 installs record the selected profile in INSTALL_PROFILE (0600,
# strict value). R04.1 legacy installs have no marker; that shape is accepted
# only when it is unambiguously the legacy layout (config/secrets + legacy
# Quadlets, no stateless markers). An invalid/unreadable/ambiguous marker is
# always a hard error before any destructive or state-changing operation.
PROFILE_MARKER_NAME="INSTALL_PROFILE"
SOLO_PROFILE_NAMES="deployment lab stateless"

valid_profile_name() {
  case "${1:-}" in
    deployment|lab|stateless) return 0 ;;
    *) return 1 ;;
  esac
}

profile_repair_hint() {
  cat >&2 <<'EOF'
Repair guidance (non-destructive; volumes are never deleted here):
  1. Stop the stack: bash scripts/stop.sh
  2. Inspect the state without changing it:
       ls -la ~/podman-rspamd
       cat ~/podman-rspamd/INSTALL_PROFILE
       ls -la ~/.config/containers/systemd/podman-rspamd-*
       ls -la ~/podman-rspamd/config/rspamd/local.d
  3. If the marker is unreadable, fix its permissions (chmod 0600) and retry.
  4. If the marker is missing/corrupted, determine the installed profile from
     the Quadlet mount (/var/lib/rspamd tmpfs => stateless; named volume
     podman-rspamd-rspamd-data => deployment/lab) and the local.d files
     (dynconf.conf/history_redis.conf/worker-hs_helper.inc => stateless).
     Then rewrite ONLY ~/podman-rspamd/INSTALL_PROFILE with the matching
     profile name, or restore the state from a verified backup.
  5. If Quadlet, config and marker disagree, run scripts/install.sh with an
     explicit PODMAN_RSPAMD_PROFILE after verifying the stack is stopped and
     the data volumes needed by that profile are intact. Do not remove data
     volumes to "fix" a metadata problem.
EOF
}

profile_marker_path() {
  printf '%s\n' "${PODMAN_RSPAMD_HOME}/${PROFILE_MARKER_NAME}"
}

# Print the strictly validated marker value. Returns 3 when the marker is
# absent; dies (non-zero) for symlink, unreadable, empty or invalid content.
read_profile_marker() {
  local marker raw p
  marker="$(profile_marker_path)"
  if [[ -L "$marker" ]]; then
    printf 'ERROR: Profile marker %s is a symlink; refusing ambiguous install state.\n' "$marker" >&2
    profile_repair_hint
    exit 1
  fi
  if [[ ! -e "$marker" ]]; then
    return 3
  fi
  if [[ ! -f "$marker" ]]; then
    printf 'ERROR: Profile marker %s is not a regular file; refusing ambiguous install state.\n' "$marker" >&2
    profile_repair_hint
    exit 1
  fi
  if [[ ! -r "$marker" ]]; then
    printf 'ERROR: Profile marker %s is not readable; refusing to guess the profile.\n' "$marker" >&2
    profile_repair_hint
    exit 1
  fi
  if ! raw="$(cat -- "$marker"; printf x)"; then
    printf 'ERROR: Profile marker %s could not be read; refusing to guess the profile.\n' "$marker" >&2
    profile_repair_hint
    exit 1
  fi
  raw="${raw%x}"
  case "$raw" in
    deployment|lab|stateless|deployment$'\n'|lab$'\n'|stateless$'\n') ;;
    *)
      printf 'ERROR: Invalid profile marker %s (expected exactly deployment, lab or stateless).\n' "$marker" >&2
      profile_repair_hint
      exit 1
      ;;
  esac
  p="${raw%$'\n'}"
  valid_profile_name "$p" || {
    printf 'ERROR: Invalid profile marker value in %s.\n' "$marker" >&2
    profile_repair_hint
    exit 1
  }
  printf '%s\n' "$p"
}

profile_uses_rspamd_volume() {
  local profile="${1:-}"
  if [[ -z "$profile" ]]; then
    profile="$(resolve_installed_profile)" || exit $?
  fi
  valid_profile_name "$profile" || { printf 'ERROR: invalid profile: %s\n' "$profile" >&2; exit 1; }
  [[ "$profile" != "stateless" ]]
}

profile_volumes() {
  local profile="${1:-}"
  if [[ -z "$profile" ]]; then
    profile="$(resolve_installed_profile)" || exit $?
  fi
  valid_profile_name "$profile" || { printf 'ERROR: invalid profile: %s\n' "$profile" >&2; exit 1; }
  if profile_uses_rspamd_volume "$profile"; then
    printf '%s\n' "podman-rspamd-rspamd-data" "podman-rspamd-redis-data"
  else
    printf '%s\n' "podman-rspamd-redis-data"
  fi
}

# Populate the named array with the volumes belonging to a validated profile
# (no process substitution, so errors are not hidden).
profile_volumes_into() {
  local profile="$1" array_name="$2"
  local -n _pv_out="$array_name"
  local line
  local -a _vals=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && _vals+=("$line")
  done <<<"$(profile_volumes "$profile")"
  ((${#_vals[@]} > 0)) || { printf 'ERROR: could not resolve volumes for profile %s\n' "$profile" >&2; exit 1; }
  _pv_out=("${_vals[@]}")
}

quadlet_rspamd_variant() {
  local qf="${PODMAN_RSPAMD_QUADLET_DIR}/podman-rspamd-rspamd.container"
  if [[ -L "$qf" || -e "$qf" ]]; then
    [[ -f "$qf" && -r "$qf" ]] || { printf 'unreadable\n'; return 0; }
    if grep -Fq 'type=tmpfs,destination=/var/lib/rspamd' "$qf"; then
      printf 'stateless\n'
    elif grep -Fq -- '-v podman-rspamd-rspamd-data:/var/lib/rspamd' "$qf" \
      || grep -Fq -- 'Volume=podman-rspamd-rspamd-data.volume:/var/lib/rspamd' "$qf" \
      || grep -Fq -- 'Volume=podman-rspamd-rspamd-data:/var/lib/rspamd' "$qf"; then
      printf 'legacy\n'
    else
      printf 'unknown\n'
    fi
  else
    printf 'absent\n'
  fi
}

profile_problem_die() {
  printf 'ERROR: %s\n' "$1" >&2
  profile_repair_hint
  exit 1
}

# Verify that the state directory config, Quadlet files and (when present)
# the Rspamd container mounts agree with the declared profile.
profile_validate_state_consistency() {
  local profile="$1" variant qdir="${PODMAN_RSPAMD_QUADLET_DIR}" qf f
  local -a stateless_files=("dynconf.conf" "history_redis.conf" "worker-hs_helper.inc")
  valid_profile_name "$profile" || profile_problem_die "Invalid profile '${profile}'."

  if [[ -d "$PODMAN_RSPAMD_HOME" ]]; then
    [[ -d "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d" ]] \
      || profile_problem_die "Profile '${profile}' is declared but ${PODMAN_RSPAMD_HOME}/config/rspamd/local.d is missing."
    [[ -d "${PODMAN_RSPAMD_HOME}/secrets" ]] \
      || profile_problem_die "Profile '${profile}' is declared but ${PODMAN_RSPAMD_HOME}/secrets is missing."
    if [[ "$profile" == "stateless" ]]; then
      for f in "${stateless_files[@]}"; do
        [[ -f "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/${f}" && -r "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/${f}" ]] \
          || profile_problem_die "Profile marker says stateless but local.d/${f} is missing or unreadable."
      done
    else
      for f in "${stateless_files[@]}"; do
        [[ ! -e "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/${f}" ]] \
          || profile_problem_die "Profile marker says ${profile} but local.d/${f} (stateless-only) is present."
      done
    fi
  fi

  variant="$(quadlet_rspamd_variant)"
  case "$variant" in
    stateless)
      [[ "$profile" == "stateless" ]] \
        || profile_problem_die "Quadlet ${qdir}/podman-rspamd-rspamd.container is the stateless tmpfs variant but the profile is '${profile}'."
      [[ ! -e "${qdir}/podman-rspamd-rspamd-data.volume" ]] \
        || profile_problem_die "Stateless profile has a stray podman-rspamd-rspamd-data.volume Quadlet."
      ;;
    legacy)
      [[ "$profile" != "stateless" ]] \
        || profile_problem_die "Profile marker says stateless but the installed Rspamd Quadlet mounts podman-rspamd-rspamd-data."
      [[ -e "${qdir}/podman-rspamd-rspamd-data.volume" ]] \
        || profile_problem_die "Legacy Rspamd Quadlet is installed without podman-rspamd-rspamd-data.volume Quadlet."
      ;;
    absent)
      if [[ "$profile" == "stateless" && -e "${qdir}/podman-rspamd-rspamd-data.volume" ]]; then
        profile_problem_die "Stateless profile has a stray podman-rspamd-rspamd-data.volume Quadlet."
      fi
      if [[ "$profile" != "stateless" ]] && find "$qdir" -maxdepth 1 -name 'podman-rspamd-*' -print -quit 2>/dev/null | grep -q .; then
        profile_problem_die "Rspamd Quadlet is missing while other project Quadlet files exist in ${qdir}."
      fi
      ;;
    *)
      profile_problem_die "Installed Rspamd Quadlet in ${qdir} has an unrecognized mount layout."
      ;;
  esac

  # If the Rspamd container exists, its /var/lib/rspamd mount must match too.
  # Podman reports tmpfs mounts (--mount type=tmpfs) in HostConfig.Tmpfs, not
  # in .Mounts; named volumes appear in .Mounts with Type=volume.
  if command -v "${PODMAN_CMD[0]}" >/dev/null 2>&1; then
    if "${PODMAN_CMD[@]}" container exists podman-rspamd-rspamd >/dev/null 2>&1; then
      local mounts tmpfs
      if ! mounts="$("${PODMAN_CMD[@]}" inspect podman-rspamd-rspamd --format '{{range .Mounts}}{{.Type}}={{.Destination}} {{end}}' 2>/dev/null)"; then
        profile_problem_die "Could not inspect existing Rspamd container mounts to validate profile '${profile}'."
      fi
      if ! tmpfs="$("${PODMAN_CMD[@]}" inspect podman-rspamd-rspamd --format '{{json .HostConfig.Tmpfs}}' 2>/dev/null)"; then
        profile_problem_die "Could not inspect existing Rspamd container tmpfs configuration to validate profile '${profile}'."
      fi
      if [[ "$profile" == "stateless" ]]; then
        [[ "$tmpfs" == *'"/var/lib/rspamd"'* && "$mounts" != *"volume=/var/lib/rspamd"* ]] \
          || profile_problem_die "Profile marker says stateless but existing Rspamd container does not have a tmpfs (or has a volume) at /var/lib/rspamd."
      else
        [[ "$mounts" == *"volume=/var/lib/rspamd"* && "$tmpfs" != *'"/var/lib/rspamd"'* ]] \
          || profile_problem_die "Profile '${profile}' expects a named volume (and no tmpfs) at /var/lib/rspamd but the existing container mount differs."
      fi
    fi
  fi
}

# Resolve the installed profile strictly. Prints the profile on success.
# - returns 0 with validated profile (marker or proven legacy R04.1 deployment)
# - returns 4 when there is no marker AND no state directory (possibly fresh)
# - dies non-zero on invalid/unreadable marker, ambiguous absence, or
#   inconsistent state/Quadlets.
# Sets RESOLVED_PROFILE_SOURCE to marker|legacy-r04.1|absent.
resolve_installed_profile() {
  local marker p variant qdir="${PODMAN_RSPAMD_QUADLET_DIR}" found_quadlet=0
  marker="$(profile_marker_path)"
  RESOLVED_PROFILE_SOURCE=""
  if [[ -L "$marker" || -e "$marker" ]]; then
    p="$(read_profile_marker)" || exit $?
    profile_validate_state_consistency "$p"
    RESOLVED_PROFILE_SOURCE="marker"
    printf '%s\n' "$p"
    return 0
  fi

  if [[ -d "$PODMAN_RSPAMD_HOME" ]]; then
    # Marker absent with state present: accept ONLY the proven legacy R04.1
    # layout (no stateless-only files, legacy/absent Quadlets, no tmpfs mount).
    [[ -d "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d" && -d "${PODMAN_RSPAMD_HOME}/secrets" ]] \
      || profile_problem_die "Profile marker ${marker} is absent and the state directory is incomplete; refusing to guess the installation revision."
    local f
    for f in dynconf.conf history_redis.conf worker-hs_helper.inc; do
      [[ ! -e "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/${f}" ]] \
        || profile_problem_die "Profile marker ${marker} is absent but stateless configuration local.d/${f} exists; this is not a provable R04.1 legacy install."
    done
    variant="$(quadlet_rspamd_variant)"
    case "$variant" in
      legacy) ;;
      absent)
        # Accept a restored R04.1 state without installed Quadlets only when
        # no project Quadlet exists at all; otherwise the state is ambiguous.
        if find "$qdir" -maxdepth 1 -name 'podman-rspamd-*' -print -quit 2>/dev/null | grep -q .; then
          profile_problem_die "Profile marker ${marker} is absent and the Rspamd Quadlet is missing while other Quadlet files exist."
        fi
        ;;
      stateless)
        profile_problem_die "Profile marker ${marker} is absent but the installed Rspamd Quadlet is the stateless tmpfs variant."
        ;;
      *)
        profile_problem_die "Profile marker ${marker} is absent and the Rspamd Quadlet layout is unrecognized."
        ;;
    esac
    if [[ -d "$qdir" ]]; then
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        found_quadlet=1
        if grep -Fq 'type=tmpfs,destination=/var/lib/rspamd' "$f" 2>/dev/null; then
          profile_problem_die "Profile marker ${marker} is absent but a stateless tmpfs Quadlet is installed (${f})."
        fi
      done < <(find "$qdir" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null)
      if (( ! found_quadlet )) && [[ "$variant" != "absent" ]]; then
        profile_problem_die "Profile marker ${marker} is absent and Quadlet state is inconsistent."
      fi
    fi
    if command -v "${PODMAN_CMD[0]}" >/dev/null 2>&1; then
      if "${PODMAN_CMD[@]}" container exists podman-rspamd-rspamd >/dev/null 2>&1; then
        local mounts tmpfs
        if ! mounts="$("${PODMAN_CMD[@]}" inspect podman-rspamd-rspamd --format '{{range .Mounts}}{{.Type}}={{.Destination}} {{end}}' 2>/dev/null)"; then
          profile_problem_die "Profile marker ${marker} is absent and the existing Rspamd container mounts could not be inspected."
        fi
        if ! tmpfs="$("${PODMAN_CMD[@]}" inspect podman-rspamd-rspamd --format '{{json .HostConfig.Tmpfs}}' 2>/dev/null)"; then
          profile_problem_die "Profile marker ${marker} is absent and the existing Rspamd container tmpfs configuration could not be inspected."
        fi
        if [[ "$mounts" == *"tmpfs=/var/lib/rspamd"* || "$tmpfs" == *'"/var/lib/rspamd"'* ]]; then
          profile_problem_die "Profile marker ${marker} is absent but the existing Rspamd container uses tmpfs at /var/lib/rspamd (R05/R05.1 stateless install missing its marker)."
        fi
      fi
    fi
    RESOLVED_PROFILE_SOURCE="legacy-r04.1"
    printf 'deployment\n'
    return 0
  fi

  RESOLVED_PROFILE_SOURCE="absent"
  return 4
}
