#!/bin/bash
# Container-local LIVENESS check (Podman HealthCmd): the controller /ping
# endpoint must answer HTTP 200 with "pong". /ping is unauthenticated by
# design. Readiness (authenticated /ready plus dependency health) is checked
# separately by config/healthchecks/rspamd-readiness.py from the host.
set -euo pipefail
exec 3<>/dev/tcp/127.0.0.1/11334
printf 'GET /ping HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n' >&3
response="$(cat <&3)"
[[ "$response" == *"200 OK"* && "$response" == *"pong"* ]]
