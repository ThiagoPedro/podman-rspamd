#!/bin/bash
# Container-local liveness check: Unbound must accept TCP connections on 5335.
set -euo pipefail
exec 3<>/dev/tcp/127.0.0.1/5335
