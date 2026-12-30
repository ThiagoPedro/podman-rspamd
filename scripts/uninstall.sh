#!/usr/bin/env bash
# Controlled removal of podman-rspamd resources only.
# Default: stop/remove services, Quadlets, containers, Podman secrets and the
#          private network; KEEP named data volumes and ~/podman-rspamd.
# --purge: additionally remove the active profile's named data volumes (both
#          for deployment/lab; Redis only for stateless, leaving any legacy
#          rspamd-data volume untouched) and ~/podman-rspamd.
# Profile/marker/Quadlet/config consistency is validated BEFORE any stop or
# removal; an invalid, unreadable, ambiguous or inconsistent state is refused
# with non-destructive repair instructions.
# Images are NOT removed automatically (no prune, no forced image removal).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

PURGE=0
case "${1:-}" in
  "") ;;
  --purge) PURGE=1 ;;
  *) die "Usage: $0 [--purge]" ;;
esac

require_cmd podman systemctl find
if [[ "$PURGE" == "1" ]]; then
  [[ "$PODMAN_RSPAMD_HOME" != "/" && "$PODMAN_RSPAMD_HOME" == */podman-rspamd ]] \
    || die "Unsafe state directory for purge: $PODMAN_RSPAMD_HOME"
fi

# 0) Resolve and validate the installed profile BEFORE stopping or removing
#    anything. Never guess: an invalid/unreadable marker or a mismatch between
#    marker, config and Quadlets aborts with zero changes.
PROFILE=""
PROFILE_RC=0
if PROFILE="$(resolve_installed_profile)"; then
  if [[ ! -e "$(profile_marker_path)" ]]; then
    log "Legacy R04.1 install without INSTALL_PROFILE detected; using deployment compatibility profile."
  fi
else
  PROFILE_RC=$?
  if [[ "$PROFILE_RC" -ne 4 ]]; then
    exit "$PROFILE_RC"
  fi
  # No marker and no state dir: only proceed when there is no project resource
  # or Quadlet left; otherwise the installation is ambiguous and must not be
  # removed by name guessing.
  leftover=""
  if [[ -d "$PODMAN_RSPAMD_QUADLET_DIR" ]] \
     && find "$PODMAN_RSPAMD_QUADLET_DIR" -maxdepth 1 -name 'podman-rspamd-*' -print -quit 2>/dev/null | grep -q .; then
    leftover="Quadlet file(s) in ${PODMAN_RSPAMD_QUADLET_DIR}"
  fi
  if ! containers_list="$("${PODMAN_CMD[@]}" ps -a --format '{{.Names}}' 2>/dev/null)"; then
    profile_problem_die "State/marker absent and Podman container inspection failed; refusing to continue."
  fi
  if grep -qE '^podman-rspamd-' <<<"$containers_list"; then leftover="${leftover:+$leftover, }container(s)"; fi
  if ! volumes_list="$("${PODMAN_CMD[@]}" volume ls --format '{{.Name}}' 2>/dev/null)"; then
    profile_problem_die "State/marker absent and Podman volume inspection failed; refusing to continue."
  fi
  if grep -qE '^podman-rspamd-' <<<"$volumes_list"; then leftover="${leftover:+$leftover, }volume(s)"; fi
  if ! secrets_list="$("${PODMAN_CMD[@]}" secret ls --format '{{.Name}}' 2>/dev/null)"; then
    profile_problem_die "State/marker absent and Podman secret inspection failed; refusing to continue."
  fi
  if grep -qE '^podman-rspamd-' <<<"$secrets_list"; then leftover="${leftover:+$leftover, }secret(s)"; fi
  if ! networks_list="$("${PODMAN_CMD[@]}" network ls --format '{{.Name}}' 2>/dev/null)"; then
    profile_problem_die "State/marker absent and Podman network inspection failed; refusing to continue."
  fi
  if grep -qE '^podman-rspamd' <<<"$networks_list"; then leftover="${leftover:+$leftover, }network(s)"; fi
  if [[ -n "$leftover" ]]; then
    profile_problem_die "Profile marker and state directory are absent but project resources exist (${leftover}); refusing ambiguous removal."
  fi
  PROFILE="deployment"
fi

PROFILE_VOLUMES=()
profile_volumes_into "$PROFILE" PROFILE_VOLUMES

# 1) Stop in reverse dependency order, including the one-shot network and
#    volume units so systemd does not keep them active with stale state.
for svc in "${UNIT_SERVICES[@]}"; do
  if systemctl --user cat "$svc" >/dev/null 2>&1; then
    systemctl --user stop "$svc" 2>/dev/null || true
  fi
done

# 2) Remove only this project's Quadlet files, then regenerate systemd units.
for f in "${QUADLET_FILES[@]}"; do
  if [[ -f "${PODMAN_RSPAMD_QUADLET_DIR}/${f}" ]]; then
    rm -f -- "${PODMAN_RSPAMD_QUADLET_DIR}/${f}"
    log "Removed Quadlet: ${PODMAN_RSPAMD_QUADLET_DIR}/${f}"
  fi
done
systemctl --user daemon-reload
for svc in "${UNIT_SERVICES[@]}"; do
  systemctl --user reset-failed "$svc" 2>/dev/null || true
done

# 3) Remove stack containers if still present (for example after a crash).
for c in "${CONTAINERS[@]}"; do
  if "${PODMAN_CMD[@]}" container exists "$c" >/dev/null 2>&1; then
    if ! "${PODMAN_CMD[@]}" rm "$c" >/dev/null 2>&1; then
      "${PODMAN_CMD[@]}" rm -f "$c" >/dev/null 2>&1 || true
    fi
    log "Removed container: $c"
  fi
done

# 4) Remove only this project's Podman secrets.
for s in "${SECRETS[@]}"; do
  if "${PODMAN_CMD[@]}" secret exists "$s" >/dev/null 2>&1; then
    "${PODMAN_CMD[@]}" secret rm "$s" >/dev/null
    log "Removed Podman secret: $s"
  fi
done

# 5) Remove each project network ONLY after proving ownership identity/config
#    and absence of ANY attached container (including foreign ones). Any
#    list/inspect error is reported as failure, never treated as absence; a
#    foreign/divergent network is never removed or adopted.
NETWORK_REMOVE_ERRORS=0
remove_owned_network() {
  local name="$1" names json reason clist c nets attached=()
  if ! names="$("${PODMAN_CMD[@]}" network ls --format '{{.Name}}' 2>&1)"; then
    log "ERROR: network list failed while checking ${name}; not removed: ${names}"
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
    return 0
  fi
  if ! grep -Fxq -- "$name" <<<"$names"; then
    log "Network absent (nothing to remove): ${name}"
    return 0
  fi
  if ! json="$("${PODMAN_CMD[@]}" network inspect "$name" 2>&1)"; then
    log "ERROR: network inspect failed for ${name}; refusing removal: ${json}"
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
    return 0
  fi
  if ! reason="$(R06_NET_JSON="$json" network_json_matches_expected "$name")"; then
    log "WARNING: network ${name} does not match project identity/config; refusing to remove: ${reason}"
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
    return 0
  fi
  if ! clist="$("${PODMAN_CMD[@]}" ps -a --format '{{.Names}}' 2>&1)"; then
    log "ERROR: container list failed while checking users of ${name}; refusing removal: ${clist}"
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
    return 0
  fi
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    if ! nets="$("${PODMAN_CMD[@]}" inspect "$c" --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null)"; then
      log "ERROR: could not inspect container ${c} for network ${name}; refusing removal."
      NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
      return 0
    fi
    if tr ' ' '\n' <<<"$nets" | grep -Fxq -- "$name"; then
      attached+=("$c")
    fi
  done <<<"$clist"
  if ((${#attached[@]})); then
    log "WARNING: network ${name} still has attached container(s): ${attached[*]}; refusing to remove."
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
    return 0
  fi
  if "${PODMAN_CMD[@]}" network rm "$name" >/dev/null 2>&1; then
    log "Removed network: ${name}"
  else
    log "ERROR: failed to remove network ${name}; inspect 'podman network inspect ${name}'."
    NETWORK_REMOVE_ERRORS=$((NETWORK_REMOVE_ERRORS + 1))
  fi
}
for net in "${NETWORKS[@]}"; do
  remove_owned_network "$net"
done

# 6) Optional purge of named data volumes and the state directory.
if [[ "$PURGE" == "1" ]]; then
  for v in "${PROFILE_VOLUMES[@]}"; do
    if "${PODMAN_CMD[@]}" volume exists "$v" >/dev/null 2>&1; then
      "${PODMAN_CMD[@]}" volume rm "$v" >/dev/null || die "Failed to remove volume $v (is it still in use?)."
      log "Removed volume: $v"
    fi
  done
  if [[ "$PROFILE" == "stateless" ]] && "${PODMAN_CMD[@]}" volume exists podman-rspamd-rspamd-data >/dev/null 2>&1; then
    log "Retained legacy volume: podman-rspamd-rspamd-data (not part of active stateless profile)."
  fi
  if [[ -d "$PODMAN_RSPAMD_HOME" ]]; then
    rm -rf -- "$PODMAN_RSPAMD_HOME"
    log "Removed state directory: $PODMAN_RSPAMD_HOME"
  fi
else
  log "Retained named volumes (profile=${PROFILE}): ${PROFILE_VOLUMES[*]}"
  log "Retained state directory (sanitized config + local secrets): $PODMAN_RSPAMD_HOME"
fi

if [[ "$NETWORK_REMOVE_ERRORS" -ne 0 ]]; then
  log "Uninstall finished with ${NETWORK_REMOVE_ERRORS} network removal error(s)/refusal(s); affected network(s) were left untouched."
  exit 1
fi
log "Uninstall complete (containers/Quadlets/secrets/network removed)."
log "Images retained (not pruned). Optional manual removal when unused:"
log "  podman rmi ${PODMAN_RSPAMD_IMAGE_TAG}      # derived project image (pinned by digest in the lock)"
log "  podman rmi ${UNBOUND_IMAGE_TAG}            # homologated Unbound image (pinned by digest in the lock)"
log "  # Official shared images only if no other project uses them:"
log "  podman rmi ${RSPAMD_BASE_IMAGE} ${REDIS_IMAGE}"
