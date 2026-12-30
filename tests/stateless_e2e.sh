#!/usr/bin/env bash
# Real Quadlet + systemd --user E2E for the opt-in `stateless` profile and
# rollback to the default `deployment` profile.
#
# SAFETY: this test installs into the current user's ${HOME}/podman-rspamd,
# $HOME/.config/containers/systemd and rootless Podman storage, publishes
# loopback ports 11332-11334 and uses the two R06 rootless networks
# (podman-rspamd-net 10.222.0.0/24 and internal podman-rspamd-redis-net
# 10.222.1.0/24).
# Run it ONLY as a disposable test Linux user (dedicated HOME, XDG_RUNTIME_DIR
# and systemd --user manager), never in the operator's real HOME or alongside
# another podman-rspamd/lab stack in the same user namespace.
# Required guard: PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1
#
# Prerequisites: rootless Podman 5.4.2+, Buildah, Python 3, systemd user
# manager running, locked Rspamd/Unbound images present (or archives supplied
# with --rspamd-archive/--unbound-archive) and the pinned Redis image present
# or pullable from its digest.
#
# Usage:
#   PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 bash tests/stateless_e2e.sh \
#       [--rspamd-archive PATH] [--unbound-archive PATH]
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
# shellcheck source=../scripts/common.sh
source "${PROJECT_DIR}/scripts/common.sh"
set +e

RSPAMD_ARCHIVE="${RSPAMD_OCI_ARCHIVE:-}"
UNBOUND_ARCHIVE="${UNBOUND_OCI_ARCHIVE:-}"
while (($#)); do
  case "$1" in
    --rspamd-archive) [[ $# -ge 2 ]] || { echo "--rspamd-archive requires a path" >&2; exit 2; }; RSPAMD_ARCHIVE="$2"; shift 2 ;;
    --unbound-archive) [[ $# -ge 2 ]] || { echo "--unbound-archive requires a path" >&2; exit 2; }; UNBOUND_ARCHIVE="$2"; shift 2 ;;
    *) echo "Usage: $0 [--rspamd-archive PATH] [--unbound-archive PATH]" >&2; exit 2 ;;
  esac
done

if [[ "${PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST:-}" != "1" ]]; then
  echo "REFUSING: set PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 and run ONLY as a disposable test user." >&2
  exit 2
fi
[[ "$(id -u)" -ne 0 ]] || { echo "Do not run as root." >&2; exit 2; }
require_cmd podman systemctl python3 sha256sum tar find getent
require_rootless_podman

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
section() { printf '\n== %s\n' "$*"; }
expect_eq() { local d="$1" e="$2" a="$3"; if [[ "$a" == "$e" ]]; then ok "$d ($a)"; else bad "$d: expected '$e', got '$a'"; fi; }
expect_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then ok "$d"; else bad "$d (missing '$n')"; fi; }
expect_not_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then bad "$d (unexpected '$n')"; else ok "$d"; fi; }
preflight_fail() {
  printf '\nPREFLIGHT_REFUSED: %s\n' "$*" >&2
  printf 'PREFLIGHT_REFUSED: no project resource was created or removed.\n' >&2
  exit 10
}

# --- Execution marker/lock and ownership record (C1 safety) ---------------
# These live only in our private temp dir and a per-user lock directory under
# $HOME/.cache; neither is a project resource. Destructive cleanup is armed
# ONLY after the complete fail-closed preflight below succeeds.
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-stateless-e2e.XXXXXX")" \
  || { echo "Cannot create private temp dir" >&2; exit 2; }
BACKUP="$TMP_ROOT/backup"
TMPCTL="$TMP_ROOT/tmp"
mkdir -p "$TMPCTL" && chmod 700 "$TMP_ROOT" "$TMPCTL"
OWNED_FILE="$TMP_ROOT/owned.tsv"
TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
printf '%s\n' "$TOKEN" > "$TMP_ROOT/token"
chmod 600 "$TMP_ROOT/token"
LOCK_DIR="${HOME}/.cache/podman-rspamd-stateless-e2e.lock"
mkdir -p "${HOME}/.cache"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "REFUSING: another stateless_e2e run appears active (lock exists: ${LOCK_DIR}). Verify manually and remove the stale lock only if no run is active." >&2
  rm -rf -- "$TMP_ROOT" 2>/dev/null || true
  exit 2
fi
LOCK_OWNED=1
printf '%s\n' "$TOKEN" > "${LOCK_DIR}/owner"
PREFLIGHT_DONE=0
DESTRUCTIVE_ARMED=0

# Capture identities (IDs/labels/hashes) of every project resource currently
# present. Called after each state-changing step (and immediately after a
# failed install) so cleanup never removes by name alone.
record_owned_resources() {
  local tmpf="$TMP_ROOT/owned.tsv.new" c id info s v f sha
  [[ -f "$TMP_ROOT/token" && "$(cat "$TMP_ROOT/token" 2>/dev/null)" == "$TOKEN" ]] || return 1
  : > "$tmpf" || return 1
  for c in podman-rspamd-rspamd podman-rspamd-redis podman-rspamd-unbound; do
    if podman container exists "$c" >/dev/null 2>&1; then
      id="$(podman inspect "$c" --format '{{.Id}}' 2>/dev/null)" || return 1
      printf 'container\t%s\t%s\n' "$c" "$id" >> "$tmpf" || return 1
    fi
  done
  for v in podman-rspamd-rspamd-data podman-rspamd-redis-data; do
    if podman volume exists "$v" >/dev/null 2>&1; then
      info="$(podman volume inspect "$v" --format '{{.CreatedAt}}|{{index .Labels "io.github.thiagopedro.podman-rspamd.project"}}' 2>/dev/null)" || return 1
      printf 'volume\t%s\t%s\n' "$v" "$info" >> "$tmpf" || return 1
    fi
  done
  for s in podman-rspamd-controller-auth podman-rspamd-redis-client-auth podman-rspamd-redis-server-auth; do
    if podman secret exists "$s" >/dev/null 2>&1; then
      id="$(podman secret inspect "$s" --format '{{.ID}}' 2>/dev/null)" || return 1
      printf 'secret\t%s\t%s\n' "$s" "$id" >> "$tmpf" || return 1
    fi
  done
  for net in "${NETWORKS[@]}"; do
    if podman network exists "$net" >/dev/null 2>&1; then
      id="$(podman network inspect "$net" --format '{{.ID}}' 2>/dev/null)" || return 1
      printf 'network\t%s\t%s\n' "$net" "$id" >> "$tmpf" || return 1
    fi
  done
  if [[ -d "${HOME}/.config/containers/systemd" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      sha="$(sha256sum "$f" 2>/dev/null | awk '{print $1}')" || return 1
      printf 'quadlet\t%s\t%s\n' "$f" "$sha" >> "$tmpf" || return 1
    done < <(find "${HOME}/.config/containers/systemd" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null)
  fi
  if [[ -e "${HOME}/podman-rspamd" || -L "${HOME}/podman-rspamd" ]]; then
    local marker_val="none"
    [[ -f "${HOME}/podman-rspamd/INSTALL_PROFILE" ]] && marker_val="$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE" 2>/dev/null || echo unreadable)"
    printf 'state\t%s\t%s\n' "${HOME}/podman-rspamd" "$marker_val" >> "$tmpf" || return 1
  fi
  mv -f "$tmpf" "$OWNED_FILE" || return 1
}

# Verify that every currently present project resource matches an identity in
# OUR ownership record (and the execution marker/lock still belong to us).
verify_owned_resources() {
  local cur="$TMP_ROOT/owned.current" c id info s v f sha line
  [[ -n "${TOKEN:-}" && -f "$TMP_ROOT/token" && "$(cat "$TMP_ROOT/token" 2>/dev/null)" == "$TOKEN" ]] || return 1
  [[ -f "${LOCK_DIR}/owner" && "$(cat "${LOCK_DIR}/owner" 2>/dev/null)" == "$TOKEN" ]] || return 1
  [[ -f "$OWNED_FILE" ]] || return 1
  : > "$cur" || return 1
  for c in podman-rspamd-rspamd podman-rspamd-redis podman-rspamd-unbound; do
    if podman container exists "$c" >/dev/null 2>&1; then
      id="$(podman inspect "$c" --format '{{.Id}}' 2>/dev/null)" || return 1
      printf 'container\t%s\t%s\n' "$c" "$id" >> "$cur" || return 1
    fi
  done
  for v in podman-rspamd-rspamd-data podman-rspamd-redis-data; do
    if podman volume exists "$v" >/dev/null 2>&1; then
      info="$(podman volume inspect "$v" --format '{{.CreatedAt}}|{{index .Labels "io.github.thiagopedro.podman-rspamd.project"}}' 2>/dev/null)" || return 1
      printf 'volume\t%s\t%s\n' "$v" "$info" >> "$cur" || return 1
    fi
  done
  for s in podman-rspamd-controller-auth podman-rspamd-redis-client-auth podman-rspamd-redis-server-auth; do
    if podman secret exists "$s" >/dev/null 2>&1; then
      id="$(podman secret inspect "$s" --format '{{.ID}}' 2>/dev/null)" || return 1
      printf 'secret\t%s\t%s\n' "$s" "$id" >> "$cur" || return 1
    fi
  done
  for net in "${NETWORKS[@]}"; do
    if podman network exists "$net" >/dev/null 2>&1; then
      id="$(podman network inspect "$net" --format '{{.ID}}' 2>/dev/null)" || return 1
      printf 'network\t%s\t%s\n' "$net" "$id" >> "$cur" || return 1
    fi
  done
  if [[ -d "${HOME}/.config/containers/systemd" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      sha="$(sha256sum "$f" 2>/dev/null | awk '{print $1}')" || return 1
      printf 'quadlet\t%s\t%s\n' "$f" "$sha" >> "$cur" || return 1
    done < <(find "${HOME}/.config/containers/systemd" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null)
  fi
  if [[ -e "${HOME}/podman-rspamd" || -L "${HOME}/podman-rspamd" ]]; then
    local marker_val="none"
    [[ -f "${HOME}/podman-rspamd/INSTALL_PROFILE" ]] && marker_val="$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE" 2>/dev/null || echo unreadable)"
    printf 'state\t%s\t%s\n' "${HOME}/podman-rspamd" "$marker_val" >> "$cur" || return 1
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    grep -Fxq -- "$line" "$OWNED_FILE" || return 1
  done < "$cur"
  return 0
}

cleanup_owned_resources() {
  local c s v f p line id info sha ok
  [[ "$PREFLIGHT_DONE" -eq 1 && "$DESTRUCTIVE_ARMED" -eq 1 ]] || return 0
  # Ensure ownership snapshot exists for a failed step; proof is the passed
  # preflight (zero resources), the held exclusive lock and our token.
  if [[ ! -f "$OWNED_FILE" ]]; then
    record_owned_resources || return 1
  fi
  if ! verify_owned_resources; then
    printf 'WARNING: cleanup refused: current resources do not match this execution ownership record; nothing was removed.\n' >&2
    return 1
  fi
  # Stop project units if systemd user is present (exact unit names only).
  if command -v systemctl >/dev/null 2>&1; then
    for s in "${UNIT_SERVICES[@]}"; do
      if systemctl --user cat "$s" >/dev/null 2>&1; then
        systemctl --user stop "$s" >/dev/null 2>&1 || true
      fi
    done
  fi
  # Remove only Quadlet files whose current hash matches our record.
  if [[ -d "${HOME}/.config/containers/systemd" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      sha="$(sha256sum "$f" 2>/dev/null | awk '{print $1}')"
      if grep -Fxq -- "$(printf 'quadlet\t%s\t%s' "$f" "$sha")" "$OWNED_FILE"; then
        rm -f -- "$f"
      fi
    done < <(find "${HOME}/.config/containers/systemd" -maxdepth 1 -type f -name 'podman-rspamd-*' -print 2>/dev/null)
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  # Containers: verify exact ID before removal.
  for c in podman-rspamd-rspamd podman-rspamd-redis podman-rspamd-unbound; do
    if podman container exists "$c" >/dev/null 2>&1; then
      id="$(podman inspect "$c" --format '{{.Id}}' 2>/dev/null)"
      if grep -Fxq -- "$(printf 'container\t%s\t%s' "$c" "$id")" "$OWNED_FILE"; then
        podman rm -f "$c" >/dev/null 2>&1 || true
      fi
    fi
  done
  # Secrets: verify exact ID before removal.
  for s in podman-rspamd-controller-auth podman-rspamd-redis-client-auth podman-rspamd-redis-server-auth; do
    if podman secret exists "$s" >/dev/null 2>&1; then
      id="$(podman secret inspect "$s" --format '{{.ID}}' 2>/dev/null)"
      if grep -Fxq -- "$(printf 'secret\t%s\t%s' "$s" "$id")" "$OWNED_FILE"; then
        podman secret rm "$s" >/dev/null 2>&1 || true
      fi
    fi
  done
  for net in "${NETWORKS[@]}"; do
    if podman network exists "$net" >/dev/null 2>&1; then
      id="$(podman network inspect "$net" --format '{{.ID}}' 2>/dev/null)"
      if grep -Fxq -- "$(printf 'network\t%s\t%s' "$net" "$id")" "$OWNED_FILE"; then
        podman network rm "$net" >/dev/null 2>&1 || true
      fi
    fi
  done
  # Volumes: verify creation identity/label before removal.
  for v in podman-rspamd-rspamd-data podman-rspamd-redis-data; do
    if podman volume exists "$v" >/dev/null 2>&1; then
      info="$(podman volume inspect "$v" --format '{{.CreatedAt}}|{{index .Labels "io.github.thiagopedro.podman-rspamd.project"}}' 2>/dev/null)"
      if grep -Fxq -- "$(printf 'volume\t%s\t%s' "$v" "$info")" "$OWNED_FILE"; then
        podman volume rm "$v" >/dev/null 2>&1 || true
      fi
    fi
  done
  # State directory: only the exact recorded path.
  if [[ -e "${HOME}/podman-rspamd" || -L "${HOME}/podman-rspamd" ]]; then
    local marker_val="none"
    [[ -f "${HOME}/podman-rspamd/INSTALL_PROFILE" ]] && marker_val="$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE" 2>/dev/null || echo unreadable)"
    if grep -Fxq -- "$(printf 'state\t%s\t%s' "${HOME}/podman-rspamd" "$marker_val")" "$OWNED_FILE"; then
      rm -rf -- "${HOME}/podman-rspamd"
    fi
  fi
  return 0
}

cleanup() {
  local rc=$?
  trap - EXIT
  if [[ "$PREFLIGHT_DONE" -eq 1 && "$DESTRUCTIVE_ARMED" -eq 1 ]]; then
    cleanup_owned_resources || true
  fi
  if [[ "${LOCK_OWNED:-0}" -eq 1 && -f "${LOCK_DIR}/owner" && "$(cat "${LOCK_DIR}/owner" 2>/dev/null)" == "${TOKEN:-__none__}" ]]; then
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
  fi
  rm -rf -- "${TMP_ROOT:-}" 2>/dev/null || true
  exit "$rc"
}
trap cleanup EXIT

redis_cli() {
  podman exec podman-rspamd-redis bash -c 'export REDISCLI_AUTH="$(sed -n "s/^requirepass //p" /run/secrets/podman-rspamd-redis-server-auth)"; redis-cli -h 127.0.0.1 "$@"' _ "$@" 2>/dev/null
}
wait_healthy() {
  local c="$1" timeout="${2:-90}" start=$SECONDS h
  while (( SECONDS - start < timeout )); do
    h="$(podman inspect "$c" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null)"
    [[ "$h" == "healthy" ]] && return 0
    sleep 2
  done
  return 1
}
checks() { (cd "$TESTS_DIR" && python3 stateless_checks.py "$@" 2>&1); }
http_checks() { (cd "$TESTS_DIR" && python3 http_checks.py "$@" 2>&1); }
tmpfs_summary() {
  podman exec podman-rspamd-rspamd bash -c '
    echo "fstype=$(stat -f -c %T /var/lib/rspamd)"
    echo "owner_mode=$(stat -c "%u:%g %a" /var/lib/rspamd)"
    echo "tmpfs_entries=$(find /var/lib/rspamd -mindepth 1 | wc -l)"
    echo "hs_zst_files=$(find /var/lib/rspamd -maxdepth 1 -name "*.hs.zst" | wc -l)"
    echo "dynconf_json_files=$(find /var/lib/rspamd -maxdepth 1 -name "rspamd_dynconf.json*" | wc -l)"
    echo "data_scope_lock=$(find /var/lib/rspamd -maxdepth 1 -name "default.scope.lock" | wc -l)"
  ' 2>/dev/null
}

section "0. Fail-closed preflight (disposable test user; clean project namespace)"
echo "user=$(id -un) uid=$(id -u) home=$HOME runtime=${XDG_RUNTIME_DIR:-unset}"
echo "podman=$(podman --version) buildah=$(buildah --version | head -1)"
# User/HOME/systemd/storage coherence and absence of ALL project resources.
# Any inspection error or collision aborts here (exit 10) BEFORE images are
# imported/pulled, install.sh runs, or destructive cleanup is armed.
[[ -n "${HOME:-}" && "$HOME" == /* && "$HOME" != "/" && "$HOME" != "/root" ]] \
  || preflight_fail "HOME is not a disposable absolute user home: '${HOME:-}'"
[[ -d "$HOME" && -w "$HOME" && -O "$HOME" ]] || preflight_fail "HOME is missing, not writable or not owned by the current user: $HOME"
passwd_home="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)" || preflight_fail "getent passwd failed"
[[ "$passwd_home" == "$HOME" ]] || preflight_fail "HOME ($HOME) does not match passwd home ($passwd_home)"
[[ -z "${PODMAN_RSPAMD_PODMAN:-}" ]] || preflight_fail "PODMAN_RSPAMD_PODMAN must be unset for real Quadlet/systemd test"
[[ -z "${PODMAN_RSPAMD_HOME:-}" || "${PODMAN_RSPAMD_HOME}" == "${HOME}/podman-rspamd" ]] \
  || preflight_fail "PODMAN_RSPAMD_HOME override is incompatible with real Quadlet test: ${PODMAN_RSPAMD_HOME}"
case "${XDG_RUNTIME_DIR:-}" in
  /run/user/*) ;;
  *) preflight_fail "XDG_RUNTIME_DIR must be the user runtime dir /run/user/<uid> (got '${XDG_RUNTIME_DIR:-unset}')" ;;
esac
[[ -d "$XDG_RUNTIME_DIR" && -O "$XDG_RUNTIME_DIR" ]] || preflight_fail "XDG_RUNTIME_DIR is missing or not owned by the user: $XDG_RUNTIME_DIR"
[[ -S "${XDG_RUNTIME_DIR}/bus" ]] || preflight_fail "user systemd bus socket missing: ${XDG_RUNTIME_DIR}/bus"
sys_state="$(systemctl --user is-system-running 2>/dev/null || true)"
[[ "$sys_state" == "running" ]] || preflight_fail "systemd user manager is not running (state='${sys_state:-unknown}')"
systemctl --user show-environment >/dev/null 2>&1 || preflight_fail "systemctl --user show-environment failed"
ok "systemd user manager is running (${sys_state})"
rootless="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" || preflight_fail "podman info rootless inspection failed"
[[ "$rootless" == "true" ]] || preflight_fail "Podman is not rootless (got '${rootless:-unknown}')"
graphroot="$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null)" || preflight_fail "podman storage GraphRoot inspection failed"
runroot="$(podman info --format '{{.Store.RunRoot}}' 2>/dev/null)" || preflight_fail "podman storage RunRoot inspection failed"
native_fs_ok() {
  local p="$1" ft
  case "$p" in /mnt/*) return 1 ;; esac
  ft="$(df -T "$p" 2>/dev/null | awk 'NR==2 {print $2}')"
  case "$ft" in ""|9p|drvfs|cifs|vfat|ntfs|fuseblk) return 1 ;; esac
  return 0
}
[[ "$graphroot" == /* ]] && native_fs_ok "$graphroot" || preflight_fail "Podman GraphRoot is not on native Linux FS: ${graphroot:-unset}"
[[ "$runroot" == /* ]] && native_fs_ok "$runroot" || preflight_fail "Podman RunRoot is not on native Linux FS: ${runroot:-unset}"
ok "rootless Podman storage on native Linux FS (graphroot=$graphroot)"
# Absence inspections: command failure is NOT absence.
if ! c_list="$(podman ps -a --format '{{.Names}}' 2>&1)"; then preflight_fail "container inspection failed: $c_list"; fi
[[ -z "$(grep -E '^podman-rspamd' <<<"$c_list" || true)" ]] || preflight_fail "pre-existing project containers: $(grep -E '^podman-rspamd' <<<"$c_list" | tr '\n' ' ')"
ok "no pre-existing project containers"
if ! v_list="$(podman volume ls --format '{{.Name}}' 2>&1)"; then preflight_fail "volume inspection failed: $v_list"; fi
[[ -z "$(grep -E '^podman-rspamd' <<<"$v_list" || true)" ]] || preflight_fail "pre-existing project volumes: $(grep -E '^podman-rspamd' <<<"$v_list" | tr '\n' ' ')"
ok "no pre-existing project volumes"
if ! n_list="$(podman network ls --format '{{.Name}}' 2>&1)"; then preflight_fail "network inspection failed: $n_list"; fi
[[ -z "$(grep -E '^podman-rspamd' <<<"$n_list" || true)" ]] || preflight_fail "pre-existing project networks: $(grep -E '^podman-rspamd' <<<"$n_list" | tr '\n' ' ')"
if ! n_ids="$(podman network ls -q 2>&1)"; then preflight_fail "network ID inspection failed: $n_ids"; fi
while IFS= read -r nid; do
  [[ -n "$nid" ]] || continue
  if ! n_json="$(podman network inspect "$nid" 2>&1)"; then preflight_fail "network subnet inspection failed for $nid: $n_json"; fi
  subnet_out="$(NET_JSON="$n_json" python3 - <<'PY' 2>&1
import ipaddress, json, os, sys
targets = [ipaddress.ip_network("10.222.0.0/24"), ipaddress.ip_network("10.222.1.0/24")]
try:
    data = json.loads(os.environ["NET_JSON"])
except Exception as exc:
    print(f"invalid network JSON: {exc}"); sys.exit(2)
if isinstance(data, dict): data = [data]
for n in data:
    subs = n.get("subnets") or n.get("Subnets") or []
    for s in subs:
        sn = s.get("subnet") if isinstance(s, dict) else s
        if not sn: continue
        try:
            net = ipaddress.ip_network(str(sn), strict=False)
        except Exception as exc:
            print(f"invalid subnet {sn!r}: {exc}"); sys.exit(2)
        for target in targets:
            if net.overlaps(target):
                print(f"subnet {net} overlaps test subnet {target}"); sys.exit(3)
sys.exit(0)
PY
)"
  subnet_rc=$?
  (( subnet_rc == 0 )) || preflight_fail "project subnets 10.222.0.0/24 or 10.222.1.0/24 inspection/collision failed: ${subnet_out}"
done <<<"$n_ids"
ok "no pre-existing project networks or 10.222.0.0/24/10.222.1.0/24 subnet overlap"
if ! route_json="$(ip -j -4 route show table all 2>&1)"; then
  preflight_fail "host IPv4 route inspection failed: $route_json"
fi
route_out="$(ROUTE_JSON="$route_json" python3 - <<'PY' 2>&1
import ipaddress, json, os, sys
targets = [ipaddress.ip_network("10.222.0.0/24"), ipaddress.ip_network("10.222.1.0/24")]
try:
    routes = json.loads(os.environ["ROUTE_JSON"] or "[]")
except Exception as exc:
    print(f"invalid host route JSON: {exc}"); sys.exit(2)
if not isinstance(routes, list):
    print("unexpected host route JSON shape"); sys.exit(2)
for r in routes:
    if not isinstance(r, dict):
        print("invalid host route entry"); sys.exit(2)
    dst = str(r.get("dst", "default"))
    if dst == "default":
        continue
    try:
        net = ipaddress.ip_network(dst, strict=False)
    except Exception as exc:
        print(f"invalid host route destination {dst!r}: {exc}"); sys.exit(2)
    for target in targets:
        if net.overlaps(target):
            print(f"host route {net} overlaps project subnet {target}"); sys.exit(3)
sys.exit(0)
PY
)"
route_rc=$?
(( route_rc == 0 )) || preflight_fail "host IPv4 route overlap/collision check failed: ${route_out}"
ok "no host IPv4 route overlaps project subnets 10.222.0.0/24 or 10.222.1.0/24"
if ! s_list="$(podman secret ls --format '{{.Name}}' 2>&1)"; then preflight_fail "secret inspection failed: $s_list"; fi
[[ -z "$(grep -E '^podman-rspamd' <<<"$s_list" || true)" ]] || preflight_fail "pre-existing project secrets: $(grep -E '^podman-rspamd' <<<"$s_list" | tr '\n' ' ')"
ok "no pre-existing project secrets"
if [[ -e "${HOME}/.config/containers/systemd" && ! -d "${HOME}/.config/containers/systemd" ]]; then
  preflight_fail "Quadlet path ${HOME}/.config/containers/systemd exists but is not a directory"
fi
if [[ -d "${HOME}/.config/containers/systemd" ]]; then
  if ! q_list="$(find "${HOME}/.config/containers/systemd" -mindepth 1 -maxdepth 1 -name 'podman-rspamd-*' -print 2>&1)"; then
    preflight_fail "Quadlet directory inspection failed: $q_list"
  fi
  [[ -z "$q_list" ]] || preflight_fail "pre-existing project Quadlet files: $(tr '\n' ' ' <<<"$q_list")"
fi
ok "no pre-existing project Quadlet files"
if ! uf_all="$(systemctl --user list-unit-files --all --no-legend --no-pager 2>&1)"; then
  preflight_fail "systemd unit-file inspection failed: $uf_all"
fi
uf_list="$(grep -E '^podman-rspamd' <<<"$uf_all" || true)"
[[ -z "$uf_list" ]] || preflight_fail "pre-existing project systemd unit files: $(tr '\n' ' ' <<<"$uf_list")"
if ! u_all="$(systemctl --user list-units --all --no-legend --no-pager 2>&1)"; then
  preflight_fail "systemd unit inspection failed: $u_all"
fi
u_list="$(grep -E '^podman-rspamd' <<<"$u_all" || true)"
[[ -z "$u_list" ]] || preflight_fail "pre-existing project systemd units: $(tr '\n' ' ' <<<"$u_list")"
ok "no pre-existing project systemd units"
if ! j_list="$(systemctl --user list-jobs --no-legend --no-pager 2>&1)"; then
  preflight_fail "systemd jobs inspection failed: $j_list"
fi
[[ -z "$(grep -E 'podman-rspamd' <<<"$j_list" || true)" ]] || preflight_fail "project systemd job already queued"
if [[ -e "${HOME}/podman-rspamd" || -L "${HOME}/podman-rspamd" ]]; then
  preflight_fail "state directory already exists before test: ${HOME}/podman-rspamd"
fi
ok "state directory absent before test"
if ! p_list="$(ss -H -ltn '( sport = :11332 or sport = :11333 or sport = :11334 )' 2>&1)"; then
  preflight_fail "port inspection failed: $p_list"
fi
[[ -z "$p_list" ]] || preflight_fail "published ports 11332-11334 already in use: $(tr '\n' ' ' <<<"$p_list")"
ok "published ports 11332-11334 free before test"

# Preflight complete: from this point only, image import/pull and install may
# run and destructive cleanup of resources proven created by this execution
# is armed.
PREFLIGHT_DONE=1
if podman image exists "$(rspamd_image_ref)" >/dev/null 2>&1; then ok "locked podman-rspamd image present"; else
  [[ -n "$RSPAMD_ARCHIVE" ]] || { echo "FAIL locked podman-rspamd image missing (pass --rspamd-archive)" >&2; exit 11; }
  bash "$PROJECT_DIR/scripts/import-image.sh" --image rspamd --archive "$RSPAMD_ARCHIVE" >/dev/null 2>&1 \
    || { echo "FAIL locked podman-rspamd image import failed" >&2; exit 11; }
  ok "locked podman-rspamd image imported"
fi
if podman image exists "$(unbound_image_ref)" >/dev/null 2>&1; then ok "locked Unbound image present"; else
  [[ -n "$UNBOUND_ARCHIVE" ]] || { echo "FAIL locked Unbound image missing (pass --unbound-archive)" >&2; exit 11; }
  bash "$PROJECT_DIR/scripts/import-image.sh" --image unbound --archive "$UNBOUND_ARCHIVE" >/dev/null 2>&1 \
    || { echo "FAIL locked Unbound image import failed" >&2; exit 11; }
  ok "locked Unbound image imported"
fi
if ! podman image exists "$REDIS_IMAGE" >/dev/null 2>&1; then
  podman pull --platform linux/amd64 "$REDIS_IMAGE" >/dev/null 2>&1 \
    || { echo "FAIL pinned Redis image missing/unpullable" >&2; exit 11; }
  ok "pinned Redis image pulled"
else
  ok "pinned Redis image present"
fi
# Arm destructive cleanup ONLY now (full preflight + image preconditions OK)
# and record the empty baseline ownership snapshot.
DESTRUCTIVE_ARMED=1
record_owned_resources || { echo "FAIL could not initialize ownership record" >&2; exit 12; }
export PODMAN_RSPAMD_CONTROLLER_URL="http://127.0.0.1:11334"
export PODMAN_RSPAMD_NORMAL_URL="http://127.0.0.1:11333"
export PODMAN_RSPAMD_MILTER_HOST="127.0.0.1"
export PODMAN_RSPAMD_MILTER_PORT="11332"
export PODMAN_RSPAMD_CONTROLLER_PW_FILE="${HOME}/podman-rspamd/secrets/controller-password"
REDIS_SERVER_SECRET="$HOME/podman-rspamd/secrets/redis-password"

section "1. Install stateless profile (idempotent), real Quadlets generated"
out="$(PODMAN_RSPAMD_PROFILE=stateless bash "$PROJECT_DIR/scripts/install.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "install.sh stateless exit code" 0 "$rc"
if [[ "$rc" -ne 0 ]]; then
  printf '%s\n' "$out" | tail -20 | sed 's/^/  install: /'
  echo "Install failed; aborting test (ownership-scoped cleanup will run)."
  exit 1
fi
expect_contains "install logs stateless profile" "Installed configuration profile 'stateless'" "$out"
expect_contains "install logs ephemeral tmpfs notice" "Profile stateless: /var/lib/rspamd is ephemeral" "$out"
expect_contains "install logs Quadlet generation" "Quadlet units generated successfully" "$out"
expect_eq "profile marker is stateless" "stateless" "$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE" 2>/dev/null)"
for f in options.inc redis.conf worker-controller.inc worker-normal.inc worker-proxy.inc classifier-bayes.conf greylist.conf dynconf.conf history_redis.conf worker-hs_helper.inc; do
  [[ -f "${HOME}/podman-rspamd/config/rspamd/local.d/$f" ]] && ok "installed local.d/$f" || bad "missing local.d/$f"
done
expect_contains "installed stateless dynconf uses Redis backend" "backend = \"redis\";" "$(cat "${HOME}/podman-rspamd/config/rspamd/local.d/dynconf.conf")"
expect_contains "installed stateless history key namespace" "podman_rspamd_history" "$(cat "${HOME}/podman-rspamd/config/rspamd/local.d/history_redis.conf")"
expect_contains "installed stateless hs_helper cache backend Redis" "cache_backend = \"redis\";" "$(cat "${HOME}/podman-rspamd/config/rspamd/local.d/worker-hs_helper.inc")"
expect_eq "installed deployment thresholds preserved (min_learns=200)" "1" "$(grep -c 'min_learns = 200;' "${HOME}/podman-rspamd/config/rspamd/local.d/classifier-bayes.conf")"
expect_eq "no secret assignments stored in local.d" "0" "$(grep -RhsEc '^[[:space:]]*(password|requirepass)[[:space:]]*=' "${HOME}/podman-rspamd/config/rspamd/local.d" | awk '{s+=$1} END{print s+0}')"
expect_eq "secrets directory mode 0700" "700" "$(stat -c '%a' "${HOME}/podman-rspamd/secrets")"
expect_eq "controller password file mode 0600" "600" "$(stat -c '%a' "${HOME}/podman-rspamd/secrets/controller-password")"
expect_eq "redis password file mode 0600" "600" "$(stat -c '%a' "${HOME}/podman-rspamd/secrets/redis-password")"
expect_eq "three project Podman secrets created" "podman-rspamd-controller-auth podman-rspamd-redis-client-auth podman-rspamd-redis-server-auth" "$(podman secret ls --format '{{.Name}}' | grep -E '^podman-rspamd-' | sort | tr '\n' ' ' | sed 's/ $//')"
expect_eq "no rspamd-data Quadlet installed for stateless" "absent" "$([[ -e "${HOME}/.config/containers/systemd/podman-rspamd-rspamd-data.volume" ]] && echo present || echo absent)"
expect_contains "installed rspamd Quadlet is the stateless tmpfs variant" "type=tmpfs,destination=/var/lib/rspamd,tmpfs-size=67108864,tmpfs-mode=0750,chown=true" "$(cat "${HOME}/.config/containers/systemd/podman-rspamd-rspamd.container")"
out2="$(PODMAN_RSPAMD_PROFILE=stateless bash "$PROJECT_DIR/scripts/install.sh" 2>&1)"; rc2=$?
record_owned_resources || true
expect_eq "second install.sh (idempotent update) exit code" 0 "$rc2"
expect_eq "idempotent install keeps exactly three Podman secrets" "3" "$(podman secret ls --format '{{.Name}}' | grep -cE '^podman-rspamd-')"
expect_eq "idempotent install keeps profile marker stateless" "stateless" "$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE")"

section "2. Start (health + authenticated readiness) and runtime layout"
start_out="$(bash "$PROJECT_DIR/scripts/start.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "start.sh stateless exit code" 0 "$rc"
expect_contains "start.sh reports all containers healthy and Rspamd ready" "All containers healthy and Rspamd ready" "$start_out"
for c in podman-rspamd-unbound podman-rspamd-redis podman-rspamd-rspamd; do
  expect_eq "$c running/healthy" "running/healthy" "$(podman inspect "$c" --format '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null)"
done
expect_eq "all three systemd user services active" "active active active" "$(systemctl --user is-active podman-rspamd-unbound.service podman-rspamd-redis.service podman-rspamd-rspamd.service 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
expect_eq "only Redis data volume exists (no rspamd-data volume)" "podman-rspamd-redis-data" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' | sort | tr '\n' ' ' | sed 's/ $//')"
tm="$(tmpfs_summary)"
expect_contains "/var/lib/rspamd is an explicit tmpfs" "fstype=tmpfs" "$tm"
expect_contains "/var/lib/rspamd owned by 11333:11333 mode 750" "owner_mode=11333:11333 750" "$tm"
expect_contains "no Hyperscan .hs.zst files in local tmpfs" "hs_zst_files=0" "$tm"
expect_contains "no local dynconf JSON file in tmpfs" "dynconf_json_files=0" "$tm"
ports="$(podman port podman-rspamd-rspamd)"
expect_contains "Rspamd controller published only on loopback 11334" "127.0.0.1:11334" "$ports"
expect_not_contains "Rspamd publishes no wildcard address" "0.0.0.0" "$ports"
expect_eq "Redis publishes no host port" "" "$(podman port podman-rspamd-redis 2>/dev/null || true)"
expect_eq "Unbound publishes no host port" "" "$(podman port podman-rspamd-unbound 2>/dev/null || true)"
r06_nets="$(podman network ls --format '{{.Name}}' | grep -E '^podman-rspamd' | sort | tr '\n' ' ' | sed 's/ $//')"
expect_eq "two R06 project networks exist" "podman-rspamd-net podman-rspamd-redis-net" "$r06_nets"
redis_net_json="$(podman network inspect "$REDIS_NETWORK" 2>&1)"
expect_contains "stateless Redis network is internal" '"internal": true' "$redis_net_json"
expect_contains "stateless Redis network subnet is 10.222.1.0/24" '"subnet": "10.222.1.0/24"' "$redis_net_json"
orig_net_json="$(podman network inspect "$NETWORK" 2>&1)"
expect_contains "stateless original network subnet is 10.222.0.0/24" '"subnet": "10.222.0.0/24"' "$orig_net_json"
expect_not_contains "stateless original network is not internal" '"internal": true' "$orig_net_json"
st_r_nets="$(podman inspect podman-rspamd-rspamd --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
st_redis_nets="$(podman inspect podman-rspamd-redis --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
st_unbound_nets="$(podman inspect podman-rspamd-unbound --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
expect_contains "stateless Rspamd attached to original network" "$NETWORK" "$st_r_nets"
expect_contains "stateless Rspamd attached to internal Redis network" "$REDIS_NETWORK" "$st_r_nets"
expect_contains "stateless Redis attached to internal Redis network" "$REDIS_NETWORK" "$st_redis_nets"
expect_not_contains "stateless Redis not attached to original network" "$NETWORK" "$st_redis_nets"
expect_contains "stateless Unbound attached to original network" "$NETWORK" "$st_unbound_nets"
expect_not_contains "stateless Unbound not attached to internal Redis network" "$REDIS_NETWORK" "$st_unbound_nets"

section "3. Configtest, sanitized effective config, auth/secrets"
ct="$(podman exec podman-rspamd-rspamd rspamadm configtest 2>&1)"; rc=$?
expect_eq "rspamadm configtest exit code" 0 "$rc"
expect_contains "rspamadm configtest reports syntax OK" "syntax OK" "$ct"
expect_not_contains "rspamadm configtest has no error line" "error" "$(tr '[:upper:]' '[:lower:]' <<<"$ct")"
san="$(PODMAN_CMD=podman python3 "$TESTS_DIR/sanitized_config.py" 2>&1)"
expect_contains "effective dynconf shows Redis backend" "dynconf: enabled=True backend=redis key=rspamd_dynconf" "$san"
expect_contains "effective history_redis shows Redis key namespace/TTL/compression" "history_redis: key_prefix=podman_rspamd_history{{COMPRESS}} expire=432000 nrows=200 compress=True" "$san"
expect_contains "effective hs_helper shows Redis cache backend/prefix/TTL" "worker.hs_helper: cache_backend=redis" "$san"
expect_contains "effective hs_helper cache prefix" "redis.prefix=podman_rspamd_zhs" "$san"
expect_contains "effective controller password redacted" "password=[SET, REDACTED]" "$san"
expect_contains "effective secure_ip is TEST-NET only" "secure_ip=192.0.2.1" "$san"
expect_not_contains "sanitized config contains no password hash" '$2$' "$san"
auth="$(checks auth)"
expect_contains "controller /ready refuses no auth/wrong/q1 (401)" "/ready noauth=401 wrong=401 q1=401 correct=200" "$auth"
expect_contains "controller /stat refuses no auth/wrong/q1 (401)" "/stat noauth=401 wrong=401 q1=401 correct=200" "$auth"
vols_sec="$(podman exec podman-rspamd-rspamd stat -c '%n %u:%g %a' /run/secrets/podman-rspamd-controller-auth /run/secrets/podman-rspamd-redis-client-auth 2>&1)"
expect_contains "controller secret mounted root:root 0444" "/run/secrets/podman-rspamd-controller-auth 0:0 444" "$vols_sec"
expect_contains "redis client secret mounted root:root 0444" "/run/secrets/podman-rspamd-redis-client-auth 0:0 444" "$vols_sec"

section "4. DNSSEC/RBL, HTTP/Milter/GTUBE, Bayes deployment thresholds"
warm=""
for i in $(seq 1 20); do warm="$(podman unshare --rootless-netns python3 "$TESTS_DIR/dns-probe.py" example.com 10.222.0.2 5335 2>&1 || true)"; grep -q 'rcode=NOERROR ad=1' <<<"$warm" && break; sleep 2; done
expect_contains "Unbound answers example.com with DNSSEC AD=1" "rcode=NOERROR ad=1" "$warm"
line="$(podman unshare --rootless-netns python3 "$TESTS_DIR/dns-probe.py" dnssec-failed.org 10.222.0.2 5335 2>&1 || true)"
expect_contains "Unbound returns SERVFAIL for dnssec-failed.org" "rcode=SERVFAIL" "$line"
rbl_rc=1; rbl_out=""
for try in 1 2 3; do rbl_out="$(PODMAN_RSPAMD_DNS_SERVER=10.222.0.2 PODMAN_RSPAMD_DNS_PORT=5335 podman unshare --rootless-netns python3 "$TESTS_DIR/rbl_dns_checks.py" 2>&1)"; rbl_rc=$?; [[ "$rbl_rc" -eq 0 ]] && break; sleep 4; done
expect_eq "RBL/DNSSEC test points through Unbound exit code" 0 "$rbl_rc"
expect_contains "RBL/DNSSEC test points 14/14" "checks_passed=14 checks_failed=0" "$rbl_out"
for sub in ping ready auth scan; do
  out="$(http_checks "$sub")"; rc=$?
  expect_eq "http_checks.py ${sub} exit code" 0 "$rc"
  expect_contains "http_checks.py ${sub} no failures" "SUMMARY failures=0" "$out"
  case "$sub" in
    ready) expect_contains "q1 refused on /ready" "q1: HTTP 401" "$out" ;;
    auth) expect_contains "q1 refused on /learnham" "q1: HTTP 401" "$out"; expect_contains "q1 refused on /saveactions" "q1: HTTP 401" "$out" ;;
    scan) expect_contains "GTUBE rejected score 15.0" "action=reject score=15.0 passthrough=GTUBE" "$out" ;;
  esac
done
mout="$(cd "$TESTS_DIR" && python3 milter_probe.py 2>&1)"; rc=$?
expect_eq "milter_probe exit code" 0 "$rc"
expect_contains "Milter benign accepted" "milter functional benign.eml" "$mout"
expect_contains "Milter GTUBE rejected 554 5.7.1" "verdict=replycode code=554" "$mout"
bout="$(http_checks bayes-limited)"; rc=$?
expect_eq "http_checks bayes-limited exit code" 0 "$rc"
expect_contains "Bayes deployment threshold min_learns=200 not reduced" "min_learns=200 threshold not reduced" "$bout"
expect_eq "Redis stores Bayes HAM set" "1" "$(redis_cli exists BAYES_HAM_keys)"
expect_eq "Redis stores Bayes SPAM set" "1" "$(redis_cli exists BAYES_SPAM_keys)"

section "5. history_redis + Hyperscan Redis cache + dynconf Redis"
mout="$(cd "$TESTS_DIR" && python3 milter_probe.py 2>&1)"; expect_eq "second Milter session exit code" 0 "$?"
sleep 2
hist="$(checks history)"; expect_contains "history endpoint responds 200 after Milter scans" "history_http=200" "$hist"
hist_rows="$(sed -n 's/.* rows=\([0-9][0-9]*\).*/\1/p' <<<"$hist" | head -1)"
[[ "${hist_rows:-0}" -ge 4 ]] && ok "history endpoint returns rows from Redis (${hist_rows})" || bad "history endpoint rows unexpected (${hist_rows:-missing})"
expect_eq "Redis history list exists" "list" "$(redis_cli type podman_rspamd_history_zst)"
hlen="$(redis_cli llen podman_rspamd_history_zst)"
[[ "${hlen:-0}" -ge 4 ]] && ok "Redis history list has >=4 rows (${hlen})" || bad "Redis history list too short (${hlen:-missing})"
ht="$(redis_cli ttl podman_rspamd_history_zst)"
[[ "${ht:-0}" -gt 400000 && "${ht:-0}" -le 432000 ]] && ok "Redis history TTL configured ~432000s (${ht})" || bad "Redis history TTL unexpected (${ht})"
zhs_count="$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | wc -l)"
[[ "${zhs_count:-0}" -gt 0 ]] && ok "Hyperscan cache keys present in Redis (${zhs_count})" || bad "Hyperscan cache keys missing in Redis"
zkey="$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | head -1)"
zy="$(redis_cli ttl "$zkey")"
[[ "${zy:-0}" -gt 2500000 && "${zy:-0}" -le 2592000 ]] && ok "Hyperscan cache key TTL configured ~2592000s (${zy})" || bad "Hyperscan cache TTL unexpected (${zy})"
expect_contains "hs_helper uses Redis cache backend in logs" "cache_backend=redis" "$(podman logs podman-rspamd-rspamd 2>&1 | grep -m1 'hs_helper starting')"
out="$(checks dynconf-set-actions)"; expect_contains "dynconf set actions reject=21 HTTP 200" "dynconf_actions_set_http=200 success=True" "$out"
out="$(checks wait-scan-score 21.0 40)"; expect_contains "GTUBE score reflects dynconf threshold 21.0" "scan_score_reached=21.0" "$out"
out="$(checks dynconf-dump-actions)"
expect_contains "dynconf dump shows Redis backend" "enabled=True backends=['redis']" "$out"
expect_contains "dynconf dump shows effective reject=21" "effective={'reject': 21}" "$out"
rm_val="$(redis_cli hget rspamd_dynconf m:actions)"
expect_contains "Redis dynconf actions override JSON contains reject 21" '"o":{"reject":21}' "$rm_val"
before_benign="$(checks scan-benign)"; expect_contains "benign baseline score before score override" "action=no action score=1.2" "$before_benign"
out="$(checks dynconf-set-scores)"; expect_contains "dynconf set scores MIME_GOOD=7 HTTP 200" "dynconf_scores_set_http=200 success=True" "$out"
sleep 12
after_benign="$(checks scan-benign)"; expect_contains "benign scan reflects dynamic symbol score (add header)" "action=add header" "$after_benign"

section "6. Recreate Rspamd (new container/tmpfs) and Redis; persistence + cache reuse"
old_cid="$(podman inspect podman-rspamd-rspamd --format '{{.Id}}')"
zhs_before="$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | sort | sha256sum | awk '{print $1}')"
hist_before="$(redis_cli llen podman_rspamd_history_zst)"
systemctl --user restart podman-rspamd-rspamd.service >/dev/null 2>&1; rc=$?
record_owned_resources || true
expect_eq "systemctl restart Rspamd exit code" 0 "$rc"
wait_healthy podman-rspamd-rspamd 90 || bad "Rspamd did not become healthy after restart"
new_cid="$(podman inspect podman-rspamd-rspamd --format '{{.Id}}')"
[[ -n "$new_cid" && "$new_cid" != "$old_cid" ]] && ok "Rspamd container recreated with a new ID" || bad "Rspamd container ID did not change"
auth="$(checks auth)"; expect_contains "auth works after Rspamd recreate" "/ready noauth=401 wrong=401 q1=401 correct=200" "$auth"
tm="$(tmpfs_summary)"
expect_contains "recreated Rspamd still uses tmpfs" "fstype=tmpfs" "$tm"
expect_contains "recreated tmpfs has no .hs.zst cache" "hs_zst_files=0" "$tm"
expect_contains "recreated tmpfs has no dynconf JSON" "dynconf_json_files=0" "$tm"
hist="$(checks history)"; expect_contains "history endpoint 200 after Rspamd recreate" "history_http=200" "$hist"
hlen2="$(redis_cli llen podman_rspamd_history_zst)"
expect_eq "history row count preserved across Rspamd recreate" "$hist_before" "$hlen2"
out="$(checks wait-scan-score 21.0 40)"; expect_contains "dynconf override persists after Rspamd recreate" "scan_score_reached=21.0" "$out"
zhs_after="$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | sort | sha256sum | awk '{print $1}')"
expect_eq "Hyperscan Redis cache keyset unchanged across Rspamd recreate" "$zhs_before" "$zhs_after"
systemctl --user restart podman-rspamd-redis.service >/dev/null 2>&1; rc=$?
record_owned_resources || true
expect_eq "systemctl restart Redis exit code" 0 "$rc"
wait_healthy podman-rspamd-redis 90 || bad "Redis did not become healthy after restart"
expect_eq "history rows persist across Redis restart (volume)" "$hlen2" "$(redis_cli llen podman_rspamd_history_zst)"
expect_contains "dynconf override persists across Redis restart" '"o":{"reject":21}' "$(redis_cli hget rspamd_dynconf m:actions)"
expect_eq "Hyperscan cache keys persist across Redis restart" "$zhs_count" "$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | wc -l)"
expect_eq "Bayes sets persist across Redis restart" "2" "$(redis_cli exists BAYES_HAM_keys BAYES_SPAM_keys | tr -d '\n')"

section "7. Redis outage: readiness limitation, cached scan, recovery"
systemctl --user stop podman-rspamd-redis.service >/dev/null 2>&1; sleep 4
rdy="$(checks ready)"; expect_contains "readiness /ready stays 200 during Redis outage (documented limitation)" "ready_http=200" "$rdy"
sgt="$(checks scan-gtube)"; expect_contains "scan continues with last dynconf state during Redis outage" "score=21.0" "$sgt"
expect_eq "Rspamd container stays running during Redis outage" "running" "$(podman inspect podman-rspamd-rspamd --format '{{.State.Status}}')"
systemctl --user start podman-rspamd-redis.service >/dev/null 2>&1
record_owned_resources || true
wait_healthy podman-rspamd-redis 90 || bad "Redis did not recover after outage"
reset_ok=0
for i in $(seq 1 15); do
  out="$(checks dynconf-reset-actions)"
  grep -Fq "success=True" <<<"$out" && { reset_ok=1; break; }
  sleep 2
done
expect_eq "dynconf write succeeds after Redis recovery (retry)" 1 "$reset_ok"
out="$(checks wait-scan-score 15.0 40)"; expect_contains "static threshold 15.0 restored after reset" "scan_score_reached=15.0" "$out"
checks dynconf-reset-scores >/dev/null
out="$(checks dynconf-dump-actions)"; expect_contains "dynconf overrides empty after reset" "overrides={} effective={}" "$out"

section "8. Controller secret rotation (M0 precomputed hash + replace secret + recreate)"
old_pw="$TMPCTL/old-controller-pw"; new_pw="$TMPCTL/new-controller-pw"
cp "${HOME}/podman-rspamd/secrets/controller-password" "$old_pw"; chmod 600 "$old_pw"
python3 -c 'import secrets; print("R05rot" + secrets.token_hex(24))' > "$new_pw"; chmod 600 "$new_pw"
new_hash="$(PODMAN_RSPAMD_CTRL_PW="$(cat "$new_pw")" podman run --rm --network none --pull=never -e PODMAN_RSPAMD_CTRL_PW "$(rspamd_image_ref)" bash -c 'exec rspamadm pw -e -p "$PODMAN_RSPAMD_CTRL_PW"')"
printf 'password = "%s";\n' "$new_hash" | podman secret create --replace podman-rspamd-controller-auth - >/dev/null
unset new_hash
record_owned_resources || true
cat "$new_pw" > "${HOME}/podman-rspamd/secrets/controller-password"; chmod 600 "${HOME}/podman-rspamd/secrets/controller-password"
systemctl --user restart podman-rspamd-rspamd.service >/dev/null 2>&1
record_owned_resources || true
wait_healthy podman-rspamd-rspamd 90 || bad "Rspamd did not restart after controller secret rotation"
python3 - "$old_pw" "$new_pw" <<'PY' > "$TMPCTL/rotation.txt"
import sys, urllib.error, urllib.request
def st(pw, path):
    req = urllib.request.Request("http://127.0.0.1:11334" + path, headers={"Password": pw})
    try:
        with urllib.request.urlopen(req, timeout=5) as r: return r.status
    except urllib.error.HTTPError as e: return e.code
    except Exception: return None
old = open(sys.argv[1]).read().rstrip("\n")
new = open(sys.argv[2]).read().rstrip("\n")
print(f"old={st(old,'/stat')} new={st(new,'/stat')} nopass={st('','/stat')}")
PY
rot="$(cat "$TMPCTL/rotation.txt")"
expect_eq "rotation: old password rejected, new accepted, empty rejected" "old=401 new=200 nopass=401" "$rot"
out="$(checks wait-scan-score 15.0 20)"; expect_contains "auth/readiness after rotation" "scan_score_reached=15.0" "$out"

section "9. Backup (stateless: Redis volume only), purge, restore with marker, verify data"
checks dynconf-set-actions >/dev/null
out="$(checks wait-scan-score 21.0 40)"; expect_contains "seed dynconf override before backup" "scan_score_reached=21.0" "$out"
(cd "$TESTS_DIR" && python3 milter_probe.py) >/dev/null 2>&1
sleep 2
hist_before="$(redis_cli llen podman_rspamd_history_zst)"
bash "$PROJECT_DIR/scripts/stop.sh" >/dev/null 2>&1
bout="$(bash "$PROJECT_DIR/scripts/backup.sh" --output "$BACKUP" 2>&1)"; rc=$?
expect_eq "backup.sh stateless exit code" 0 "$rc"
expect_contains "backup profile is stateless" "profile=stateless" "$(cat "$BACKUP/BACKUP_INFO.txt")"
expect_eq "backup contains only Redis volume tar" "podman-rspamd-redis-data" "$(sed -n 's/^volumes=//p' "$BACKUP/BACKUP_INFO.txt")"
expect_eq "backup has no rspamd-data volume tar" "absent" "$([[ -f "$BACKUP/podman-rspamd-rspamd-data.tar" ]] && echo present || echo absent)"
( cd "$BACKUP" && sha256sum -c MANIFEST.sha256 >/dev/null 2>&1 ) && ok "backup manifest verifies" || bad "backup manifest verification failed"
expect_eq "backup files are private (0700 dir / 0600 files)" "600 600 600 600" "$(stat -c '%a' "$BACKUP"/* | sort | tr '\n' ' ' | sed 's/ $//')"
uout="$(bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "uninstall --purge stateless exit code" 0 "$rc"
expect_eq "stateless purge removes containers" "" "$(podman ps -a --format '{{.Names}}' | grep -E '^podman-rspamd-' || true)"
expect_eq "stateless purge removes volumes" "" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' || true)"
expect_eq "stateless purge removes state directory" "absent" "$([[ -e "${HOME}/podman-rspamd" ]] && echo present || echo absent)"
rout="$(bash "$PROJECT_DIR/scripts/restore.sh" --from "$BACKUP" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "restore.sh exit code" 0 "$rc"
expect_eq "restore recreates stateless marker" "stateless" "$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE" 2>/dev/null)"
expect_eq "restore creates only Redis volume" "podman-rspamd-redis-data" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' | tr '\n' ' ' | sed 's/ $//')"
# Verify documented restore+install behavior: install re-materializes project
# templates (custom restored local.d edit not retained) but preserves secrets
# and the profile marker.
printf '# custom-restored-edit-must-be-replaced-by-install\n' >> "${HOME}/podman-rspamd/config/rspamd/local.d/options.inc"
restored_pw_sha="$(sha256sum "${HOME}/podman-rspamd/secrets/controller-password" | awk '{print $1}')"
iout="$(bash "$PROJECT_DIR/scripts/install.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "install.sh after restore without profile env exit code" 0 "$rc"
expect_contains "install.sh after restore reuses stateless marker" "Installed configuration profile 'stateless'" "$iout"
expect_not_contains "install.sh replaces custom restored local.d edit with project template" "custom-restored-edit-must-be-replaced-by-install" "$(cat "${HOME}/podman-rspamd/config/rspamd/local.d/options.inc")"
if [[ "$restored_pw_sha" == "$(sha256sum "${HOME}/podman-rspamd/secrets/controller-password" | awk '{print $1}')" ]]; then
  ok "install.sh preserves restored controller secret file"
else
  bad "install.sh changed restored controller secret file"
fi
sout="$(bash "$PROJECT_DIR/scripts/start.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "start.sh after restore exit code" 0 "$rc"
expect_eq "restored stack keeps marker stateless" "stateless" "$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE")"
expect_eq "restored stack has no rspamd-data volume" "absent" "$([[ -e "${HOME}/.config/containers/systemd/podman-rspamd-rspamd-data.volume" ]] && echo present || echo absent)"
auth="$(checks auth)"; expect_contains "restored stack auth works" "/ready noauth=401 wrong=401 q1=401 correct=200" "$auth"
hist="$(checks history)"; expect_contains "restored history endpoint 200" "history_http=200" "$hist"
expect_eq "restored history row count equals backup" "$hist_before" "$(redis_cli llen podman_rspamd_history_zst)"
out="$(checks wait-scan-score 21.0 40)"; expect_contains "restored dynconf override applied" "scan_score_reached=21.0" "$out"
out="$(checks dynconf-dump-actions)"; expect_contains "restored dynconf dump shows Redis override" "effective={'reject': 21}" "$out"
[[ "$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | wc -l)" -ge "$zhs_count" ]] && ok "restored Hyperscan Redis cache keys present" || bad "restored Hyperscan Redis cache keys missing"
expect_eq "restored Bayes sets present" "2" "$(redis_cli exists BAYES_HAM_keys BAYES_SPAM_keys | tr -d '\n')"

section "10. Rollback to deployment baseline profile (volumes/state preserved)"
bash "$PROJECT_DIR/scripts/stop.sh" >/dev/null 2>&1
bash "$PROJECT_DIR/scripts/uninstall.sh" >/dev/null 2>&1; rc=$?
record_owned_resources || true
expect_eq "uninstall without purge exit code" 0 "$rc"
expect_eq "volumes kept before rollback" "podman-rspamd-redis-data" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' | tr '\n' ' ' | sed 's/ $//')"
iout="$(PODMAN_RSPAMD_PROFILE=deployment bash "$PROJECT_DIR/scripts/install.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "install deployment profile for rollback exit code" 0 "$rc"
expect_contains "rollback installs deployment profile" "Installed configuration profile 'deployment'" "$iout"
expect_eq "rollback marker deployment" "deployment" "$(cat "${HOME}/podman-rspamd/INSTALL_PROFILE")"
tmatch="$(grep -l 'tmpfs-size=67108864' "${HOME}/.config/containers/systemd"/podman-rspamd-* 2>/dev/null || true)"
expect_eq "no stateless tmpfs Quadlet after rollback" "absent" "$([[ -n "$tmatch" ]] && echo present || echo absent)"
sout="$(bash "$PROJECT_DIR/scripts/start.sh" 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "rollback deployment start exit code" 0 "$rc"
expect_eq "rollback creates legacy rspamd-data volume alongside Redis volume" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' | sort | tr '\n' ' ' | sed 's/ $//')"
auth="$(checks auth)"; expect_contains "rollback deployment auth works" "/ready noauth=401 wrong=401 q1=401 correct=200" "$auth"
out="$(http_checks scan)"; expect_eq "rollback deployment scan exit code" 0 "$?"
out="$(http_checks milter)"; expect_eq "rollback deployment Milter exit code" 0 "$?"
checks dynconf-set-actions >/dev/null
sleep 2
mp="$(podman volume inspect podman-rspamd-rspamd-data --format '{{.Mountpoint}}')"
local_dyn="$(podman unshare bash -c 'test -f "$1/rspamd_dynconf.json" && echo yes || echo no' _ "$mp" 2>/dev/null)"
expect_eq "rollback baseline uses local dynconf file backend" "yes" "$local_dyn"
expect_eq "rollback keeps stateless Redis history data" "$hist_before" "$(redis_cli llen podman_rspamd_history_zst)"
expect_contains "rollback keeps stateless Redis dynconf data" '"o":{"reject":21}' "$(redis_cli hget rspamd_dynconf m:actions)"
[[ "$(redis_cli --scan --pattern 'podman_rspamd_zhs:*' | wc -l)" -ge "$zhs_count" ]] && ok "rollback keeps Hyperscan Redis cache keys" || bad "rollback lost Hyperscan Redis cache keys"

section "11. Final stop + uninstall --purge (deployment baseline) and cleanliness"
bash "$PROJECT_DIR/scripts/stop.sh" >/dev/null 2>&1
uout="$(bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
record_owned_resources || true
expect_eq "final uninstall --purge exit code" 0 "$rc"
expect_eq "no project containers remain" "" "$(podman ps -a --format '{{.Names}}' | grep -E '^podman-rspamd-' || true)"
expect_eq "no project volumes remain" "" "$(podman volume ls --format '{{.Name}}' | grep -E '^podman-rspamd-' || true)"
expect_eq "no project secrets remain" "" "$(podman secret ls --format '{{.Name}}' | grep -E '^podman-rspamd-' || true)"
expect_eq "no project networks remain" "" "$(podman network ls --format '{{.Name}}' | grep -E '^podman-rspamd' || true)"
expect_eq "no project Quadlet files remain" "" "$(ls -1 "${HOME}/.config/containers/systemd"/podman-rspamd-* 2>/dev/null || true)"
expect_eq "state directory removed" "absent" "$([[ -e "${HOME}/podman-rspamd" ]] && echo present || echo absent)"
expect_eq "published ports 11332-11334 free after test" "0" "$(ss -H -ltn '( sport = :11332 or sport = :11333 or sport = :11334 )' 2>/dev/null | wc -l)"

echo
echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
