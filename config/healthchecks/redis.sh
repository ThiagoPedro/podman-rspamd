#!/bin/bash
# Container-local liveness check: authenticated PING against loopback Redis.
# The password is read from the mounted Podman secret and passed through
# REDISCLI_AUTH (not argv), so it never appears on the redis-cli command line.
set -euo pipefail
secret_file=/run/secrets/podman-rspamd-redis-server-auth
auth="$(sed -n 's/^requirepass //p' "$secret_file")"
[[ -n "$auth" ]]
export REDISCLI_AUTH="$auth"
redis-cli -h 127.0.0.1 ping | grep -qx 'PONG'
