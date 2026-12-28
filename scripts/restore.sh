#!/usr/bin/env bash
# Restore a backup created by scripts/backup.sh into a clean rootless stack.
# Preconditions (fail closed): stack containers not running, named volumes do
# not exist and the state directory does not exist. Run scripts/uninstall.sh
# --purge first if a previous stack is present. After restoring, run
# scripts/install.sh and scripts/start.sh.
# Usage: scripts/restore.sh --from BACKUP_DIR
set -euo pipefail
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

FROM=""
while (($#)); do
  case "$1" in
    --from) [[ $# -ge 2 ]] || die "--from requires a backup directory"; FROM="$2"; shift 2 ;;
    *) die "Usage: $0 --from BACKUP_DIR" ;;
  esac
done
[[ -n "$FROM" ]] || die "Usage: $0 --from BACKUP_DIR"
[[ -d "$FROM" ]] || die "Backup directory not found: $FROM"

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; Podman is rootless."
require_rootless_podman
require_cmd python3 sha256sum tar install

( cd "$FROM" && sha256sum -c MANIFEST.sha256 ) || die "Backup checksum verification failed: ${FROM}"

for c in "${CONTAINERS[@]}"; do
  state="$("${PODMAN_CMD[@]}" container inspect --format '{{.State.Status}}' "$c" 2>/dev/null || true)"
  if [[ -n "$state" ]]; then
    die "Container ${c} exists (${state}); remove the stack first with scripts/uninstall.sh --purge."
  fi
done
for v in "${VOLUMES[@]}"; do
  if "${PODMAN_CMD[@]}" volume exists "$v" >/dev/null 2>&1; then
    die "Named volume ${v} already exists; restore requires a clean environment (scripts/uninstall.sh --purge)."
  fi
done
if [[ -e "$PODMAN_RSPAMD_HOME" ]]; then
  die "State directory ${PODMAN_RSPAMD_HOME} already exists; restore requires a clean environment (scripts/uninstall.sh --purge)."
fi

log "Restoring state (configuration + secrets) to ${PODMAN_RSPAMD_HOME}"
install -d -m 0700 "$PODMAN_RSPAMD_HOME"
tar -C "$PODMAN_RSPAMD_HOME" -xzf "${FROM}/state-config-secrets.tar.gz"
# The script runs with umask 077: explicitly restore the modes expected by the
# container users. Configuration directories must be traversable/readable by
# the non-root container users (bind mounts); secrets must stay private.
chmod 0700 "$PODMAN_RSPAMD_HOME"
chmod 0755 "$PODMAN_RSPAMD_HOME/config" "$PODMAN_RSPAMD_HOME/config/rspamd" \
  "$PODMAN_RSPAMD_HOME/config/rspamd/local.d" "$PODMAN_RSPAMD_HOME/config/healthchecks"
chmod 0644 "$PODMAN_RSPAMD_HOME/config/rspamd/local.d/"*
chmod 0755 "$PODMAN_RSPAMD_HOME/config/healthchecks/"*.sh "$PODMAN_RSPAMD_HOME/config/healthchecks/"*.py
chmod 0700 "$PODMAN_RSPAMD_HOME/secrets"
chmod 0600 "$PODMAN_RSPAMD_HOME/secrets/"*
[[ -s "$PODMAN_RSPAMD_HOME/secrets/redis-password" && -s "$PODMAN_RSPAMD_HOME/secrets/controller-password" ]] \
  || die "Restored state is missing credential files."
[[ -d "$PODMAN_RSPAMD_HOME/config/rspamd/local.d" ]] || die "Restored state is missing config/rspamd/local.d."

restore_volume() {
  local vol="$1" owner="$2" mode="$3" mp
  "${PODMAN_CMD[@]}" volume create \
    --label "io.github.thiagopedro.podman-rspamd.project=podman-rspamd" \
    --label "io.github.thiagopedro.podman-rspamd.revision=${PROJECT_REVISION}" \
    "$vol" >/dev/null
  "${PODMAN_CMD[@]}" volume import "$vol" "${FROM}/${vol}.tar" >/dev/null
  mp="$("${PODMAN_CMD[@]}" volume inspect "$vol" --format '{{.Mountpoint}}')"
  # podman volume import does not preserve owner/mode of the volume root
  # directory; fix only the root non-recursively inside the rootless userns.
  "${PODMAN_CMD[@]}" unshare chown "$owner" "$mp"
  "${PODMAN_CMD[@]}" unshare chmod "$mode" "$mp"
  log "  restored volume ${vol} (root ${owner} ${mode})"
}

log "Restoring named volumes"
restore_volume "podman-rspamd-rspamd-data" "11333:11333" "0750"
restore_volume "podman-rspamd-redis-data" "999:999" "0755"

log "Restore complete from ${FROM}"
log "Next steps:"
log "  bash scripts/install.sh    # copies config, recreates Podman secrets from restored files and installs Quadlets"
log "  bash scripts/start.sh      # starts the stack and waits for health + readiness"
