#!/usr/bin/env bash
# R06 read-only runtime probe for the Rspamd/Redis network isolation.
# Requires a running stack in the current rootless Podman storage (deployment,
# lab or stateless profile) and does not change any container/network/volume.
#
# Verifies N01/N02/N03 runtime facts:
#   - both project networks exist with the expected identity (bridge/internal/subnet)
#   - Redis attached ONLY to the internal network; Rspamd dual-homed; Unbound original only
#   - Redis/Unbound publish no ports; Rspamd publishes only 127.0.0.1:11332-11334
#   - Redis has no IPv4/IPv6 default route; Rspamd keeps IPv4 default via 10.222.0.1
#   - direct external-IP TCP control succeeds from Rspamd but is unreachable from Redis
#   - Redis external DNS fails (secondary evidence only, not used alone)
#   - Rspamd resolves the Redis alias over the internal network; Redis auth works and
#     missing/wrong credentials are rejected; AOF persistence enabled
#
# Egress target: R06_EGRESS_TARGET_IP (default 1.1.1.1) and
# R06_EGRESS_TARGET_PORT (default 443) -- a neutral, authorized reachability
# control (TLS port of a public DNS resolver), not a spam/abuse service.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
# shellcheck source=../scripts/common.sh
source "${PROJECT_DIR}/scripts/common.sh"
set +e

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
section() { printf '\n== %s\n' "$*"; }
expect_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then ok "$desc ($actual)"; else bad "$desc: expected '$expected', got '$actual'"; fi
}
expect_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then ok "$desc"; else bad "$desc (missing '$needle')"; fi
}
expect_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then bad "$desc (unexpected '$needle')"; else ok "$desc"; fi
}

TARGET_IP="${R06_EGRESS_TARGET_IP:-1.1.1.1}"
TARGET_PORT="${R06_EGRESS_TARGET_PORT:-443}"
case "$TARGET_IP" in
  *[!0-9.]*|"") echo "Invalid R06_EGRESS_TARGET_IP (IPv4 literal required): $TARGET_IP" >&2; exit 2 ;;
esac
[[ "$TARGET_PORT" =~ ^[0-9]+$ ]] || { echo "Invalid R06_EGRESS_TARGET_PORT: $TARGET_PORT" >&2; exit 2; }

require_rootless_podman
require_cmd python3
for c in podman-rspamd-redis podman-rspamd-rspamd podman-rspamd-unbound; do
  podman container exists "$c" >/dev/null 2>&1 || { echo "Missing running container: $c" >&2; exit 2; }
done
for c in podman-rspamd-redis podman-rspamd-rspamd podman-rspamd-unbound; do
  state="$(podman inspect "$c" --format '{{.State.Status}}' 2>/dev/null)"
  [[ "$state" == "running" ]] || { echo "Container $c is not running (state=$state)" >&2; exit 2; }
done

section "N01 networks and attachment"
for net in "${NETWORKS[@]}"; do
  if ! n_json="$(podman network inspect "$net" 2>&1)"; then
    bad "network inspect failed for $net: $n_json"
    continue
  fi
  if reason="$(R06_NET_JSON="$n_json" network_json_matches_expected "$net")"; then
    ok "network $net matches expected identity/config (driver/internal/subnet/labels)"
  else
    bad "network $net identity/config mismatch: $reason"
  fi
done

redis_nets="$(podman inspect podman-rspamd-redis --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}}/{{$v.Gateway}} {{end}}' 2>&1)"
rspamd_nets="$(podman inspect podman-rspamd-rspamd --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}}/{{$v.Gateway}} {{end}}' 2>&1)"
unbound_nets="$(podman inspect podman-rspamd-unbound --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}}/{{$v.Gateway}} {{end}}' 2>&1)"
expect_eq "Redis attached ONLY to internal network with new IP 10.222.1.2" "${REDIS_NETWORK}=${REDIS_NETWORK_REDIS_IP}/${REDIS_NETWORK_GATEWAY} " "$redis_nets"
expect_contains "Rspamd attached to original network 10.222.0.4" "${NETWORK}=10.222.0.4/${NETWORK_GATEWAY} " "$rspamd_nets"
expect_contains "Rspamd attached to internal network 10.222.1.3" "${REDIS_NETWORK}=${REDIS_NETWORK_RSPAMD_IP}/${REDIS_NETWORK_GATEWAY} " "$rspamd_nets"
expect_not_contains "Rspamd has no third network" "podman0" "$rspamd_nets"
expect_eq "Unbound attached ONLY to original network 10.222.0.2" "${NETWORK}=10.222.0.2/${NETWORK_GATEWAY} " "$unbound_nets"

ports="$(podman port podman-rspamd-rspamd 2>&1)"
expect_contains "Rspamd Milter published on loopback 11332" "127.0.0.1:11332" "$ports"
expect_contains "Rspamd normal worker published on loopback 11333" "127.0.0.1:11333" "$ports"
expect_contains "Rspamd controller published on loopback 11334" "127.0.0.1:11334" "$ports"
expect_not_contains "Rspamd publishes no wildcard address" "0.0.0.0" "$ports"
expect_eq "Redis publishes no host port" "" "$(podman port podman-rspamd-redis 2>/dev/null || true)"
expect_eq "Unbound publishes no host port" "" "$(podman port podman-rspamd-unbound 2>/dev/null || true)"

section "N02 routes and egress controls"
redis_route="$(podman exec podman-rspamd-redis cat /proc/net/route 2>&1)"
rspamd_route="$(podman exec podman-rspamd-rspamd cat /proc/net/route 2>&1)"
redis_route6="$(podman exec podman-rspamd-redis cat /proc/net/ipv6_route 2>&1)"
rspamd_route6="$(podman exec podman-rspamd-rspamd cat /proc/net/ipv6_route 2>&1)"
route_check() {
  local which="$1" text="$2"
  ROUTE_WHICH="$which" ROUTE_TEXT="$text" python3 - <<'PY'
import ipaddress, os, sys
which = os.environ["ROUTE_WHICH"]
lines = os.environ["ROUTE_TEXT"].splitlines()
def ipv4(h):
    b = bytes.fromhex(h)
    return str(ipaddress.IPv4Address(b[::-1]))
entries = []
for line in lines[1:]:
    parts = line.split()
    if len(parts) >= 8:
        entries.append((parts[0], ipv4(parts[1]), ipv4(parts[2]), ipv4(parts[7]), parts[3]))
defaults = [e for e in entries if e[1] == "0.0.0.0" and e[3] == "0.0.0.0"]
print(f"{which}_ipv4_routes=" + ";".join(f"{i}:{d}/{m}->{g}(flags={f})" for i, d, g, m, f in entries))
if which == "redis":
    if defaults:
        print("FAIL redis has IPv4 default route")
        sys.exit(1)
    if not any(d == "10.222.1.0" and m == "255.255.255.0" for i, d, g, m, f in entries):
        print("FAIL redis missing connected 10.222.1.0/24 route")
        sys.exit(1)
    print("OK   Redis has no IPv4 default/default-mask route; only connected internal 10.222.1.0/24")
else:
    if not any(d == "0.0.0.0" and m == "0.0.0.0" and g == "10.222.0.1" for i, d, g, m, f in entries):
        print("FAIL rspamd missing IPv4 default route via 10.222.0.1")
        sys.exit(1)
    if not any(d == "10.222.1.0" and m == "255.255.255.0" for i, d, g, m, f in entries):
        print("FAIL rspamd missing internal 10.222.1.0/24 route")
        sys.exit(1)
    print("OK   Rspamd keeps IPv4 default route via 10.222.0.1 and internal 10.222.1.0/24 route")
PY
}
expect_eq "Redis IPv4 routing table check" 0 "$(route_check redis "$redis_route" >/dev/null 2>&1; echo $?)"
route_check redis "$redis_route" | sed 's/^/  route: /'
expect_eq "Rspamd IPv4 routing table check" 0 "$(route_check rspamd "$rspamd_route" >/dev/null 2>&1; echo $?)"
route_check rspamd "$rspamd_route" | sed 's/^/  route: /'
# control values for logging (stdout of route_check is captured above only for validation)
route_check redis "$redis_route" | grep -q '^OK' && ok "Redis route output confirms no default route" || bad "Redis route output did not confirm isolation"
route_check rspamd "$rspamd_route" | grep -q '^OK' && ok "Rspamd route output confirms egress default retained" || bad "Rspamd route output did not confirm default route"

ipv6_check() {
  local which="$1" text="$2"
  ROUTE_WHICH="$which" ROUTE_TEXT="$text" python3 - <<'PY'
import os, sys
which = os.environ["ROUTE_WHICH"]
defaults = []
for line in os.environ["ROUTE_TEXT"].splitlines():
    p = line.split()
    if len(p) < 10:
        continue
    dest, plen, iface = p[0], p[1], p[9]
    if plen == "00" and dest == "0" * 32 and iface != "lo":
        defaults.append(iface)
if defaults:
    print(f"{which}_ipv6_default_ifaces={','.join(defaults)}")
    sys.exit(1)
print(f"{which}_ipv6_default_routes=none")
PY
}
expect_eq "Redis has no IPv6 default route (network ipv6_enabled=false)" 0 "$(ipv6_check redis "$redis_route6" >/dev/null 2>&1; echo $?)"
ipv6_check redis "$redis_route6" | sed 's/^/  ipv6: /'
expect_eq "Rspamd has no IPv6 default route (network ipv6_enabled=false)" 0 "$(ipv6_check rspamd "$rspamd_route6" >/dev/null 2>&1; echo $?)"
ipv6_check rspamd "$rspamd_route6" | sed 's/^/  ipv6: /'

tcp_probe() {
  local container="$1" target="$2" port="$3" t0 t1 rc err
  t0="$(date +%s%3N)"
  if [[ "$container" == "host" ]]; then
    err="$(timeout 5 bash -c "exec 3<>/dev/tcp/${target}/${port}" 2>&1)"; rc=$?
  else
    err="$(podman exec "$container" timeout 5 bash -c "exec 3<>/dev/tcp/${target}/${port}" 2>&1)"; rc=$?
  fi
  t1="$(date +%s%3N)"
  printf 'rc=%s elapsed_ms=%s err=%s' "$rc" "$((t1 - t0))" "$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-180)"
}
host_tcp="$(tcp_probe host "$TARGET_IP" "$TARGET_PORT")"
rspamd_tcp="$(tcp_probe podman-rspamd-rspamd "$TARGET_IP" "$TARGET_PORT")"
redis_tcp="$(tcp_probe podman-rspamd-redis "$TARGET_IP" "$TARGET_PORT")"
printf '  egress target=%s:%s\n  host_control: %s\n  rspamd_control: %s\n  redis_negative: %s\n' "$TARGET_IP" "$TARGET_PORT" "$host_tcp" "$rspamd_tcp" "$redis_tcp"
expect_contains "positive control: host reaches external TCP target" "rc=0 " "$host_tcp"
expect_contains "positive control: Rspamd reaches external TCP target (egress kept)" "rc=0 " "$rspamd_tcp"
if [[ "$redis_tcp" != rc=0* ]] && grep -Eq 'Network is unreachable|No route to host' <<<"$redis_tcp"; then
  ok "Redis direct external IP TCP fails by route isolation (not DNS; not destination timeout)"
else
  bad "Redis direct external IP TCP did not fail with route-unreachable: $redis_tcp"
fi
redis_dns="$(podman exec podman-rspamd-redis timeout 5 getent hosts example.com 2>&1)"; redis_dns_rc=$?
printf '  redis_external_dns_rc=%s output=%s\n' "$redis_dns_rc" "$(printf '%s' "$redis_dns" | tr '\n' ' ' | cut -c1-120)"
if [[ "$redis_dns_rc" -ne 0 ]]; then ok "Redis cannot resolve external DNS names (secondary evidence only)"; else bad "Redis unexpectedly resolved external DNS: $redis_dns"; fi
redis_to_rspamd="$(tcp_probe podman-rspamd-redis 10.222.1.3 11333)"
printf '  redis_to_rspamd_internal: %s\n' "$redis_to_rspamd"
expect_contains "Redis reaches Rspamd on the internal network (negative control is not a broken network)" "rc=0 " "$redis_to_rspamd"
redis_to_orig="$(tcp_probe podman-rspamd-redis 10.222.0.1 80)"
printf '  redis_to_original_gateway: %s\n' "$redis_to_orig"
if [[ "$redis_to_orig" != rc=0* ]] && grep -Eq 'Network is unreachable|No route to host' <<<"$redis_to_orig"; then
  ok "Redis has no path to the original network/gateway"
else
  bad "Redis unexpectedly reached original gateway: $redis_to_orig"
fi

section "N03 Redis alias, auth and persistence"
alias_out="$(podman exec podman-rspamd-rspamd getent hosts podman-rspamd-redis 2>&1)"
expect_contains "Rspamd resolves podman-rspamd-redis to 10.222.1.2 via Aardvark" "10.222.1.2" "$alias_out"
expect_not_contains "Rspamd does not resolve old Redis IP 10.222.0.3" "10.222.0.3" "$alias_out"
probe_out="$(bash "${TESTS_DIR}/redis_probe.sh" 2>&1)"; probe_rc=$?
printf '%s\n' "$probe_out" | grep -E '^(auth_ping|noauth_ping|wrongpass_ping|has_bayes|dbsize)=' | sed 's/^/  redis: /'
expect_eq "Redis probe exit code" 0 "$probe_rc"
expect_contains "Redis authenticated PING returns PONG" "auth_ping=PONG" "$probe_out"
expect_contains "Redis rejects unauthenticated PING" "noauth_ping=NOAUTH" "$probe_out"
expect_contains "Redis rejects wrong password" "WRONGPASS" "$probe_out"
persist="$(podman exec podman-rspamd-redis bash -c 'redis-cli -h 127.0.0.1 info persistence 2>/dev/null' 2>&1)"
# info persistence without auth returns NOAUTH; read secret inside container
persist="$(podman exec podman-rspamd-redis bash -c 'export REDISCLI_AUTH="$(sed -n "s/^requirepass //p" /run/secrets/podman-rspamd-redis-server-auth)"; redis-cli -h 127.0.0.1 info persistence' 2>&1)"
expect_contains "Redis AOF persistence enabled" "aof_enabled:1" "$(tr -d '\r' <<<"$persist")"
data_ls="$(podman exec podman-rspamd-redis ls -la /data 2>&1)"
expect_contains "Redis data volume contains AOF appendonlydir" "appendonlydir" "$data_ls"
expect_not_contains "Redis persistence output contains no secret" "requirepass" "$persist"
expect_not_contains "Redis data listing contains no secret file" "redis-password" "$data_ls"

echo
echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s egress_target=%s:%s\n' "$PASS" "$FAIL" "$TARGET_IP" "$TARGET_PORT"
[[ "$FAIL" -eq 0 ]]
