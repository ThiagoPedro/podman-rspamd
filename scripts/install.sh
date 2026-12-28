#!/usr/bin/env bash
# Install podman-rspamd on the native Linux filesystem (no services started).
# - ensures locked images (derived podman-rspamd + homologated Unbound + Redis)
# - copies sanitized config templates and healthchecks to ~/podman-rspamd
# - generates local credentials (0700/0600) and Podman secrets
# - installs Quadlets and reloads systemd --user (units validated)
# Does NOT use root, Docker/Compose, --privileged, chmod 777 or prune.
# Profile: PODMAN_RSPAMD_PROFILE=deployment (default) or lab (experiments only).
set -euo pipefail
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

[[ "$(id -u)" -ne 0 ]] || die "Do not run as root; this stack is rootless."
require_rootless_podman
require_cmd systemctl python3 ss sha256sum install

[[ "$PODMAN_RSPAMD_HOME" == "${HOME}/podman-rspamd" ]] \
  || die "install.sh requires the default state directory \${HOME}/podman-rspamd (Quadlets mount %h/podman-rspamd)."

PROFILE="${PODMAN_RSPAMD_PROFILE:-deployment}"
case "$PROFILE" in
  deployment|lab) ;;
  *) die "PODMAN_RSPAMD_PROFILE must be 'deployment' or 'lab' (got '${PROFILE}')." ;;
esac
if [[ "$PROFILE" == "lab" ]]; then
  log "WARNING: lab profile selected (experimental overrides; do not use in production)."
fi

install -d -m 0700 "$PODMAN_RSPAMD_HOME"
require_native_fs "$PODMAN_RSPAMD_HOME"
if [[ ! -d "$PODMAN_RSPAMD_QUADLET_DIR" ]]; then
  install -d -m 0755 "$PODMAN_RSPAMD_QUADLET_DIR"
fi
require_native_fs "$PODMAN_RSPAMD_QUADLET_DIR"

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

# 1) Ensure pinned images exist and verify them against their locks.
ensure_pinned_image "$REDIS_IMAGE"
bash "${PROJECT_DIR}/scripts/ensure-image.sh" --image rspamd
bash "${PROJECT_DIR}/scripts/ensure-image.sh" --image unbound

# 2) Copy configuration templates and healthchecks to the native Linux state dir.
install -d -m 0755 \
  "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d" \
  "${PODMAN_RSPAMD_HOME}/config/healthchecks"
rm -f -- "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"*.inc "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"*.conf
install -m 0644 "${PROJECT_DIR}"/config/rspamd/base/*.inc "${PROJECT_DIR}"/config/rspamd/base/*.conf \
  "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"
install -m 0644 "${PROJECT_DIR}"/config/rspamd/"${PROFILE}"/*.conf \
  "${PODMAN_RSPAMD_HOME}/config/rspamd/local.d/"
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
fi
if [[ ! -f "$ctrl_pw_file" ]]; then
  (umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > "$ctrl_pw_file")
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
  log "Created Podman secret podman-rspamd-redis-server-auth"
fi
if ! secret_exists "podman-rspamd-redis-client-auth"; then
  redis_pw="$(cat "$redis_pw_file")"
  printf 'password = "%s";\n' "$redis_pw" \
    | "${PODMAN_CMD[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" \
        podman-rspamd-redis-client-auth - >/dev/null
  unset redis_pw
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
  log "Created Podman secret podman-rspamd-controller-auth"
fi

# 4) Install Quadlets and reload the systemd user generator.
for f in "${QUADLET_FILES[@]}"; do
  [[ -f "${PROJECT_DIR}/quadlet/${f}" ]] || die "Missing Quadlet source: quadlet/${f}"
  install -m 0644 "${PROJECT_DIR}/quadlet/${f}" "${PODMAN_RSPAMD_QUADLET_DIR}/${f}"
done
log "Installed Quadlet files in ${PODMAN_RSPAMD_QUADLET_DIR}: ${QUADLET_FILES[*]}"

systemctl --user daemon-reload
for svc in podman-rspamd-unbound.service podman-rspamd-redis.service podman-rspamd-rspamd.service; do
  systemctl --user cat "$svc" >/dev/null 2>&1 \
    || die "Quadlet generator did not produce ${svc}; inspect 'systemctl --user daemon-reload' / journalctl --user."
done
log "Quadlet units generated successfully: podman-rspamd-{unbound,redis,rspamd}.service"
log "Install complete. Services are NOT started by install.sh; run scripts/start.sh."
