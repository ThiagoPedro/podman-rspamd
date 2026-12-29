#!/usr/bin/env bash
# Restore a backup created by scripts/backup.sh into a clean rootless stack.
# Preconditions (fail closed): stack containers/Quadlets absent, named volumes
# for the backup profile do not exist and the state directory does not exist.
# Run scripts/uninstall.sh --purge first if a previous stack is present.
# ALL metadata/manifest/archive/profile validation happens BEFORE creating or
# altering any state directory or Podman volume.
# Accepts the verified R05.1 format and the explicit R04.1 legacy format;
# incomplete R05 backups (metadata not covered by the manifest) are refused.
# Note: SHA-256 detects corruption/inconsistency when the manifest is trusted;
# it is not a signature/authenticity guarantee against deliberate tampering.
# After restoring, run scripts/install.sh and scripts/start.sh. install.sh
# re-materializes config templates and healthchecks from the project for the
# restored profile; secrets and the profile marker are preserved, but custom
# edits under local.d/healthchecks must be carried in the project templates.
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
require_cmd python3 sha256sum tar install find

# 1) Strict backup validation (manifest syntax/coverage/checksums, metadata,
#    profile/marker/config/volume inventory, safe archive layout). Nothing is
#    created or modified before this succeeds.
meta="$(python3 "${SCRIPT_DIR}/backup_manifest.py" --from "$FROM")" \
  || die "Backup validation failed for ${FROM}; no state or volume was created."
FORMAT="$(sed -n 's/^format=//p' <<<"$meta")"
LEGACY="$(sed -n 's/^legacy=//p' <<<"$meta")"
PROFILE="$(sed -n 's/^profile=//p' <<<"$meta")"
valid_profile_name "$PROFILE" || die "Backup validator returned unsupported profile '${PROFILE}'."
[[ "$LEGACY" == "0" || "$LEGACY" == "1" ]] || die "Backup validator returned invalid legacy flag."
PROFILE_VOLUMES=()
profile_volumes_into "$PROFILE" PROFILE_VOLUMES
if [[ "$LEGACY" == "1" ]]; then
  log "Legacy R04.1 backup format detected (explicit compatibility): profile=deployment, two legacy volumes, no marker in archive."
fi

# 2) Validate clean target environment BEFORE creating state or volumes.
"${PODMAN_CMD[@]}" ps -a --format '{{.Names}}' >/dev/null 2>&1 \
  || die "Podman container inspection failed; refusing to restore into an unverified environment."
"${PODMAN_CMD[@]}" volume ls --format '{{.Name}}' >/dev/null 2>&1 \
  || die "Podman volume inspection failed; refusing to restore into an unverified environment."
for c in "${CONTAINERS[@]}"; do
  if "${PODMAN_CMD[@]}" container exists "$c" >/dev/null 2>&1; then
    state="$("${PODMAN_CMD[@]}" container inspect --format '{{.State.Status}}' "$c" 2>/dev/null)" \
      || die "Could not inspect container ${c}; refusing to restore."
    die "Container ${c} exists (${state}); remove the stack first with scripts/uninstall.sh --purge."
  fi
done
for v in "${PROFILE_VOLUMES[@]}"; do
  if "${PODMAN_CMD[@]}" volume exists "$v" >/dev/null 2>&1; then
    die "Named volume ${v} already exists; restore requires a clean environment (scripts/uninstall.sh --purge)."
  fi
done
if [[ -d "$PODMAN_RSPAMD_QUADLET_DIR" ]] \
   && find "$PODMAN_RSPAMD_QUADLET_DIR" -maxdepth 1 -name 'podman-rspamd-*' -print -quit 2>/dev/null | grep -q .; then
  die "Project Quadlet files exist in ${PODMAN_RSPAMD_QUADLET_DIR}; restore requires a clean environment (scripts/uninstall.sh --purge)."
fi
if [[ -e "$PODMAN_RSPAMD_HOME" || -L "$PODMAN_RSPAMD_HOME" ]]; then
  die "State directory ${PODMAN_RSPAMD_HOME} already exists; restore requires a clean environment (scripts/uninstall.sh --purge)."
fi
if [[ "$PROFILE" == "stateless" ]] && "${PODMAN_CMD[@]}" volume exists podman-rspamd-rspamd-data >/dev/null 2>&1; then
  log "Legacy volume podman-rspamd-rspamd-data exists and will be preserved untouched (not part of stateless restore)."
fi

log "Restoring state (format=${FORMAT}, profile=${PROFILE}, configuration + secrets + marker) to ${PODMAN_RSPAMD_HOME}"
install -d -m 0700 "$PODMAN_RSPAMD_HOME"
tar -C "$PODMAN_RSPAMD_HOME" -xzf "${FROM}/state-config-secrets.tar.gz"
if [[ "$LEGACY" == "1" ]]; then
  marker_tmp="${PODMAN_RSPAMD_HOME}/.${PROFILE_MARKER_NAME}.restore.$$"
  printf '%s\n' "$PROFILE" > "$marker_tmp"
  mv -f -- "$marker_tmp" "${PODMAN_RSPAMD_HOME}/${PROFILE_MARKER_NAME}"
fi
chmod 0600 "${PODMAN_RSPAMD_HOME}/${PROFILE_MARKER_NAME}"
# The script runs with umask 077: explicitly restore the modes expected by the
# container users. Configuration directories must be traversable/readable by
# the non-root container users (bind mounts); secrets must stay private.
chmod 0700 "$PODMAN_RSPAMD_HOME"
chmod 0755 "$PODMAN_RSPAMD_HOME/config" "$PODMAN_RSPAMD_HOME/config/rspamd" \
  "$PODMAN_RSPAMD_HOME/config/rspamd/local.d" "$PODMAN_RSPAMD_HOME/config/healthchecks"
find "$PODMAN_RSPAMD_HOME/config/rspamd/local.d" -maxdepth 1 -type f -exec chmod 0644 {} +
find "$PODMAN_RSPAMD_HOME/config/healthchecks" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.py' \) -exec chmod 0755 {} +
chmod 0700 "$PODMAN_RSPAMD_HOME/secrets"
find "$PODMAN_RSPAMD_HOME/secrets" -maxdepth 1 -type f -exec chmod 0600 {} +
[[ -s "$PODMAN_RSPAMD_HOME/secrets/redis-password" && -s "$PODMAN_RSPAMD_HOME/secrets/controller-password" ]] \
  || die "Restored state is missing credential files."
[[ -d "$PODMAN_RSPAMD_HOME/config/rspamd/local.d" ]] || die "Restored state is missing config/rspamd/local.d."
profile_validate_state_consistency "$PROFILE"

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

log "Restoring named volumes (profile=${PROFILE})"
for v in "${PROFILE_VOLUMES[@]}"; do
  case "$v" in
    podman-rspamd-rspamd-data) restore_volume "$v" "11333:11333" "0750" ;;
    podman-rspamd-redis-data) restore_volume "$v" "999:999" "0755" ;;
    *) die "Unexpected volume in backup profile: $v" ;;
  esac
done
if [[ "$PROFILE" == "stateless" ]] && "${PODMAN_CMD[@]}" volume exists podman-rspamd-rspamd-data >/dev/null 2>&1; then
  log "Legacy volume podman-rspamd-rspamd-data preserved untouched (not part of stateless restore)."
fi

log "Restore complete from ${FROM}"
log "Next steps:"
log "  bash scripts/install.sh    # re-copies config templates/healthchecks for profile '${PROFILE}', recreates Podman secrets from restored files and installs Quadlets"
log "  bash scripts/start.sh      # starts the stack and waits for health + readiness"
log "Note: install.sh preserves the restored secrets and profile marker, but replaces local.d/healthchecks with the project templates; custom edits must be carried in the project templates before install."
