#!/usr/bin/env bash
# Consistent backup of the podman-rspamd data volumes and local state
# (configuration + secrets + INSTALL_PROFILE marker). Stop the stack first:
# scripts/stop.sh.
# The backup directory is created with mode 0700 because it contains secrets.
# New backups use the verified R05.1 format: MANIFEST.sha256 covers the volume
# archives, state-config-secrets.tar.gz AND BACKUP_INFO.txt; BACKUP_INFO.txt
# records profile/volume inventory and the state archive carries the marker.
# SHA-256 detects corruption/inconsistency when the manifest is trusted; it is
# not a signature/authenticity guarantee against deliberate tampering.
# Usage: scripts/backup.sh [--output DIR]
# Default output: $PODMAN_RSPAMD_BACKUP_DIR/backup-<UTC timestamp>
set -euo pipefail
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

OUTPUT=""
while (($#)); do
  case "$1" in
    --output) [[ $# -ge 2 ]] || die "--output requires a directory"; OUTPUT="$2"; shift 2 ;;
    *) die "Usage: $0 [--output DIR]" ;;
  esac
done

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman is rootless."
require_rootless_podman
require_cmd python3 sha256sum tar install
OUTPUT="${OUTPUT:-${PODMAN_RSPAMD_BACKUP_DIR}/backup-$(date -u +%Y%m%dT%H%M%SZ)}"
[[ "$OUTPUT" != *$'\n'* ]] || die "Invalid output path."
[[ ! -e "$OUTPUT" ]] || die "Backup directory already exists: $OUTPUT"

# Validate profile marker/config/Quadlet/container consistency BEFORE creating
# any output or exporting data.
PROFILE="$(resolve_installed_profile)" || {
  rc=$?
  if [[ "$rc" -eq 4 ]]; then
    die "No installation found at ${PODMAN_RSPAMD_HOME}; run scripts/install.sh first."
  fi
  exit "$rc"
}
if [[ ! -e "$(profile_marker_path)" ]]; then
  log "Legacy R04.1 install without INSTALL_PROFILE detected; backups record profile=deployment (legacy)."
fi
PROFILE_VOLUMES=()
profile_volumes_into "$PROFILE" PROFILE_VOLUMES

# Refuse to export data while any stack container is running. First check that
# Podman itself is inspectable (inspection errors must not look like absence).
"${PODMAN_CMD[@]}" ps -a --format '{{.Names}}' >/dev/null 2>&1 \
  || die "Podman inspection failed; refusing to back up with incomplete container state."
for c in "${CONTAINERS[@]}"; do
  if "${PODMAN_CMD[@]}" container exists "$c" >/dev/null 2>&1; then
    state="$("${PODMAN_CMD[@]}" container inspect --format '{{.State.Status}}' "$c" 2>/dev/null)" \
      || die "Could not inspect container ${c}; refusing to back up."
    if [[ "$state" == "running" || "$state" == "paused" || "$state" == "restarting" ]]; then
      die "Container ${c} is ${state}; stop the stack first with scripts/stop.sh for a consistent backup."
    fi
  fi
done

[[ -d "$PODMAN_RSPAMD_HOME/config" && -d "$PODMAN_RSPAMD_HOME/secrets" ]] \
  || die "State directory is incomplete: ${PODMAN_RSPAMD_HOME} (run scripts/install.sh first)."
for v in "${PROFILE_VOLUMES[@]}"; do
  "${PODMAN_CMD[@]}" volume exists "$v" >/dev/null 2>&1 || die "Required named volume not found: $v"
done
if [[ "$PROFILE" == "stateless" ]] && "${PODMAN_CMD[@]}" volume exists podman-rspamd-rspamd-data >/dev/null 2>&1; then
  log "Legacy volume podman-rspamd-rspamd-data preserved but NOT included in the stateless backup."
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-backup-stage.XXXXXX")"
CREATED_OUTPUT=0
cleanup_backup() {
  local rc=$?
  trap - EXIT
  rm -rf -- "$STAGE" 2>/dev/null || true
  if [[ "$rc" -ne 0 && "$CREATED_OUTPUT" -eq 1 && -n "$OUTPUT" && "$OUTPUT" != "/" && -d "$OUTPUT" ]]; then
    rm -rf -- "$OUTPUT" 2>/dev/null || true
  fi
  exit "$rc"
}
trap cleanup_backup EXIT

install -d -m 0700 "$(dirname "$OUTPUT")"
install -d -m 0700 "$OUTPUT"
CREATED_OUTPUT=1

log "Backing up named volumes (profile=${PROFILE}) to ${OUTPUT}"
for v in "${PROFILE_VOLUMES[@]}"; do
  "${PODMAN_CMD[@]}" volume export "$v" -o "${OUTPUT}/${v}.tar" >/dev/null
  chmod 0600 "${OUTPUT}/${v}.tar"
  log "  exported volume ${v}"
done

# Build the state archive in a private staging directory so INSTALL_PROFILE is
# always present and covered by the archive/checksum (legacy installs get the
# resolved deployment marker inside the backup without modifying live state).
install -d -m 0700 "$STAGE"
cp -a "${PODMAN_RSPAMD_HOME}/config" "${STAGE}/config"
cp -a "${PODMAN_RSPAMD_HOME}/secrets" "${STAGE}/secrets"
printf '%s\n' "$PROFILE" > "${STAGE}/${PROFILE_MARKER_NAME}"
chmod 0600 "${STAGE}/${PROFILE_MARKER_NAME}"
tar -C "$STAGE" -czf "${OUTPUT}/state-config-secrets.tar.gz" config secrets "${PROFILE_MARKER_NAME}"
chmod 0600 "${OUTPUT}/state-config-secrets.tar.gz"

vol_str="${PROFILE_VOLUMES[*]}"
{
  printf 'backup_format=R05_1\n'
  printf 'backup_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'project_version=%s\n' "$PODMAN_RSPAMD_VERSION"
  printf 'project_revision=%s\n' "$PROJECT_REVISION"
  printf 'profile=%s\n' "$PROFILE"
  printf 'volumes=%s\n' "$vol_str"
  printf 'profile_marker=%s\n' "$PROFILE_MARKER_NAME"
  printf 'state_archive=state-config-secrets.tar.gz\n'
  printf 'note=contains local secrets; keep private (0700/0600); SHA-256 detects corruption but is not a signature/authenticity guarantee\n'
} > "${OUTPUT}/BACKUP_INFO.txt"
chmod 0600 "${OUTPUT}/BACKUP_INFO.txt"

# Manifest covers BACKUP_INFO.txt, every profile volume archive and the state
# archive; exact set is re-validated below.
manifest_files=(BACKUP_INFO.txt)
for v in "${PROFILE_VOLUMES[@]}"; do manifest_files+=("${v}.tar"); done
manifest_files+=(state-config-secrets.tar.gz)
(
  cd "$OUTPUT"
  sha256sum "${manifest_files[@]}" > MANIFEST.sha256
  chmod 0600 MANIFEST.sha256
  sha256sum -c MANIFEST.sha256
)
python3 "${SCRIPT_DIR}/backup_manifest.py" --from "$OUTPUT" >/dev/null
log "Backup metadata validated (format=R05_1, profile=${PROFILE}, volumes=${vol_str}; BACKUP_INFO covered by manifest)."
log "Backup complete: ${OUTPUT}"
log "Verify later with: python3 scripts/backup_manifest.py --from '${OUTPUT}'"
log "                  and/or: (cd '${OUTPUT}' && sha256sum -c MANIFEST.sha256)"
