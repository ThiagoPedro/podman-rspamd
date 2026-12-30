#!/usr/bin/env bash
# Install podman-rspamd on the native Linux filesystem (no services started).
# - ensures locked images (derived podman-rspamd + homologated Unbound + Redis)
# - copies sanitized config templates and healthchecks to ~/podman-rspamd
# - generates local credentials (0700/0600) and Podman secrets
# - installs Quadlets and reloads systemd --user (units validated)
# - validates profile/state consistency and commits INSTALL_PROFILE atomically
# Does NOT use root, Docker/Compose, --privileged, chmod 777 or prune.
# Profile: PODMAN_RSPAMD_PROFILE=deployment (default), lab (experiments only)
# or stateless (opt-in deployment variant: ephemeral /var/lib/rspamd).
# Changing profile requires the stack stopped AND its containers removed
# (scripts/stop.sh then scripts/uninstall.sh without --purge).
set -euo pipefail
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; this stack is rootless."
require_rootless_podman
require_cmd systemctl python3 ss ip sha256sum install find getent

[[ "$PODMAN_RSPAMD_HOME" == "${HOME}/podman-rspamd" ]] \
  || die "install.sh requires the default state directory \${HOME}/podman-rspamd (Quadlets mount %h/podman-rspamd)."

REQUESTED_PROFILE=""
if [[ -n "${PODMAN_RSPAMD_PROFILE:-}" ]]; then
  valid_profile_name "$PODMAN_RSPAMD_PROFILE" \
    || die "PODMAN_RSPAMD_PROFILE must be 'deployment', 'lab' or 'stateless' (got '${PODMAN_RSPAMD_PROFILE}')."
  REQUESTED_PROFILE="$PODMAN_RSPAMD_PROFILE"
fi

STATE_EXISTED=0
[[ -e "$PODMAN_RSPAMD_HOME" ]] && STATE_EXISTED=1
INSTALLED_PROFILE=""
INSTALLED_SOURCE=""
PROFILE_RC=0
if INSTALLED_PROFILE="$(resolve_installed_profile)"; then
  if [[ -e "$(profile_marker_path)" ]]; then
    INSTALLED_SOURCE="marker"
  else
    INSTALLED_SOURCE="legacy-r04.1"
    log "Legacy R04.1 installation without INSTALL_PROFILE detected; using deployment compatibility profile."
  fi
else
  PROFILE_RC=$?
  if [[ "$PROFILE_RC" -ne 4 ]]; then
    exit "$PROFILE_RC"
  fi
  # No marker and no state directory: fresh install. Refuse stranded Quadlets.
  if [[ -d "$PODMAN_RSPAMD_QUADLET_DIR" ]] \
     && find "$PODMAN_RSPAMD_QUADLET_DIR" -maxdepth 1 -name 'podman-rspamd-*' -print -quit 2>/dev/null | grep -q .; then
    profile_problem_die "State directory ${PODMAN_RSPAMD_HOME} is absent but project Quadlet files exist in ${PODMAN_RSPAMD_QUADLET_DIR}."
  fi
fi

if [[ -n "$INSTALLED_PROFILE" ]]; then
  PROFILE="${REQUESTED_PROFILE:-$INSTALLED_PROFILE}"
  if [[ "$PROFILE" != "$INSTALLED_PROFILE" ]]; then
    # Profile switch: explicit env + fully stopped/removed stack.
    for c in "${CONTAINERS[@]}"; do
      if "${PODMAN_CMD[@]}" container exists "$c" >/dev/null 2>&1; then
        state="$("${PODMAN_CMD[@]}" inspect --format '{{.State.Status}}' "$c" 2>/dev/null)" \
          || die "Cannot inspect container ${c} while validating profile switch; refusing to continue."
        die "Profile switch from '${INSTALLED_PROFILE}' to '${PROFILE}' requires the stack stopped and its containers removed (container ${c} exists: ${state}). Run scripts/stop.sh, then scripts/uninstall.sh (without --purge; keeps volumes/state), then retry with PODMAN_RSPAMD_PROFILE=${PROFILE}."
      fi
    done
    for svc in podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service; do
      if systemctl --user cat "$svc" >/dev/null 2>&1; then
        svc_state="$(systemctl --user is-active "$svc" 2>/dev/null || true)"
        case "$svc_state" in
          active|activating|reloading|deactivating)
            die "Profile switch from '${INSTALLED_PROFILE}' to '${PROFILE}' requires the stack stopped (unit ${svc} is ${svc_state}). Run scripts/stop.sh, then scripts/uninstall.sh (without --purge)."
            ;;
        esac
      fi
    done
    log "Profile switch requested: ${INSTALLED_PROFILE} -> ${PROFILE} (stack absent/stopped; explicit PODMAN_RSPAMD_PROFILE)."
  fi
else
  PROFILE="${REQUESTED_PROFILE:-deployment}"
fi
valid_profile_name "$PROFILE" || die "Resolved invalid profile '${PROFILE}'."
if [[ "$PROFILE" == "lab" ]]; then
  log "WARNING: lab profile selected (experimental overrides; do not use in production)."
fi
if [[ "$PROFILE" == "stateless" ]]; then
  log "Profile stateless: /var/lib/rspamd is ephemeral (Podman tmpfs); Bayes/dynconf/history/Hyperscan caches live in Redis."
fi

# Check loopback port conflicts on the default published ports (11332-11334).
# If this stack is already running, its own ports are expected (update path).
stack_running=0
if "${PODMAN_CMD[@]}" container exists podman-rspamd-rspamd >/dev/null 2>&1; then
  if [[ "$("${PODMAN_CMD[@]}" inspect --format '{{.State.Status}}' podman-rspamd-rspamd 2>/dev/null || true)" == "running" ]]; then
    stack_running=1
  fi
fi
for port in 11332 11333 11334; do
  if ss -H -ltn "sport = :${port}" 2>/dev/null | grep -q .; then
    if [[ "$stack_running" -eq 1 ]]; then
      log "Port 127.0.0.1:${port} is currently served by this stack; continuing with file/unit update."
    else
      die "TCP port ${port} is already in use by another process; resolve the conflict before installing."
    fi
  fi
done

if ! systemctl --user show-environment >/dev/null 2>&1; then
  die "systemctl --user is not reachable (dbus-user-session/linger required)."
fi
user_state="$(systemctl --user is-system-running 2>/dev/null || true)"
log "systemd user manager state: ${user_state:-unknown}"
if [[ "$user_state" != "running" ]]; then
  log "WARNING: systemd user manager is '${user_state}'. Inspect 'systemctl --user --failed' (the Quadlets use DefaultDependencies=false)."
fi

# R06 fail-closed network preflight BEFORE any image/state/Quadlet/secret
# mutation: pre-existing project networks must match their exact identity and
# config (Quadlet will not update an existing network), and no other Podman
# network or host IPv4 route may overlap either project subnet.
if ! network_preflight_out="$(validate_project_networks_preflight)"; then
  printf '%s\n' "$network_preflight_out" >&2
  die "Network preflight refused; no image, state, secret, Quadlet or network was modified."
fi
log "$network_preflight_out"

# 1) Ensure pinned images exist and verify them against their locks.
ensure_pinned_image "$REDIS_IMAGE"
bash "${PROJECT_DIR}/scripts/ensure-image.sh" --image rspamd
bash "${PROJECT_DIR}/scripts/ensure-image.sh" --image unbound

# Transaction snapshot (config/healthchecks, marker, project Quadlets). Volumes
# are never modified or removed by install/rollback.
ROLLBACK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-install.XXXXXX")"
COMMITTED=0
STATE_WAS_PRESENT="$STATE_EXISTED"
CREATED_SECRETS=()
CREATED_SECRET_FILES=()
REDIS_PW_EXISTED=0
CTRL_PW_EXISTED=0
[[ -f "${PODMAN_RSPAMD_HOME}/secrets/redis-password" ]] && REDIS_PW_EXISTED=1
[[ -f "${PODMAN_RSPAMD_HOME}/secrets/controller-password" ]] && CTRL_PW_EXISTED=1
if [[ "$STATE_WAS_PRESENT" -eq 1 ]]; then
  [[ -d "${PODMAN_RSPAMD_HOME}/config" ]] && cp -a "${PODMAN_RSPAMD_HOME}/config" "${ROLLBACK_DIR}/config"
  if [[ -e "$(profile_marker_path)" ]]; then
    cp -a "$(profile_marker_path)" "${ROLLBACK_DIR}/INSTALL_PROFILE"
  fi
fi
mkdir -p "${ROLLBACK_DIR}/quadlets"
if [[ -d "$PODMAN_RSPAMD_QUADLET_DIR" ]]; then
  while IFS= read -r qfile; do
    [[ -n "$qfile" ]] || continue
    cp -a "$qfile" "${ROLLBACK_DIR}/quadlets/"
  done < <(find "$PODMAN_RSPAMD_QUADLET_DIR" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null || true)
fi

rollback_install() {
  local rc=$?
  trap - EXIT
  if [[ "$COMMITTED" -ne 1 ]]; then
    log "Install failed before profile validation/commit; rolling back file/unit changes (volumes untouched)." >&2
    for s in "${CREATED_SECRETS[@]:-}"; do
      [[ -n "$s" ]] || continue
      "${PODMAN_CMD[@]}" secret rm "$s" >/dev/null 2>&1 || true
    done
    if [[ -d "$PODMAN_RSPAMD_QUADLET_DIR" ]]; then
      while IFS= read -r qfile; do
        [[ -n "$qfile" ]] || continue
        rm -f -- "$qfile"
      done < <(find "$PODMAN_RSPAMD_QUADLET_DIR" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null || true)
      while IFS= read -r bfile; do
        [[ -n "$bfile" ]] || continue
        cp -a "$bfile" "${PODMAN_RSPAMD_QUADLET_DIR}/"
      done < <(find "${ROLLBACK_DIR}/quadlets" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null || true)
    fi
    if [[ "$STATE_WAS_PRESENT" -eq 1 ]]; then
      if [[ -d "${ROLLBACK_DIR}/config" ]]; then
        rm -rf -- "${PODMAN_RSPAMD_HOME}/config"
        cp -a "${ROLLBACK_DIR}/config" "${PODMAN_RSPAMD_HOME}/config"
      fi
      if [[ -e "${ROLLBACK_DIR}/INSTALL_PROFILE" ]]; then
        cp -a "${ROLLBACK_DIR}/INSTALL_PROFILE" "$(profile_marker_path)"
        chmod 0600 "$(profile_marker_path)"
      else
        rm -f -- "$(profile_marker_path)"
      fi
      if [[ "$REDIS_PW_EXISTED" -eq 0 ]]; then rm -f -- "${PODMAN_RSPAMD_HOME}/secrets/redis-password"; fi
      if [[ "$CTRL_PW_EXISTED" -eq 0 ]]; then rm -f -- "${PODMAN_RSPAMD_HOME}/secrets/controller-password"; fi
    else
      if [[ "$PODMAN_RSPAMD_HOME" != "/" && "$PODMAN_RSPAMD_HOME" == */podman-rspamd ]]; then
        rm -rf -- "$PODMAN_RSPAMD_HOME"
      fi
    fi
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  rm -rf -- "$ROLLBACK_DIR"
  exit "$rc"
}
trap rollback_install EXIT

install -d -m 0700 "$PODMAN_RSPAMD_HOME"
require_native_fs "$PODMAN_RSPAMD_HOME"
if [[ ! -d "$PODMAN_RSPAMD_QUADLET_DIR" ]]; then
  install -d -m 0755 "$PODMAN_RSPAMD_QUADLET_DIR"
fi
require_native_fs "$PODMAN_RSPAMD_QUADLET_DIR"

if [[ "$PROFILE" == "stateless" ]] && "${PODMAN_CMD[@]}" volume exists podman-rspamd-rspamd-data >/dev/null 2>&1; then
  log "Legacy volume podman-rspamd-rspamd-data detected and preserved (not mounted by the stateless profile)."
fi

# 2) Copy configuration templates and healthchecks to the native Linux state dir.
install -d -m 0755 \
  "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d" \
  "${PODMAN_RSPAMD_HOME}/config/healthchecks"
rm -f -- "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"*.inc "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"*.conf
install -m 0644 "${PROJECT_DIR}"/config/rspamd/base/*.inc "${PROJECT_DIR}"/config/rspamd/base/*.conf \
  "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"
shopt -s nullglob
profile_confs=("${PROJECT_DIR}/config/rspamd/${PROFILE}"/*.conf)
profile_incs=("${PROJECT_DIR}/config/rspamd/${PROFILE}"/*.inc)
shopt -u nullglob
if ((${#profile_confs[@]})); then
  install -m 0644 "${profile_confs[@]}" "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"
fi
if ((${#profile_incs[@]})); then
  install -m 0644 "${profile_incs[@]}" "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"
fi
rm -f -- "${PODMAN_RSPAMD_HOME}/config/healthchecks/"*.sh "${PODMAN_RSPAMD_HOME}/config/healthchecks/"*.py
install -m 0755 "${PROJECT_DIR}"/config/healthchecks/*.sh "${PROJECT_DIR}"/config/healthchecks/*.py \
  "${PODMAN_RSPAMD_HOME}/config/healthchecks/"
log "Installed configuration profile '${PROFILE}' under ${PODMAN_RSPAMD_HOME}/config"

# 3) Local credentials: stored only under ~/podman-rspamd/secrets (0700/0600)
#    and Podman secrets. Never copied from the project or written to logs.
install -d -m 0700 "${PODMAN_RSPAMD_HOME}/secrets"
chmod 0700 "${PODMAN_RSPAMD_HOME}/secrets"
redis_pw_file="${PODMAN_RSPAMD_HOME}/secrets/redis-password"
ctrl_pw_file="${PODMAN_RSPAMD_HOME}/secrets/controller-password"
if [[ ! -f "$redis_pw_file" ]]; then
  (umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > "$redis_pw_file")
  CREATED_SECRET_FILES+=("$redis_pw_file")
fi
if [[ ! -f "$ctrl_pw_file" ]]; then
  (umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > "$ctrl_pw_file")
  CREATED_SECRET_FILES+=("$ctrl_pw_file")
fi
chmod 0600 "$redis_pw_file" "$ctrl_pw_file"
[[ -s "$redis_pw_file" && -s "$ctrl_pw_file" ]] || die "Failed to provision local credential files."

secret_exists() { "${PODMAN_CMD[@]}" secret exists "$1" >/dev/null 2>&1; }
secret_label_project="io.github.thiagopedro.podman-rspamd.project=podman-rspamd"
secret_label_revision="io.github.thiagopedro.podman-rspamd.revision=${PROJECT_REVISION}"

if ! secret_exists "podman-rspamd-redis-server-auth"; then
  redis_pw="$(cat "$redis_pw_file")"
  printf 'requirepass %s\n' "$redis_pw" \
    | "${PODMAN_CMD[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" \
        podman-rspamd-redis-server-auth - >/dev/null
  unset redis_pw
  CREATED_SECRETS+=("podman-rspamd-redis-server-auth")
  log "Created Podman secret podman-rspamd-redis-server-auth"
fi
if ! secret_exists "podman-rspamd-redis-client-auth"; then
  redis_pw="$(cat "$redis_pw_file")"
  printf 'password = "%s";\n' "$redis_pw" \
    | "${PODMAN_CMD[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" \
        podman-rspamd-redis-client-auth - >/dev/null
  unset redis_pw
  CREATED_SECRETS+=("podman-rspamd-redis-client-auth")
  log "Created Podman secret podman-rspamd-redis-client-auth"
fi
if ! secret_exists "podman-rspamd-controller-auth"; then
  ctrl_pw="$(cat "$ctrl_pw_file")"
  # Hash generated inside the locked podman-rspamd image; password passed via
  # env, never via logs/output. Unset immediately after hashing.
  ctrl_hash="$(PODMAN_RSPAMD_CTRL_PW="$ctrl_pw" "${PODMAN_CMD[@]}" run --rm --platform linux/amd64 \
      --network none -e PODMAN_RSPAMD_CTRL_PW "$(rspamd_image_ref)" \
      bash -c 'exec rspamadm pw -e -p "$PODMAN_RSPAMD_CTRL_PW"')"
  unset ctrl_pw
  [[ "$ctrl_hash" == \$2\$* ]] || { unset ctrl_hash; die "Unexpected rspamadm pw output format."; }
  { printf 'password = "%s";\n' "$ctrl_hash"; } \
    | "${PODMAN_CMD[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" \
        podman-rspamd-controller-auth - >/dev/null
  unset ctrl_hash
  CREATED_SECRETS+=("podman-rspamd-controller-auth")
  log "Created Podman secret podman-rspamd-controller-auth"
fi

# 4) Install Quadlets and reload the systemd user generator.
common_quadlets=(
  "podman-rspamd-net.network"
  "$REDIS_NETWORK_QUADLET"
  "podman-rspamd-redis-data.volume"
  "podman-rspamd-unbound.container"
  "podman-rspamd-redis.container"
)
installed_quadlets=()
for f in "${common_quadlets[@]}"; do
  [[ -f "${PROJECT_DIR}/quadlet/${f}" ]] || die "Missing Quadlet source: quadlet/${f}"
  install -m 0644 "${PROJECT_DIR}/quadlet/${f}" "${PODMAN_RSPAMD_QUADLET_DIR}/${f}"
  installed_quadlets+=("$f")
done
if [[ "$PROFILE" == "stateless" ]]; then
  # Installed under the canonical name so the generated service remains
  # podman-rspamd-rspamd.service; no rspamd-data volume unit is installed.
  src="podman-rspamd-rspamd-stateless.container"
  [[ -f "${PROJECT_DIR}/quadlet/${src}" ]] || die "Missing Quadlet source: quadlet/${src}"
  install -m 0644 "${PROJECT_DIR}/quadlet/${src}" "${PODMAN_RSPAMD_QUADLET_DIR}/podman-rspamd-rspamd.container"
  rm -f -- "${PODMAN_RSPAMD_QUADLET_DIR}/podman-rspamd-rspamd-data.volume"
  installed_quadlets+=("podman-rspamd-rspamd.container")
else
  for f in "podman-rspamd-rspamd-data.volume" "podman-rspamd-rspamd.container"; do
    [[ -f "${PROJECT_DIR}/quadlet/${f}" ]] || die "Missing Quadlet source: quadlet/${f}"
    install -m 0644 "${PROJECT_DIR}/quadlet/${f}" "${PODMAN_RSPAMD_QUADLET_DIR}/${f}"
    installed_quadlets+=("$f")
  done
fi
log "Installed Quadlet files in ${PODMAN_RSPAMD_QUADLET_DIR}: ${installed_quadlets[*]}"

systemctl --user daemon-reload
for svc in podman-rspamd-unbound.service podman-rspamd-redis.service podman-rspamd-rspamd.service; do
  systemctl --user cat "$svc" >/dev/null 2>&1 \
    || die "Quadlet generator did not produce ${svc}; inspect 'systemctl --user daemon-reload' / journalctl --user."
done
profile_validate_state_consistency "$PROFILE"
# Atomic profile marker commit only after config/Quadlets/units validated.
marker_path="$(profile_marker_path)"
marker_tmp="${PODMAN_RSPAMD_HOME}/.${PROFILE_MARKER_NAME}.tmp.$$"
printf '%s\n' "$PROFILE" > "$marker_tmp"
chmod 0600 "$marker_tmp"
mv -f -- "$marker_tmp" "$marker_path"
COMMITTED=1
log "Quadlet units generated successfully: podman-rspamd-{unbound,redis,rspamd}.service"
log "Profiles: ${PROFILE} recorded in ${marker_path} (atomic commit after validation)."
log "Install complete. Services are NOT started by install.sh; run scripts/start.sh."
