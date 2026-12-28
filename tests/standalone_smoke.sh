#!/usr/bin/env bash
# Standalone smoke test matching the documented command in README.md,
# README.pt-BR.md and examples/standalone/README.md.
#
# Uses an isolated disposable Podman storage/runroot and the documented
# loopback port 11334 (override only if that port is intentionally busy).
# The documented standalone run intentionally does NOT use --network none:
# Podman cannot publish a port (-p) without a network namespace. It uses the
# default rootless Podman network with loopback-only publication, dropped
# capabilities and no-new-privileges.
#
# Prerequisites: rootless Podman, Python 3, network egress for the pinned base
# (unless --rspamd-archive is passed). Rspamd image is imported from an OCI
# archive when supplied (--rspamd-archive) or built in isolated storage from
# the pinned official base otherwise.
#
# Usage:
#   bash tests/standalone_smoke.sh [--rspamd-archive PATH] [--port 11334]
#   RSPAMD_OCI_ARCHIVE=/path/podman-rspamd_4.3.5-r04_oci.tar bash tests/standalone_smoke.sh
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
fatal() { bad "$*"; printf '\n== SUMMARY\nchecks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"; exit 1; }

RSPAMD_ARCHIVE="${RSPAMD_OCI_ARCHIVE:-}"
PORT=11334
while (($#)); do
  case "$1" in
    --rspamd-archive) [[ $# -ge 2 ]] || { echo "--rspamd-archive requires a path" >&2; exit 2; }; RSPAMD_ARCHIVE="$2"; shift 2 ;;
    --port) [[ $# -ge 2 ]] || { echo "--port requires a value" >&2; exit 2; }; PORT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--rspamd-archive PATH] [--port 11334]" >&2; exit 2 ;;
  esac
done
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "Invalid port: $PORT" >&2; exit 2; }
if [[ -n "$RSPAMD_ARCHIVE" ]]; then
  [[ -f "$RSPAMD_ARCHIVE" ]] || { echo "ERROR: Rspamd OCI archive not found: $RSPAMD_ARCHIVE" >&2; exit 2; }
  RSPAMD_ARCHIVE="$(cd "$(dirname "$RSPAMD_ARCHIVE")" && pwd -P)/$(basename "$RSPAMD_ARCHIVE")"
fi
[[ "$(id -u)" -ne 0 ]] || { echo "Run as a rootless non-root user." >&2; exit 2; }
require_cmd podman python3 buildah sha256sum ss install
[[ -f "$PODMAN_RSPAMD_IMAGE_LOCK" ]] || { echo "Image lock missing under images/." >&2; exit 2; }

RSPAMD_TAG="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_TAG)"
RSPAMD_LOCK_DIGEST="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
RSPAMD_LOCK_ID="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_ID)"
RSPAMD_PIN="localhost/podman-rspamd@${RSPAMD_LOCK_DIGEST}"
CONTAINER_NAME="podman-rspamd-standalone"

mkdir -p "${HOME}/.cache"
WORK="$(mktemp -d "${HOME}/.cache/podman-rspamd-standalone.XXXXXX")"
P=(podman --root "${WORK}/storage" --runroot "${WORK}/run" --storage-driver overlay)
PC_STR="${P[*]}"

snapshot_default_containers() { podman ps -a --no-trunc --format '{{.ID}}|{{.Names}}|{{.State}}|{{.Image}}' 2>/dev/null | sort; }
snapshot_default_images() { podman images --no-trunc --digests --format '{{.Repository}}:{{.Tag}}|{{.Digest}}|{{.ID}}' 2>/dev/null | sort; }
snapshot_default_volumes() { podman volume ls --format '{{.Name}}' 2>/dev/null | sort; }
snapshot_default_secrets() { podman secret ls --format '{{.Name}}' 2>/dev/null | sort; }
snapshot_default_networks() { podman network ls --format '{{.Name}}' 2>/dev/null | sort; }
snapshot_default_routes() { podman unshare --rootless-netns ip -4 route 2>/dev/null | sort; }

default_containers_before="$(snapshot_default_containers)"
default_images_before="$(snapshot_default_images)"
default_volumes_before="$(snapshot_default_volumes)"
default_secrets_before="$(snapshot_default_secrets)"
default_networks_before="$(snapshot_default_networks)"
default_routes_before="$(snapshot_default_routes)"
printf 'work_dir=%s\n' "$WORK"
printf 'documented_port=127.0.0.1:%s:11334\n' "$PORT"

cleanup() {
  "${P[@]}" rm -f -t 0 "$CONTAINER_NAME" >/dev/null 2>&1 || true
  "${P[@]}" rm -f -t 0 "${CONTAINER_NAME}-none" >/dev/null 2>&1 || true
  "${P[@]}" unshare rm -rf -- "$WORK" >/dev/null 2>&1 || rm -rf -- "$WORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

#----------------------------------------------------------------------------
section "0. Isolated storage and locked image"
#----------------------------------------------------------------------------
rootless_iso="$("${P[@]}" info --format '{{.Host.Security.Rootless}}' 2>/dev/null)"
expect_eq "isolated storage Podman reports rootless=true" "true" "$rootless_iso"
if [[ -n "$RSPAMD_ARCHIVE" ]]; then
  import_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image rspamd --archive "$RSPAMD_ARCHIVE" --isolated "$WORK" 2>&1)"; import_rc=$?
  printf '%s\n' "$import_out" | tail -6 | sed 's/^/  import: /'
  expect_eq "import locked podman-rspamd OCI archive into isolated storage" 0 "$import_rc"
  expect_contains "imported podman-rspamd image verifies lock identity" "(lock match)" "$import_out"
  [[ "$import_rc" -eq 0 ]] || fatal "podman-rspamd archive import failed"
else
  "${P[@]}" pull --platform linux/amd64 "$RSPAMD_BASE_IMAGE" >"${WORK}/pull-base.log" 2>&1; pull_rc=$?
  expect_eq "pull pinned official Rspamd base into isolated storage" 0 "$pull_rc"
  [[ "$pull_rc" -eq 0 ]] || fatal "cannot pull official Rspamd base (network required) or pass --rspamd-archive"
  build_out="$(PODMAN_RSPAMD_PODMAN="$PC_STR" PODMAN_RSPAMD_HOME="${WORK}/build-state" bash "${PROJECT_DIR}/scripts/build-rspamd-image.sh" 2>&1)"; build_rc=$?
  printf '%s\n' "$build_out" | tail -8 | sed 's/^/  build: /'
  expect_eq "isolated build of derived podman-rspamd image verifies the lock" 0 "$build_rc"
  [[ "$build_rc" -eq 0 ]] || fatal "isolated podman-rspamd build failed"
fi
img_id="$("${P[@]}" image inspect "$RSPAMD_PIN" --format '{{.Id}}' 2>/dev/null)"
expect_eq "digest-pinned reference resolves to locked image ID" "${RSPAMD_LOCK_ID#sha256:}" "$img_id"
img_digest="$("${P[@]}" image inspect "$RSPAMD_TAG" --format '{{.Digest}}' 2>/dev/null)"
expect_eq "image digest matches lock" "$RSPAMD_LOCK_DIGEST" "$img_digest"

#----------------------------------------------------------------------------
section "1. Incompatibility control: --network none discards port publication"
#----------------------------------------------------------------------------
if ss -H -ltn "sport = :${PORT}" 2>/dev/null | grep -q .; then
  fatal "host port ${PORT} is already in use; free it or pass --port (documented command uses 11334)"
fi
"${P[@]}" rm -f -t 0 "$CONTAINER_NAME" >/dev/null 2>&1 || true
neg_out="$("${P[@]}" run -d --name "${CONTAINER_NAME}-none" \
  --network none \
  --cap-drop ALL --security-opt no-new-privileges \
  -p "127.0.0.1:${PORT}:11334" \
  "$RSPAMD_PIN" 2>&1)"; neg_rc=$?
printf '  negative control rc=%s output=%s\n' "$neg_rc" "$(tr '\n' ' ' <<<"$neg_out" | cut -c1-160)"
if [[ "$neg_rc" -eq 0 ]]; then
  # Podman 5.4.2 accepts the run but discards the port mapping; the documented
  # host /ping check cannot work in this mode.
  neg_ports="$("${P[@]}" port "${CONTAINER_NAME}-none" 2>&1 || true)"
  neg_listeners="$(ss -H -ltn "sport = :${PORT}" 2>/dev/null | wc -l | tr -d ' ')"
  if [[ -z "$neg_ports" && "$neg_listeners" == "0" ]]; then
    ok "control: --network none with -p starts but publishes no port (mapping discarded)"
  else
    bad "control: --network none with -p unexpectedly published a port: '${neg_ports}'"
  fi
  expect_contains "control: Podman warning reports discarded port mappings" "Port mappings have been discarded" "$neg_out"
  "${P[@]}" rm -f -t 0 "${CONTAINER_NAME}-none" >/dev/null 2>&1 || true
elif grep -qiE 'network|port|publish' <<<"$neg_out"; then
  ok "control: Podman rejects --network none combined with -p (rc=${neg_rc})"
  "${P[@]}" rm -f -t 0 "${CONTAINER_NAME}-none" >/dev/null 2>&1 || true
else
  bad "control: --network none with -p failed without a clear network/port error (rc=${neg_rc}): ${neg_out}"
  "${P[@]}" rm -f -t 0 "${CONTAINER_NAME}-none" >/dev/null 2>&1 || true
fi
if "${P[@]}" container exists "${CONTAINER_NAME}-none" >/dev/null 2>&1; then bad "control: container left behind"; else ok "control: control container removed by exact name"; fi
if ss -H -ltn "sport = :${PORT}" 2>/dev/null | grep -q .; then bad "control: port ${PORT} unexpectedly listening"; else ok "control: port ${PORT} not published by --network none run"; fi

#----------------------------------------------------------------------------
section "2. Documented standalone run (default rootless network, loopback only)"
#----------------------------------------------------------------------------
run_out="$("${P[@]}" run --rm -d --name "$CONTAINER_NAME" \
  --cap-drop ALL --security-opt no-new-privileges \
  -p "127.0.0.1:${PORT}:11334" \
  "$RSPAMD_PIN" 2>&1)"; run_rc=$?
printf '  run rc=%s container=%s\n' "$run_rc" "${run_out:0:12}"
expect_eq "documented standalone podman run exits 0" 0 "$run_rc"
[[ "$run_rc" -eq 0 ]] || fatal "documented standalone run failed: $run_out"

ping_out=""
for _ in $(seq 1 30); do
  ping_out="$(python3 - "$PORT" <<'PY' 2>&1
import sys, urllib.request
port = sys.argv[1]
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/ping", timeout=3) as resp:
        print(resp.read().decode().strip())
except Exception as exc:  # noqa: BLE001
    print(f"not-ready: {exc}")
PY
)"
  [[ "$ping_out" == "pong" ]] && break
  sleep 2
done
printf '  ping=%s\n' "$ping_out"
expect_eq "documented standalone /ping returns pong on 127.0.0.1:${PORT}" "pong" "$ping_out"

state="$("${P[@]}" inspect --format '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null)"
expect_eq "standalone container state is running" "running" "$state"
info="$("${P[@]}" inspect "$CONTAINER_NAME" --format 'privileged={{.HostConfig.Privileged}}|capdrop={{len .HostConfig.CapDrop}}|secopt={{json .HostConfig.SecurityOpt}}|netmode={{.HostConfig.NetworkMode}}|ports={{json .HostConfig.PortBindings}}' 2>/dev/null)"
printf '  inspect: %s\n' "$info"
expect_contains "standalone container is not privileged" "privileged=false" "$info"
expect_contains "standalone container has no-new-privileges" "no-new-privileges" "$info"
expect_not_contains "standalone container is not on host network" "netmode=host" "$info"
expect_not_contains "standalone container is not on network none" "netmode=none" "$info"
capdrop="$("${P[@]}" inspect "$CONTAINER_NAME" --format '{{len .HostConfig.CapDrop}}' 2>/dev/null)"
if [[ "${capdrop:-0}" -ge 10 ]]; then ok "standalone CapDrop expanded to ${capdrop} capabilities (--cap-drop ALL)"; else bad "standalone CapDrop list unexpectedly small (${capdrop:-0})"; fi
ports="$("${P[@]}" port "$CONTAINER_NAME" 2>/dev/null)"
printf '%s\n' "$ports" | sed 's/^/  port: /'
expect_contains "standalone publishes only loopback 127.0.0.1:${PORT}->11334" "127.0.0.1:${PORT}" "$ports"
expect_not_contains "standalone publishes no wildcard address" "0.0.0.0" "$ports"
listeners="$(ss -H -ltn "sport = :${PORT}" 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ' ')"
printf '  host listeners on %s: %s\n' "$PORT" "$listeners"
expect_not_contains "host listener is loopback only (no wildcard)" "0.0.0.0" "$listeners"
expect_not_contains "host listener has no IPv6 wildcard" "[::]" "$listeners"
standalone_containers="$("${P[@]}" ps -a --format '{{.Names}}' 2>/dev/null | sort | tr '\n' ' ')"
expect_eq "standalone storage contains only the standalone container" "podman-rspamd-standalone " "$standalone_containers"
# Standalone does not mount the stack local.d or connect to Redis/Unbound.
mounts="$("${P[@]}" inspect "$CONTAINER_NAME" --format '{{range .Mounts}}{{.Source}}:{{.Destination}} {{end}}' 2>/dev/null)"
expect_not_contains "standalone has no Redis/Unbound config mounts" "podman-rspamd/config" "$mounts"

#----------------------------------------------------------------------------
section "3. Cleanup and default environment preservation"
#----------------------------------------------------------------------------
"${P[@]}" rm -f -t 0 "$CONTAINER_NAME" >/dev/null 2>&1; rm_rc=$?
expect_eq "standalone container removed by exact name" 0 "$rm_rc"
if "${P[@]}" container exists "$CONTAINER_NAME" >/dev/null 2>&1; then bad "standalone container still exists"; else ok "standalone container absent from isolated storage"; fi
if ss -H -ltn "sport = :${PORT}" 2>/dev/null | grep -q .; then bad "host port ${PORT} still listening after cleanup"; else ok "host port ${PORT} released after cleanup"; fi
default_containers_after="$(snapshot_default_containers)"
default_images_after="$(snapshot_default_images)"
default_volumes_after="$(snapshot_default_volumes)"
default_secrets_after="$(snapshot_default_secrets)"
default_networks_after="$(snapshot_default_networks)"
default_routes_after="$(snapshot_default_routes)"
expect_eq "default Podman containers unchanged" "$default_containers_before" "$default_containers_after"
expect_eq "default Podman images unchanged" "$default_images_before" "$default_images_after"
expect_eq "default Podman volumes unchanged" "$default_volumes_before" "$default_volumes_after"
expect_eq "default Podman secrets unchanged" "$default_secrets_before" "$default_secrets_after"
expect_eq "default Podman networks unchanged" "$default_networks_before" "$default_networks_after"
expect_eq "default rootless netns routes unchanged" "$default_routes_before" "$default_routes_after"
expect_not_contains "no standalone container leaked into default storage" "podman-rspamd-standalone" "$default_containers_after"

echo
echo "== SUMMARY"
printf 'documented_port=127.0.0.1:%s:11334\n' "$PORT"
printf 'rspamd_source=%s\n' "$([[ -n "$RSPAMD_ARCHIVE" ]] && echo "oci-archive import" || echo "isolated build")"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
