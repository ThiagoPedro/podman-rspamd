#!/usr/bin/env bash
# Sanitized Redis probe for podman-rspamd.
# Authentication is read inside the container from the Podman secret and passed
# through REDISCLI_AUTH (never argv, never printed). Output contains only
# status words and key-family counts, never secret values.
# Env: PODMAN_CMD (default "podman"; may include global Podman options),
#      REDIS_CONTAINER (default podman-rspamd-redis).
# Usage: bash tests/redis_probe.sh
set -euo pipefail
read -r -a P_CMD <<<"${PODMAN_CMD:-podman}"
container="${REDIS_CONTAINER:-podman-rspamd-redis}"
"${P_CMD[@]}" exec -i "$container" bash -s <<'EOS'
set -euo pipefail
secret=/run/secrets/podman-rspamd-redis-server-auth
auth="$(sed -n 's/^requirepass //p' "$secret")"
[[ -n "$auth" ]]

export REDISCLI_AUTH="$auth"
echo "auth_ping=$(redis-cli -h 127.0.0.1 ping)"
echo "dbsize=$(redis-cli -h 127.0.0.1 dbsize)"
echo "has_bayes_spam_keys=$(redis-cli -h 127.0.0.1 exists BAYES_SPAM_keys)"
echo "has_bayes_ham_keys=$(redis-cli -h 127.0.0.1 exists BAYES_HAM_keys)"
echo "bayes_spam_token_entries=$(redis-cli -h 127.0.0.1 scard BAYES_SPAM_keys 2>/dev/null || echo 0)"
echo "bayes_ham_token_entries=$(redis-cli -h 127.0.0.1 scard BAYES_HAM_keys 2>/dev/null || echo 0)"
echo "key_families:"
redis-cli -h 127.0.0.1 --scan --pattern '*' | awk '
  /^RS_[0-9]+$/ { rs_tokens++; next }
  /^rs_history/ { history++; next }
  /^rg[a-z0-9]+$/ { greylist++; next }
  { print "  key=" $0; next }
  END {
    if (rs_tokens) print "  RS_<token-hash>=" rs_tokens
    if (history) print "  rs_history*=" history
    if (greylist) print "  rg* (greylist)=" greylist
  }' | sort
echo "keyspace:"
redis-cli -h 127.0.0.1 info keyspace | tr -d '\r' | grep -E '^#|^db' | sed 's/^/  /'
unset REDISCLI_AUTH
echo "noauth_ping=$(redis-cli -h 127.0.0.1 ping 2>&1 | head -1 || true)"
echo "wrongpass_ping=$(REDISCLI_AUTH=wrong-podman-rspamd-password-not-the-secret redis-cli -h 127.0.0.1 ping 2>&1 | head -1 || true)"
EOS
