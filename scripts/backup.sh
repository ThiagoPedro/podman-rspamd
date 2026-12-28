#!/usr/bin/env bash
# Consistent backup of the podman-rspamd data volumes and local state
# (configuration + secrets). Stop the stack first: scripts/stop.sh.
# The backup directory is created with mode 0700 because it contains secrets.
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
require_cmd python3 sha256sum tar
OUTPUT="${OUTPUT:-${PODMAN_RSPAMD_BACKUP_DIR}/backup-$(date -u +%Y%m%dT%H%M%SZ)}"
[[ "$OUTPUT" != *$'\n'* ]] || die "Invalid output path."
[[ ! -e "$OUTPUT" ]] || die "Backup directory already exists: $OUTPUT"

# Refuse to export data while any stack container is running.
for c in "${CONTAINERS[@]}"; do
  state="$("${PODMAN_CMD[@]}" container inspect --format '{{.State.Status}}' "$c" 2>/dev/null || true)"
  if [[ "$state" == "running" || "$state" == "paused" || "$state" == "restarting" ]]; then
    die "Container ${c} is ${state}; stop the stack first with scripts/stop.sh for a consistent backup."
  fi
done

[[ -d "$PODMAN_RSPAMD_HOME/config" && -d "$PODMAN_RSPAMD_HOME/secrets" ]] \
  || die "State directory is incomplete: ${PODMAN_RSPAMD_HOME} (run scripts/install.sh first)."
for v in "${VOLUMES[@]}"; do
  "${PODMAN_CMD[@]}" volume exists "$v" >/dev/null 2>&1 || die "Required named volume not found: $v"
done

install -d -m 0700 "$(dirname "$OUTPUT")"
install -d -m 0700 "$OUTPUT"

log "Backing up named volumes to ${OUTPUT}"
for v in "${VOLUMES[@]}"; do
  "${PODMAN_CMD[@]}" volume export "$v" -o "${OUTPUT}/${v}.tar" >/dev/null
  chmod 0600 "${OUTPUT}/${v}.tar"
  log "  exported volume ${v}"
done

log "Backing up configuration and secrets"
tar -C "$PODMAN_RSPAMD_HOME" -czf "${OUTPUT}/state-config-secrets.tar.gz" config secrets
chmod 0600 "${OUTPUT}/state-config-secrets.tar.gz"

{
  printf 'backup_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'project_version=%s\n' "$PODMAN_RSPAMD_VERSION"
  printf 'project_revision=%s\n' "$PROJECT_REVISION"
  printf 'volumes=%s\n' "${VOLUMES[*]}"
  printf 'note=contains local secrets; keep private (0700/0600) and never commit to Git\n'
} > "${OUTPUT}/BACKUP_INFO.txt"
chmod 0600 "${OUTPUT}/BACKUP_INFO.txt"

(
  cd "$OUTPUT"
  sha256sum "${VOLUMES[0]}.tar" "${VOLUMES[1]}.tar" state-config-secrets.tar.gz > MANIFEST.sha256
  chmod 0600 MANIFEST.sha256
  sha256sum -c MANIFEST.sha256
)
log "Backup complete: ${OUTPUT}"
log "Verify later with: (cd '${OUTPUT}' && sha256sum -c MANIFEST.sha256)"
