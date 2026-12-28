#!/usr/bin/env bash
# Stop podman-rspamd services (Rspamd first, then Redis and Unbound). Data kept.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

require_cmd systemctl
for svc in podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service; do
  if systemctl --user cat "$svc" >/dev/null 2>&1; then
    systemctl --user stop "$svc" || true
  fi
done
container_health_summary podman-rspamd-rspamd podman-rspamd-redis podman-rspamd-unbound || true
log "Services stopped (containers absent or stopped; volumes/secrets/config preserved)."
