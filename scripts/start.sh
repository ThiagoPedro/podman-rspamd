#!/usr/bin/env bash
# Start podman-rspamd in dependency order and wait for health AND readiness.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

require_rootless_podman
require_cmd python3 ip
systemctl --user cat podman-rspamd-rspamd.service >/dev/null 2>&1 \
  || die "Quadlets are not installed; run scripts/install.sh first."

# Fail closed if an existing project network diverges from the expected
# identity/config or if another Podman network/host route overlaps project
# subnets. Quadlet network units use --ignore and do not update existing nets.
if ! network_preflight_out="$(validate_project_networks_preflight)"; then
  printf '%s\n' "$network_preflight_out" >&2
  die "Network preflight refused; services were not started."
fi
log "$network_preflight_out"

log "Starting Unbound and Redis dependencies"
systemctl --user start podman-rspamd-unbound.service podman-rspamd-redis.service
if ! wait_for_health "podman-rspamd-unbound" 60; then
  container_health_summary podman-rspamd-unbound || true
  die "podman-rspamd-unbound did not become healthy within 60s (inspect journalctl --user -u podman-rspamd-unbound.service and podman logs podman-rspamd-unbound)."
fi
if ! wait_for_health "podman-rspamd-redis" 60; then
  container_health_summary podman-rspamd-redis || true
  die "podman-rspamd-redis did not become healthy within 60s (inspect journalctl --user -u podman-rspamd-redis.service and podman logs podman-rspamd-redis)."
fi

log "Starting Rspamd"
systemctl --user start podman-rspamd-rspamd.service
if ! wait_for_health "podman-rspamd-rspamd" 90; then
  container_health_summary podman-rspamd-rspamd || true
  die "podman-rspamd-rspamd did not become healthy within 90s (inspect journalctl --user -u podman-rspamd-rspamd.service and podman logs podman-rspamd-rspamd)."
fi

# Readiness is distinct from liveness/Podman health: authenticated /ready on
# the controller plus dependency health. The probe never prints the password.
log "Checking Rspamd readiness (authenticated controller /ready)"
ready_ok=0
ready_out="not checked"
for _ in $(seq 1 30); do
  if ready_out="$(PODMAN_RSPAMD_CONTROLLER_PW_FILE="${PODMAN_RSPAMD_HOME}/secrets/controller-password" \
      python3 "${PODMAN_RSPAMD_HOME}/config/healthchecks/rspamd-readiness.py" 2>&1)"; then
    ready_ok=1
    break
  fi
  sleep 2
done
if [[ "$ready_ok" -ne 1 ]]; then
  printf '%s\n' "$ready_out" >&2
  die "podman-rspamd-rspamd liveness is healthy but readiness /ready did not succeed within 60s (inspect controller logs and password file permissions)."
fi
log "Rspamd readiness OK: ${ready_out}"

log "All containers healthy and Rspamd ready"
container_health_summary podman-rspamd-unbound podman-rspamd-redis podman-rspamd-rspamd
"${PODMAN_CMD[@]}" ps --filter name=podman-rspamd --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
