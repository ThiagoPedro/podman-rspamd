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
NETWORK="podman-rspamd-net"
QUADLET_FILES=(
  "podman-rspamd-net.network"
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
  "podman-rspamd-rspamd-data-volume.service"
  "podman-rspamd-redis-data-volume.service"
)
