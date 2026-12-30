#!/usr/bin/env bash
# Isolated end-to-end test for podman-rspamd.
#
# Uses ONLY disposable, isolated resources:
#   - dedicated Podman storage (--root/--runroot/--storage-driver overlay)
#   - dedicated bridge network podman-rspamd-net (10.222.0.0/24) and R06
#     internal network podman-rspamd-redis-net (10.222.1.0/24) inside that storage
#   - loopback test ports 127.0.0.1:28132-28134
#   - temporary state/config/secrets/backups under ~/.cache (removed by exact path)
# The user's default Podman storage (images, containers, volumes, networks,
# secrets) is snapshotted before and after; nothing in it is created or changed.
#
# Prerequisites: rootless Podman (tested with 5.4.2), Buildah, Python 3,
# network egress for pulling the pinned official images and DNS/RBL queries,
# and the external homologated Unbound OCI archive, standardized filename
# unbound_1.26.3-deb13u1-r02_oci.tar (supplied separately, see
# docs/OCI_DISTRIBUTION.md).
#
# This battery uses the test-only lab profile (min_learns=1, greylist disabled).
# The default deployment profile is homologated by tests/deployment_profile_e2e.sh.
#
# Usage: bash tests/isolated_e2e.sh --unbound-archive /path/unbound_1.26.3-deb13u1-r02_oci.tar
#        (or UNBOUND_OCI_ARCHIVE=/path/... bash tests/isolated_e2e.sh)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
# shellcheck source=../scripts/common.sh
source "${PROJECT_DIR}/scripts/common.sh"
set +e  # record failures and continue the battery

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

UNBOUND_ARCHIVE="${UNBOUND_OCI_ARCHIVE:-}"
while (($#)); do
  case "$1" in
    --unbound-archive) [[ $# -ge 2 ]] || { echo "--unbound-archive requires a path" >&2; exit 2; }; UNBOUND_ARCHIVE="$2"; shift 2 ;;
    *) echo "Usage: $0 --unbound-archive PATH" >&2; exit 2 ;;
  esac
done
[[ -n "$UNBOUND_ARCHIVE" && -f "$UNBOUND_ARCHIVE" ]] || {
  echo "ERROR: homologated Unbound OCI archive required: --unbound-archive PATH (or UNBOUND_OCI_ARCHIVE)." >&2
  exit 2
}
UNBOUND_ARCHIVE="$(cd "$(dirname "$UNBOUND_ARCHIVE")" && pwd -P)/$(basename "$UNBOUND_ARCHIVE")"
[[ "$(id -u)" -ne 0 ]] || { echo "Run as a rootless non-root user." >&2; exit 2; }
require_cmd podman python3 buildah sha256sum tar install
[[ -f "$PODMAN_RSPAMD_IMAGE_LOCK" && -f "$UNBOUND_IMAGE_LOCK" ]] || { echo "Image locks missing under images/." >&2; exit 2; }

RSPAMD_TAG="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_TAG)"
RSPAMD_LOCK_DIGEST="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
RSPAMD_LOCK_ID="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_ID)"
RSPAMD_PIN="localhost/podman-rspamd@${RSPAMD_LOCK_DIGEST}"
UNBOUND_TAG="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_TAG)"
UNBOUND_LOCK_DIGEST="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_DIGEST)"
UNBOUND_LOCK_ID="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_ID)"
UNBOUND_PIN="localhost/rspamd-lab-unbound@${UNBOUND_LOCK_DIGEST}"

mkdir -p "${HOME}/.cache"
WORK="$(mktemp -d "${HOME}/.cache/podman-rspamd-e2e.XXXXXX")"
STATE="${WORK}/state"
OUT="${WORK}/out"
mkdir -p "$STATE" "$OUT"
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
printf 'default containers before: %s\n' "$(grep -c . <<<"$default_containers_before")"
printf 'default images before: %s\n' "$(grep -c . <<<"$default_images_before")"

remember_cid() {
  "${P[@]}" inspect --format '{{.Id}}' "$1" 2>/dev/null >> "${WORK}/container-ids" || true
}

cleanup() {
  local cid u
  for c in "${CONTAINERS[@]}"; do
    "${P[@]}" rm -f -t 0 "$c" >/dev/null 2>&1 || true
  done
  "${P[@]}" network rm "$REDIS_NETWORK" "$NETWORK" >/dev/null 2>&1 || true
  # Reset ONLY the transient systemd-run units created for this test's healthchecks
  # (custom --root/--runroot healthcheck timers are unsupported by Podman 5.4.2).
  if [[ -f "${WORK}/container-ids" ]]; then
    while read -r cid; do
      [[ -n "$cid" ]] || continue
      for u in $(systemctl --user list-units --all --no-legend --plain 2>/dev/null \
          | awk '{print $1}' | grep -E "^${cid}-[0-9a-f]+\.(service|timer)$" || true); do
        systemctl --user stop "$u" >/dev/null 2>&1 || true
        systemctl --user reset-failed "$u" >/dev/null 2>&1 || true
      done
    done < "${WORK}/container-ids"
  fi
  "${P[@]}" unshare rm -rf -- "$WORK" >/dev/null 2>&1 || rm -rf -- "$WORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_healthy() {
  local name="$1" tries="${2:-45}" i state
  for ((i = 1; i <= tries; i++)); do
    "${P[@]}" healthcheck run "$name" >/dev/null 2>&1 || true
    state="$("${P[@]}" inspect --format '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name" 2>/dev/null || true)"
    if [[ "$state" == "running/healthy" ]]; then
      sleep 1
      return 0
    fi
    sleep 2
  done
  return 1
}

readiness() {
  PODMAN_RSPAMD_CONTROLLER_PW_FILE="${STATE}/secrets/controller-password" \
  PODMAN_RSPAMD_CONTROLLER_URL="http://127.0.0.1:28134" \
    python3 "${PROJECT_DIR}/config/healthchecks/rspamd-readiness.py" --wait 60
}

start_unbound() {
  "${P[@]}" run -d --name podman-rspamd-unbound --network "$NETWORK" --ip 10.222.0.2 \
    --network-alias podman-rspamd-unbound \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    -v "${STATE}/config/healthchecks/unbound.sh:/etc/podman-rspamd/unbound-healthcheck.sh:ro" \
    --health-cmd '/bin/bash /etc/podman-rspamd/unbound-healthcheck.sh' \
    --health-interval 5s --health-timeout 5s --health-retries 3 --health-start-period 3s \
    "$UNBOUND_PIN" >/dev/null
  remember_cid podman-rspamd-unbound
}

start_redis() {
  "${P[@]}" run -d --name podman-rspamd-redis --network "${REDIS_NETWORK}:ip=${REDIS_NETWORK_REDIS_IP}" \
    --network-alias podman-rspamd-redis \
    --security-opt no-new-privileges \
    --secret podman-rspamd-redis-server-auth \
    -v podman-rspamd-redis-data:/data \
    -v "${STATE}/config/healthchecks/redis.sh:/etc/podman-rspamd/redis-healthcheck.sh:ro" \
    --health-cmd '/bin/bash /etc/podman-rspamd/redis-healthcheck.sh' \
    --health-interval 5s --health-timeout 5s --health-retries 3 --health-start-period 3s \
    "$REDIS_IMAGE" redis-server /run/secrets/podman-rspamd-redis-server-auth \
      --appendonly yes --save 60 1 --loglevel warning --bind 0.0.0.0 \
      --protected-mode yes --dir /data >/dev/null
  remember_cid podman-rspamd-redis
}

start_rspamd() {
  "${P[@]}" run -d --name podman-rspamd-rspamd --network "${NETWORK}:ip=10.222.0.4" \
    --network "${REDIS_NETWORK}:ip=${REDIS_NETWORK_RSPAMD_IP}" \
    --network-alias podman-rspamd-rspamd \
    -p 127.0.0.1:28132:11332 -p 127.0.0.1:28133:11333 -p 127.0.0.1:28134:11334 \
    --security-opt no-new-privileges --cap-drop ALL \
    --secret podman-rspamd-controller-auth --secret podman-rspamd-redis-client-auth \
    -v podman-rspamd-rspamd-data:/var/lib/rspamd \
    -v "${STATE}/config/rspamd/local.d:/etc/rspamd/local.d:ro" \
    -v "${STATE}/config/healthchecks/rspamd-liveness.sh:/etc/podman-rspamd/rspamd-liveness.sh:ro" \
    --health-cmd '/bin/bash /etc/podman-rspamd/rspamd-liveness.sh' \
    --health-interval 5s --health-timeout 5s --health-retries 3 --health-start-period 5s \
    "$RSPAMD_PIN" >/dev/null
  remember_cid podman-rspamd-rspamd
}

stop_remove_stack() {
  local c
  for c in podman-rspamd-rspamd podman-rspamd-redis podman-rspamd-unbound; do
    if "${P[@]}" container exists "$c" >/dev/null 2>&1; then
      "${P[@]}" stop -t 30 "$c" >/dev/null 2>&1 || true
      "${P[@]}" rm "$c" >/dev/null 2>&1 || "${P[@]}" rm -f "$c" >/dev/null 2>&1 || true
    fi
  done
}

wait_stack() {
  local rc=0
  wait_healthy podman-rspamd-unbound 30 || { bad "unbound did not become healthy"; rc=1; }
  wait_healthy podman-rspamd-redis 30 || { bad "redis did not become healthy"; rc=1; }
  if [[ "$rc" -eq 0 ]]; then ok "Unbound and Redis containers running/healthy (manual healthcheck run)"; fi
  wait_healthy podman-rspamd-rspamd 60 || { bad "rspamd did not become healthy"; rc=1; }
  if [[ "$rc" -eq 0 ]]; then ok "Rspamd container running/healthy (manual healthcheck run)"; fi
  local r_out r_rc
  r_out="$(readiness 2>&1)"; r_rc=$?
  printf '  %s\n' "$r_out"
  if [[ "$r_rc" -eq 0 && "$r_out" == READY* ]]; then ok "Rspamd readiness /ready authenticated + /ping (host probe)"; else bad "Rspamd readiness failed: $r_out"; rc=1; fi
  return "$rc"
}

#----------------------------------------------------------------------------
section "0. Locks and isolated environment"
#----------------------------------------------------------------------------
expect_eq "derived podman-rspamd tag is the locked tag" "localhost/podman-rspamd:4.3.5-r04" "$RSPAMD_TAG"
expect_eq "homologated Unbound tag is the locked tag" "localhost/rspamd-lab-unbound:1.26.3-deb13u1-r02" "$UNBOUND_TAG"
printf 'rspamd_lock: tag=%s digest=%s id=%s\n' "$RSPAMD_TAG" "$RSPAMD_LOCK_DIGEST" "$RSPAMD_LOCK_ID"
printf 'unbound_lock: tag=%s digest=%s id=%s\n' "$UNBOUND_TAG" "$UNBOUND_LOCK_DIGEST" "$UNBOUND_LOCK_ID"
rootless_iso="$("${P[@]}" info --format '{{.Host.Security.Rootless}}' 2>/dev/null)"
expect_eq "isolated storage Podman reports rootless=true" "true" "$rootless_iso"

#----------------------------------------------------------------------------
section "1. Build derived podman-rspamd image (isolated storage)"
#----------------------------------------------------------------------------
export PODMAN_RSPAMD_PODMAN="$PC_STR"
export PODMAN_RSPAMD_HOME="$STATE"
"${P[@]}" pull --platform linux/amd64 "$RSPAMD_BASE_IMAGE" >"${WORK}/pull-rspamd-base.log" 2>&1
pull_rc=$?
expect_eq "pull official pinned Rspamd base image into isolated storage" 0 "$pull_rc"
[[ "$pull_rc" -eq 0 ]] || fatal "cannot pull official Rspamd base image (network required)"

build_out="$(bash "${PROJECT_DIR}/scripts/build-rspamd-image.sh" 2>&1)"; build_rc=$?
printf '%s\n' "$build_out" | tail -15 | sed 's/^/  build: /'
expect_eq "scripts/build-rspamd-image.sh exit code (OCI build + lock verification)" 0 "$build_rc"
expect_contains "build verifies derived image against images/rspamd/image.lock" "podman-rspamd image verified" "$build_out"
expect_contains "build reports lock match" "(lock match)" "$build_out"
[[ "$build_rc" -eq 0 ]] || fatal "derived image build/verification failed"

# Rebuild determinism probe: same inputs + timestamp in a second isolated storage must match the lock.
P2=(podman --root "${WORK}/storage-rebuild" --runroot "${WORK}/run-rebuild" --storage-driver overlay)
"${P2[@]}" pull --platform linux/amd64 "$RSPAMD_BASE_IMAGE" >/dev/null 2>&1
PODMAN_RSPAMD_PODMAN="${P2[*]}" PODMAN_RSPAMD_HOME="${WORK}/state-rebuild" bash "${PROJECT_DIR}/scripts/build-rspamd-image.sh" >"${WORK}/rebuild.log" 2>&1; rebuild_rc=$?
expect_eq "second isolated build reproduces the locked digest" 0 "$rebuild_rc"
"${P2[@]}" rm -f podman-rspamd-verify >/dev/null 2>&1 || true

#----------------------------------------------------------------------------
section "2. Image identity, Debian base, Rspamd version, OCI metadata"
#----------------------------------------------------------------------------
inspect_fmt='Id={{.Id}}|Digest={{.Digest}}|Size={{.Size}}|CreatedUnix={{.Created.Unix}}|Arch={{.Architecture}}|Os={{.Os}}|User={{.User}}|Cmd={{json .Config.Cmd}}|Env={{json .Config.Env}}|Exposed={{json .Config.ExposedPorts}}|Labels={{json .Labels}}|Annotations={{json .Annotations}}|RootFS={{json .RootFS}}|ManifestType={{.ManifestType}}'
r_inspect="$("${P[@]}" image inspect "$RSPAMD_TAG" --format "$inspect_fmt")"
expect_contains "derived image ID matches lock" "Id=${RSPAMD_LOCK_ID#sha256:}" "$r_inspect"
expect_contains "derived image manifest digest matches lock" "Digest=${RSPAMD_LOCK_DIGEST}" "$r_inspect"
expect_contains "derived image size matches lock" "Size=$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_SIZE_BYTES)" "$r_inspect"
expect_contains "derived image Created timestamp matches lock" "CreatedUnix=$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_BUILD_TIMESTAMP)" "$r_inspect"
expect_contains "derived image architecture/OS = amd64/linux" "Arch=amd64|Os=linux" "$r_inspect"
expect_contains "derived image manifest is OCI" "ManifestType=application/vnd.oci.image.manifest.v1+json" "$r_inspect"
expect_contains "OCI label title=podman-rspamd" '"org.opencontainers.image.title":"podman-rspamd"' "$r_inspect"
expect_contains "OCI label version=4.3.5-r04" '"org.opencontainers.image.version":"4.3.5-r04"' "$r_inspect"
expect_contains "OCI label revision=R04" '"org.opencontainers.image.revision":"R04"' "$r_inspect"
expect_contains "OCI label licenses=Apache-2.0" '"org.opencontainers.image.licenses":"Apache-2.0"' "$r_inspect"
expect_contains "OCI label source=project URL" "\"org.opencontainers.image.source\":\"${PROJECT_SOURCE_URL}\"" "$r_inspect"
expect_contains "OCI label description present" '"org.opencontainers.image.description":"Rspamd 4.3.5 anti-spam engine' "$r_inspect"
expect_contains "OCI label base-image=pinned official Rspamd digest" "\"io.github.thiagopedro.podman-rspamd.base-image\":\"${RSPAMD_BASE_IMAGE}\"" "$r_inspect"
expect_contains "manifest annotation base.digest=official Rspamd digest" "\"org.opencontainers.image.base.digest\":\"${RSPAMD_BASE_IMAGE##*@}\"" "$r_inspect"

base_inspect="$("${P[@]}" image inspect "$RSPAMD_BASE_IMAGE" --format "$inspect_fmt")"
derived_runtime="$("${P[@]}" image inspect "$RSPAMD_TAG" --format '{{.User}}|{{json .Config.Cmd}}|{{json .Config.Env}}|{{json .Config.ExposedPorts}}|{{json .RootFS}}|{{json .Config.Entrypoint}}')"
base_runtime="$("${P[@]}" image inspect "$RSPAMD_BASE_IMAGE" --format '{{.User}}|{{json .Config.Cmd}}|{{json .Config.Env}}|{{json .Config.ExposedPorts}}|{{json .RootFS}}|{{json .Config.Entrypoint}}')"
expect_eq "runtime config + rootfs layers identical to official Rspamd base (metadata-only derivative)" "$base_runtime" "$derived_runtime"
base_digest="$("${P[@]}" image inspect "$RSPAMD_BASE_IMAGE" --format '{{.Digest}}')"
if [[ "$RSPAMD_LOCK_DIGEST" != "$base_digest" ]]; then
  ok "derived digest differs from official digest (recorded in images/rspamd/image.lock): ${RSPAMD_LOCK_DIGEST} vs ${base_digest}"
else
  bad "derived digest unexpectedly equals the official digest"
fi

os_rel="$("${P[@]}" run --rm --network none --entrypoint cat "$RSPAMD_PIN" /etc/os-release)"
expect_contains "derived image base distribution is Debian" "ID=debian" "$os_rel"
expect_contains "derived image Debian release is trixie (13)" "VERSION_CODENAME=trixie" "$os_rel"
expect_contains "derived image Debian version ID 13" 'VERSION_ID="13"' "$os_rel"
rspamd_ver_out="$("${P[@]}" run --rm --network none --entrypoint rspamadm "$RSPAMD_PIN" --version 2>&1)"
expect_contains "rspamadm reports Rspamadm 4.3.5" "Rspamadm 4.3.5" "$rspamd_ver_out"
rspamd_id_out="$("${P[@]}" run --rm --network none "$RSPAMD_PIN" id)"
expect_contains "derived image runs as non-root uid 11333 (_rspamd)" "uid=11333(_rspamd) gid=11333(_rspamd)" "$rspamd_id_out"

#----------------------------------------------------------------------------
section "3. Import homologated Unbound archive + pull Redis (isolated storage)"
#----------------------------------------------------------------------------
import_u_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image unbound --archive "$UNBOUND_ARCHIVE" --isolated "$WORK" 2>&1)"; import_u_rc=$?
printf '%s\n' "$import_u_out" | tail -8 | sed 's/^/  import-unbound: /'
expect_eq "import homologated Unbound OCI archive into isolated storage" 0 "$import_u_rc"
expect_contains "Unbound import verifies lock identity" "Unbound image verified" "$import_u_out"
expect_contains "Unbound import reports lock match" "(lock match)" "$import_u_out"
[[ "$import_u_rc" -eq 0 ]] || fatal "Unbound import failed"

"${P[@]}" pull --platform linux/amd64 "$REDIS_IMAGE" >"${WORK}/pull-redis.log" 2>&1; redis_pull_rc=$?
expect_eq "pull official pinned Redis image into isolated storage" 0 "$redis_pull_rc"
[[ "$redis_pull_rc" -eq 0 ]] || fatal "cannot pull official Redis image (network required)"
redis_ver_out="$("${P[@]}" run --rm --network none --entrypoint redis-server "$REDIS_IMAGE" --version 2>&1)"
expect_contains "Redis image reports Redis server 8.12.2" "Redis server v=8.12.2" "$redis_ver_out"
unbound_os="$("${P[@]}" run --rm --network none --entrypoint cat "$UNBOUND_PIN" /etc/os-release)"
expect_contains "Unbound image base distribution is Debian" "ID=debian" "$unbound_os"
unbound_ver="$("${P[@]}" run --rm --network none --entrypoint /usr/sbin/unbound "$UNBOUND_PIN" -V 2>&1 | head -1)"
expect_contains "Unbound image reports Unbound 1.26.3" "Version 1.26.3" "$unbound_ver"

#----------------------------------------------------------------------------
section "4. Isolated runtime: config, secrets, network, containers, health"
#----------------------------------------------------------------------------
PROFILE=lab
install -d -m 0755 "${STATE}/config/rspamd/local.d" "${STATE}/config/healthchecks" "${STATE}/secrets"
chmod 0700 "${STATE}/secrets"
install -m 0644 "${PROJECT_DIR}"/config/rspamd/base/*.inc "${PROJECT_DIR}"/config/rspamd/base/*.conf "${STATE}/config/rspamd/local.d/"
install -m 0644 "${PROJECT_DIR}"/config/rspamd/${PROFILE}/*.conf "${STATE}/config/rspamd/local.d/"
install -m 0755 "${PROJECT_DIR}"/config/healthchecks/*.sh "${PROJECT_DIR}"/config/healthchecks/*.py "${STATE}/config/healthchecks/"
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > "${STATE}/secrets/redis-password")
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > "${STATE}/secrets/controller-password")
chmod 0600 "${STATE}/secrets/redis-password" "${STATE}/secrets/controller-password"
secret_label_project="io.github.thiagopedro.podman-rspamd.project=podman-rspamd"
secret_label_revision="io.github.thiagopedro.podman-rspamd.revision=R04"
redis_pw="$(cat "${STATE}/secrets/redis-password")"
printf 'requirepass %s\n' "$redis_pw" | "${P[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" podman-rspamd-redis-server-auth - >/dev/null
printf 'password = "%s";\n' "$redis_pw" | "${P[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" podman-rspamd-redis-client-auth - >/dev/null
unset redis_pw
ctrl_pw="$(cat "${STATE}/secrets/controller-password")"
ctrl_hash="$(PODMAN_RSPAMD_CTRL_PW="$ctrl_pw" "${P[@]}" run --rm --network none --platform linux/amd64 -e PODMAN_RSPAMD_CTRL_PW "$RSPAMD_PIN" bash -c 'exec rspamadm pw -e -p "$PODMAN_RSPAMD_CTRL_PW"')"
unset ctrl_pw
ctrl_hash_ok=0
[[ "$ctrl_hash" == \$2\$* ]] && ctrl_hash_ok=1
{ printf 'password = "%s";\n' "$ctrl_hash"; } | "${P[@]}" secret create --label "$secret_label_project" --label "$secret_label_revision" podman-rspamd-controller-auth - >/dev/null
unset ctrl_hash
expect_eq "controller secret is a PBKDF2 rspamadm hash (value never printed)" 1 "$ctrl_hash_ok"
# (the secret value is never printed; validate the creation succeeded by listing names only)
secrets_iso="$("${P[@]}" secret ls --format '{{.Name}}' | sort | tr '\n' ' ')"
expect_contains "three Podman secrets created in isolated storage" "podman-rspamd-controller-auth" "$secrets_iso"
expect_contains "redis server secret present in isolated storage" "podman-rspamd-redis-server-auth" "$secrets_iso"
expect_contains "redis client secret present in isolated storage" "podman-rspamd-redis-client-auth" "$secrets_iso"

"${P[@]}" network create --label "$secret_label_project" --label "$secret_label_revision" \
  --subnet "$NETWORK_SUBNET" --gateway "$NETWORK_GATEWAY" "$NETWORK" >/dev/null; net_rc=$?
expect_eq "create private bridge network 10.222.0.0/24 in isolated storage" 0 "$net_rc"
"${P[@]}" network create --label "$secret_label_project" --label "$secret_label_revision" \
  --internal --subnet "$REDIS_NETWORK_SUBNET" --gateway "$REDIS_NETWORK_GATEWAY" "$REDIS_NETWORK" >/dev/null; rnet_rc=$?
expect_eq "create internal Redis bridge network 10.222.1.0/24 in isolated storage" 0 "$rnet_rc"
redis_net_json="$("${P[@]}" network inspect "$REDIS_NETWORK" 2>&1)"
expect_contains "isolated Redis network is internal" '"internal": true' "$redis_net_json"
expect_contains "isolated Redis network subnet is 10.222.1.0/24" '"subnet": "10.222.1.0/24"' "$redis_net_json"
"${P[@]}" volume create --label "$secret_label_project" --label "$secret_label_revision" podman-rspamd-rspamd-data >/dev/null
"${P[@]}" volume create --label "$secret_label_project" --label "$secret_label_revision" podman-rspamd-redis-data >/dev/null

start_unbound; start_redis; start_rspamd
wait_stack; stack_rc=$?
[[ "$stack_rc" -eq 0 ]] || fatal "stack did not become healthy/ready in isolated environment"

#----------------------------------------------------------------------------
section "5. Rootless execution, privileges and capabilities"
#----------------------------------------------------------------------------
rootless_runtime="$("${P[@]}" info --format '{{.Host.Security.Rootless}}')"
expect_eq "runtime uses rootless Podman" "true" "$rootless_runtime"
rspamd_uid="$("${P[@]}" exec podman-rspamd-rspamd id -u)"; rspamd_grp="$("${P[@]}" exec podman-rspamd-rspamd id -gn)"
expect_eq "Rspamd process user is non-root uid 11333" "11333" "$rspamd_uid"
expect_eq "Rspamd process primary group is _rspamd" "_rspamd" "$rspamd_grp"
unbound_uid="$("${P[@]}" exec podman-rspamd-unbound id -u)"; unbound_grp="$("${P[@]}" exec podman-rspamd-unbound id -gn)"
expect_eq "Unbound process user is non-root uid 100" "100" "$unbound_uid"
expect_eq "Unbound process primary group is unbound" "unbound" "$unbound_grp"
redis_top="$("${P[@]}" top podman-rspamd-redis user comm args 2>&1)"
expect_contains "Redis server process runs as unprivileged redis user" "redis" "$redis_top"

caps_rspamd="$("${P[@]}" exec podman-rspamd-rspamd grep -E '^Cap(Eff|Bnd):' /proc/1/status)"
expect_contains "Rspamd PID 1 effective capabilities dropped (CapEff=0)" "CapEff:	0000000000000000" "$caps_rspamd"
expect_contains "Rspamd PID 1 bounding capabilities dropped (CapBnd=0)" "CapBnd:	0000000000000000" "$caps_rspamd"
caps_unbound="$("${P[@]}" exec podman-rspamd-unbound grep -E '^Cap(Eff|Bnd):' /proc/1/status)"
expect_contains "Unbound PID 1 effective capabilities dropped (CapEff=0)" "CapEff:	0000000000000000" "$caps_unbound"
expect_contains "Unbound PID 1 bounding capabilities dropped (CapBnd=0)" "CapBnd:	0000000000000000" "$caps_unbound"

for spec in "rspamd:false" "redis:false" "unbound:true"; do
  c="${spec%%:*}"; ro_expected="${spec##*:}"; cname="podman-rspamd-${c}"
  cinfo="$("${P[@]}" inspect "$cname" --format 'privileged={{.HostConfig.Privileged}}|ro={{.HostConfig.ReadonlyRootfs}}|capadd={{json .HostConfig.CapAdd}}|capdrop={{len .HostConfig.CapDrop}}|secopt={{json .HostConfig.SecurityOpt}}|netmode={{.HostConfig.NetworkMode}}|userns={{.HostConfig.UsernsMode}}')"
  cnetworks="$("${P[@]}" inspect "$cname" --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
  printf '  %s: %s networks=%s\n' "$cname" "$cinfo" "$cnetworks"
  expect_contains "${cname}: privileged=false" "privileged=false" "$cinfo"
  expect_contains "${cname}: rootfs read-only=${ro_expected}" "ro=${ro_expected}" "$cinfo"
  expect_contains "${cname}: CapAdd empty" "capadd=[]" "$cinfo"
  expect_contains "${cname}: no-new-privileges" "no-new-privileges" "$cinfo"
  expect_not_contains "${cname}: not using host network" "netmode=host" "$cinfo"
  case "$c" in
    rspamd)
      expect_contains "${cname}: attached to original network ${NETWORK}" "$NETWORK" "$cnetworks"
      expect_contains "${cname}: attached to internal Redis network ${REDIS_NETWORK}" "$REDIS_NETWORK" "$cnetworks"
      ;;
    redis)
      expect_contains "${cname}: attached to internal Redis network ${REDIS_NETWORK}" "$REDIS_NETWORK" "$cnetworks"
      expect_not_contains "${cname}: not attached to original network ${NETWORK}" "$NETWORK" "$cnetworks"
      ;;
    unbound)
      expect_contains "${cname}: attached to original network ${NETWORK}" "$NETWORK" "$cnetworks"
      expect_not_contains "${cname}: not attached to internal Redis network ${REDIS_NETWORK}" "$REDIS_NETWORK" "$cnetworks"
      ;;
  esac
done
capdrop_rspamd="$("${P[@]}" inspect podman-rspamd-rspamd --format '{{len .HostConfig.CapDrop}}')"
if [[ "$capdrop_rspamd" -ge 10 ]]; then ok "Rspamd CapDrop expanded to ${capdrop_rspamd} capabilities (--cap-drop ALL)"; else bad "Rspamd CapDrop list unexpectedly small (${capdrop_rspamd})"; fi
capdrop_unbound="$("${P[@]}" inspect podman-rspamd-unbound --format '{{len .HostConfig.CapDrop}}')"
if [[ "$capdrop_unbound" -ge 10 ]]; then ok "Unbound CapDrop expanded to ${capdrop_unbound} capabilities (--cap-drop ALL)"; else bad "Unbound CapDrop list unexpectedly small (${capdrop_unbound})"; fi

ports_r="$("${P[@]}" port podman-rspamd-rspamd)"
printf '%s\n' "$ports_r" | sed 's/^/  rspamd-port: /'
expect_contains "Rspamd publishes Milter on loopback 127.0.0.1:28132" "127.0.0.1:28132" "$ports_r"
expect_contains "Rspamd publishes normal/HTTP on loopback 127.0.0.1:28133" "127.0.0.1:28133" "$ports_r"
expect_contains "Rspamd publishes controller on loopback 127.0.0.1:28134" "127.0.0.1:28134" "$ports_r"
expect_not_contains "Rspamd publishes no wildcard address" "0.0.0.0" "$ports_r"
ports_redis="$("${P[@]}" port podman-rspamd-redis 2>/dev/null || true)"
expect_eq "Redis publishes no host port" "" "$ports_redis"
ports_unbound="$("${P[@]}" port podman-rspamd-unbound 2>/dev/null || true)"
expect_eq "Unbound publishes no host port" "" "$ports_unbound"
ss_ports="$(ss -H -ltn 'sport = :28132 or sport = :28133 or sport = :28134' 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ' ')"
printf '  host listeners: %s\n' "$ss_ports"
expect_not_contains "no wildcard listener on test ports" "0.0.0.0" "$ss_ports"

#----------------------------------------------------------------------------
section "6. Configuration separation and Rspamd configtest"
#----------------------------------------------------------------------------
local_d_files="$(ls -1 "${STATE}/config/rspamd/local.d" | sort | tr '\n' ' ')"
printf '  runtime local.d: %s\n' "$local_d_files"
expect_contains "runtime local.d includes deployment-independent base options" "options.inc" "$local_d_files"
expect_contains "runtime local.d uses lab profile override for tests" "classifier-bayes.conf" "$local_d_files"
expect_not_contains "runtime local.d contains no production/deployment template markers" "production-templates" "$local_d_files"
configtest_out="$("${P[@]}" exec podman-rspamd-rspamd rspamadm configtest 2>&1)"; configtest_rc=$?
printf '  %s\n' "$configtest_out"
expect_eq "rspamadm configtest exit code" 0 "$configtest_rc"
expect_contains "rspamadm configtest reports syntax OK" "syntax OK" "$configtest_out"
san_cfg="$(PODMAN_CMD="$PC_STR" python3 "${TESTS_DIR}/sanitized_config.py" 2>&1)"; san_rc=$?
printf '%s\n' "$san_cfg" | sed 's/^/  config: /'
expect_eq "sanitized config dump exit code" 0 "$san_rc"
expect_contains "effective task_timeout is 15" "options.task_timeout = 15" "$san_cfg"
expect_contains "effective Redis password is redacted" "redis.password = [SET, REDACTED]" "$san_cfg"
expect_contains "effective controller password is redacted" "password=[SET, REDACTED]" "$san_cfg"
expect_contains "lab profile min_learns=1 active in isolated test" "min_learns=1" "$san_cfg"
expect_contains "greylisting disabled in lab profile" "greylist.enabled = False" "$san_cfg"
expect_not_contains "sanitized config output contains no PBKDF2 hash" '$2$' "$san_cfg"

#----------------------------------------------------------------------------
section "7. Redis communication"
#----------------------------------------------------------------------------
getent_redis="$("${P[@]}" exec podman-rspamd-rspamd getent hosts podman-rspamd-redis 2>&1)"
expect_contains "Rspamd resolves podman-rspamd-redis to 10.222.1.2" "10.222.1.2" "$getent_redis"
getent_unbound="$("${P[@]}" exec podman-rspamd-rspamd getent hosts podman-rspamd-unbound 2>&1)"
expect_contains "Rspamd resolves podman-rspamd-unbound to 10.222.0.2" "10.222.0.2" "$getent_unbound"
probe0="$(PODMAN_CMD="$PC_STR" bash "${TESTS_DIR}/redis_probe.sh" 2>&1)"; probe0_rc=$?
printf '%s\n' "$probe0" | grep -E 'auth_ping|noauth_ping|wrongpass_ping' | sed 's/^/  redis: /'
expect_eq "Redis probe exit code" 0 "$probe0_rc"
expect_contains "authenticated Redis PING returns PONG" "auth_ping=PONG" "$probe0"
expect_contains "Redis refuses unauthenticated PING" "NOAUTH" "$probe0"
expect_contains "Redis refuses wrong password" "WRONGPASS" "$probe0"

#----------------------------------------------------------------------------
section "8. Unbound communication, DNSSEC and RBL test points"
#----------------------------------------------------------------------------
warm_line=""
for attempt in $(seq 1 30); do
  warm_line="$("${P[@]}" unshare --rootless-netns python3 "${TESTS_DIR}/dns-probe.py" example.com 10.222.0.2 5335 2>&1 || true)"
  grep -q 'rcode=NOERROR ad=1' <<<"$warm_line" && break
  sleep 2
done
printf '  warmup attempts=%s %s\n' "$attempt" "$warm_line"
expect_contains "Unbound answers example.com with DNSSEC AD=1" "rcode=NOERROR ad=1" "$warm_line"
for name in cloudflare.com example.com dnssec-failed.org; do
  line="$("${P[@]}" unshare --rootless-netns python3 "${TESTS_DIR}/dns-probe.py" "$name" 10.222.0.2 5335 2>&1 || true)"
  printf '  %s\n' "$line"
  case "$name" in
    cloudflare.com|example.com) expect_contains "DNSSEC valid ${name}: NOERROR AD=1" "rcode=NOERROR ad=1" "$line" ;;
    dnssec-failed.org) expect_contains "DNSSEC bogus dnssec-failed.org: SERVFAIL" "rcode=SERVFAIL" "$line" ;;
  esac
done
rbl_out=""
for rbl_try in 1 2 3; do
  rbl_out="$(PODMAN_RSPAMD_DNS_SERVER=10.222.0.2 PODMAN_RSPAMD_DNS_PORT=5335 "${P[@]}" unshare --rootless-netns python3 "${TESTS_DIR}/rbl_dns_checks.py" 2>&1)"; rbl_rc=$?
  printf '  rbl try=%s rc=%s\n' "$rbl_try" "$rbl_rc"
  [[ "$rbl_rc" -eq 0 ]] && break
  printf '%s\n' "$rbl_out" | grep '^FAIL ' | sed 's/^/  rbl-retry: /' || true
  sleep 4
done
printf '%s\n' "$rbl_out" | grep -E '^(OK|FAIL|==)' | sed 's/^/  rbl: /'
expect_eq "RBL/DNSSEC test points through Unbound" 0 "$rbl_rc"
expect_contains "tests/rbl_dns_checks.py 14/14" "checks_passed=14 checks_failed=0" "$rbl_out"

#----------------------------------------------------------------------------
section "9. HTTP, Milter and GTUBE"
#----------------------------------------------------------------------------
export PODMAN_RSPAMD_CONTROLLER_URL="http://127.0.0.1:28134"
export PODMAN_RSPAMD_NORMAL_URL="http://127.0.0.1:28133"
export PODMAN_RSPAMD_MILTER_HOST="127.0.0.1"
export PODMAN_RSPAMD_MILTER_PORT="28132"
export PODMAN_RSPAMD_CONTROLLER_PW_FILE="${STATE}/secrets/controller-password"
for sub in ping ready auth scan; do
  out="$(cd "${TESTS_DIR}" && python3 http_checks.py "$sub" 2>&1)"; rc=$?
  printf '%s\n' "$out" | sed "s/^/  http[$sub]: /"
  expect_eq "http_checks.py ${sub} exit code" 0 "$rc"
  expect_contains "http_checks.py ${sub} reports no failures" "SUMMARY failures=0" "$out"
  case "$sub" in
    scan)
      expect_contains "benign synthetic scan has no *_BLOCKED symbols" "blocked_symbols=[]" "$out"
      expect_contains "GTUBE synthetic scan is rejected with score 15.0 and passthrough GTUBE" "action=reject score=15.0 passthrough=GTUBE" "$out"
      ;;
  esac
done
milter_out="$(cd "${TESTS_DIR}" && python3 milter_probe.py 2>&1)"; milter_rc=$?
printf '%s\n' "$milter_out" | sed 's/^/  milter: /'
expect_eq "milter_probe.py exit code" 0 "$milter_rc"
expect_contains "Milter benign synthetic session accepted" "milter functional benign.eml: OPTNEG version=6" "$milter_out"
expect_contains "Milter GTUBE synthetic session rejected with 554 5.7.1 Gtube pattern" "verdict=replycode code=554" "$milter_out"
expect_contains "plain HTTP on Milter port not answered as HTTP" "rejects plain HTTP" "$milter_out"
for sub in learn-known learn-fresh bayes-known; do
  out="$(cd "${TESTS_DIR}" && python3 http_checks.py "$sub" 2>&1)"; rc=$?
  printf '%s\n' "$out" | sed "s/^/  bayes[$sub]: /"
  expect_eq "http_checks.py ${sub} exit code (Bayes via Redis)" 0 "$rc"
done
probe1="$(PODMAN_CMD="$PC_STR" bash "${TESTS_DIR}/redis_probe.sh" 2>&1)"
expect_contains "Redis stores Bayes spam token key after learning" "has_bayes_spam_keys=1" "$probe1"
expect_contains "Redis stores Bayes ham token key after learning" "has_bayes_ham_keys=1" "$probe1"

#----------------------------------------------------------------------------
section "10. Persistence across container recreation + backup/restore"
#----------------------------------------------------------------------------
marker="podman-rspamd-synthetic-marker-r04"
"${P[@]}" exec podman-rspamd-rspamd bash -c "printf '%s' '${marker}' > /var/lib/rspamd/e2e-marker.txt"
marker_sha_before="$("${P[@]}" exec podman-rspamd-rspamd sha256sum /var/lib/rspamd/e2e-marker.txt | awk '{print $1}')"
redis_set="$("${P[@]}" exec -e MARKER="$marker" podman-rspamd-redis bash -c 'set -e; auth="$(sed -n "s/^requirepass //p" /run/secrets/podman-rspamd-redis-server-auth)"; export REDISCLI_AUTH="$auth"; redis-cli -h 127.0.0.1 set podman-rspamd:e2e:marker "$MARKER"')"
expect_contains "synthetic Redis marker written" "OK" "$redis_set"

stop_remove_stack
start_unbound; start_redis; start_rspamd
wait_stack; recreate_rc=$?
[[ "$recreate_rc" -eq 0 ]] || fatal "stack did not restart healthy after container re-creation"

"${P[@]}" exec podman-rspamd-rspamd test -f /var/lib/rspamd/e2e-marker.txt; f_rc=$?
expect_eq "Rspamd volume marker file survives container removal/recreation" 0 "$f_rc"
marker_val="$("${P[@]}" exec podman-rspamd-rspamd cat /var/lib/rspamd/e2e-marker.txt 2>/dev/null)"
expect_eq "Rspamd volume marker content preserved" "$marker" "$marker_val"
marker_sha_after="$("${P[@]}" exec podman-rspamd-rspamd sha256sum /var/lib/rspamd/e2e-marker.txt | awk '{print $1}')"
expect_eq "Rspamd volume marker SHA-256 preserved" "$marker_sha_before" "$marker_sha_after"
redis_get="$("${P[@]}" exec podman-rspamd-redis bash -c 'set -e; auth="$(sed -n "s/^requirepass //p" /run/secrets/podman-rspamd-redis-server-auth)"; export REDISCLI_AUTH="$auth"; redis-cli -h 127.0.0.1 get podman-rspamd:e2e:marker')"
expect_eq "Redis marker key survives container removal/recreation" "$marker" "$redis_get"
out="$(cd "${TESTS_DIR}" && python3 http_checks.py bayes-known 2>&1)"; rc=$?
expect_eq "Bayes state survives container recreation (known spam/ham)" 0 "$rc"
out="$(cd "${TESTS_DIR}" && python3 http_checks.py scan 2>&1)"; rc=$?
expect_eq "scan still works after container recreation" 0 "$rc"

# Backup with project script, simulate total loss of volumes + state, restore.
ctrl_pw_sha_before="$(sha256sum "${STATE}/secrets/controller-password" | awk '{print $1}')"
ctrl_secret_mount_sha_before="$("${P[@]}" exec podman-rspamd-rspamd sha256sum /run/secrets/podman-rspamd-controller-auth | awk '{print $1}')"
stop_remove_stack
backup_out="$(PODMAN_RSPAMD_PODMAN="$PC_STR" PODMAN_RSPAMD_HOME="$STATE" bash "${PROJECT_DIR}/scripts/backup.sh" --output "${WORK}/backup" 2>&1)"; backup_rc=$?
printf '%s\n' "$backup_out" | tail -8 | sed 's/^/  backup: /'
expect_eq "scripts/backup.sh exit code (isolated storage, stopped stack)" 0 "$backup_rc"
[[ -f "${WORK}/backup/MANIFEST.sha256" ]] && ok "backup MANIFEST.sha256 created" || bad "backup MANIFEST.sha256 missing"
ls -1 "${WORK}/backup" | sort | tr '\n' ' ' | sed 's/^/  backup files: /'; echo
"${P[@]}" volume rm podman-rspamd-rspamd-data podman-rspamd-redis-data >/dev/null; volrm_rc=$?
expect_eq "named volumes removed to simulate loss" 0 "$volrm_rc"
rm -rf "$STATE"
restore_out="$(PODMAN_RSPAMD_PODMAN="$PC_STR" PODMAN_RSPAMD_HOME="$STATE" bash "${PROJECT_DIR}/scripts/restore.sh" --from "${WORK}/backup" 2>&1)"; restore_rc=$?
printf '%s\n' "$restore_out" | tail -8 | sed 's/^/  restore: /'
expect_eq "scripts/restore.sh exit code (clean isolated storage)" 0 "$restore_rc"
[[ -s "${STATE}/secrets/controller-password" && -s "${STATE}/secrets/redis-password" ]] && ok "restored credential files present" || bad "restored credential files missing"
sec_mode="$(stat -c '%a' "${STATE}/secrets/controller-password")"
expect_eq "restored secret file mode is 0600" "600" "$sec_mode"
ctrl_pw_sha_after="$(sha256sum "${STATE}/secrets/controller-password" | awk '{print $1}')"
if [[ "$ctrl_pw_sha_before" == "$ctrl_pw_sha_after" ]]; then ok "restored controller password file identical to backup source"; else bad "restored controller password file differs from backup source"; fi
start_unbound; start_redis; start_rspamd
ctrl_secret_mount_sha_after="$("${P[@]}" exec podman-rspamd-rspamd sha256sum /run/secrets/podman-rspamd-controller-auth | awk '{print $1}')"
if [[ "$ctrl_secret_mount_sha_before" == "$ctrl_secret_mount_sha_after" ]]; then ok "controller Podman secret content unchanged across backup/restore"; else bad "controller Podman secret content changed across backup/restore"; fi
wait_stack; restore_stack_rc=$?
if [[ "$restore_stack_rc" -ne 0 ]]; then
  printf '  debug: pwfile_equal=%s secret_equal=%s\n' "$([[ "$ctrl_pw_sha_before" == "$ctrl_pw_sha_after" ]] && echo yes || echo no)" "$([[ "$ctrl_secret_mount_sha_before" == "$ctrl_secret_mount_sha_after" ]] && echo yes || echo no)"
  fatal "stack did not start healthy after restore"
fi
marker_val="$("${P[@]}" exec podman-rspamd-rspamd cat /var/lib/rspamd/e2e-marker.txt 2>/dev/null)"
expect_eq "Rspamd marker preserved through backup/restore" "$marker" "$marker_val"
redis_get="$("${P[@]}" exec podman-rspamd-redis bash -c 'set -e; auth="$(sed -n "s/^requirepass //p" /run/secrets/podman-rspamd-redis-server-auth)"; export REDISCLI_AUTH="$auth"; redis-cli -h 127.0.0.1 get podman-rspamd:e2e:marker')"
expect_eq "Redis marker preserved through backup/restore" "$marker" "$redis_get"
out="$(cd "${TESTS_DIR}" && python3 http_checks.py bayes-known 2>&1)"; rc=$?
expect_eq "Bayes state preserved through backup/restore" 0 "$rc"
out="$(cd "${TESTS_DIR}" && python3 http_checks.py scan 2>&1)"; rc=$?
expect_eq "scan works after backup/restore" 0 "$rc"

#----------------------------------------------------------------------------
section "11. OCI export/import roundtrip and divergence probe"
#----------------------------------------------------------------------------
inside_out="$(bash "${PROJECT_DIR}/scripts/export-image.sh" --image rspamd --isolated "$WORK" --output "${PROJECT_DIR}/must-not-exist.tar" 2>&1)"; inside_rc=$?
expect_not_contains "export-image.sh refuses archive inside project tree (rc=${inside_rc})" "OCI archive exported" "$inside_out"
if [[ "$inside_rc" -ne 0 && ! -e "${PROJECT_DIR}/must-not-exist.tar" ]]; then ok "no archive created inside the project tree"; else bad "export-image.sh allowed/failed to block archive inside the project tree"; rm -f "${PROJECT_DIR}/must-not-exist.tar"; fi

RSPAMD_EXPORT="${OUT}/podman-rspamd_4.3.5-r04_oci.tar"
export_r_out="$(bash "${PROJECT_DIR}/scripts/export-image.sh" --image rspamd --isolated "$WORK" --output "$RSPAMD_EXPORT" 2>&1)"; export_r_rc=$?
printf '%s\n' "$export_r_out" | tail -6 | sed 's/^/  export-rspamd: /'
expect_eq "export derived podman-rspamd image to OCI archive (--uncompressed)" 0 "$export_r_rc"
expect_contains "static OCI validation PASS for exported Rspamd archive" "RESULT=PASS" "$export_r_out"
if ( cd "$OUT" && sha256sum -c "podman-rspamd_4.3.5-r04_oci.tar.sha256" >/dev/null 2>&1 ); then ok "Rspamd archive SHA-256 sidecar verifies"; else bad "Rspamd archive SHA-256 sidecar failed"; fi

import_r_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image rspamd --archive "$RSPAMD_EXPORT" --isolated "${WORK}/imp-rspamd" 2>&1)"; import_r_rc=$?
printf '%s\n' "$import_r_out" | tail -5 | sed 's/^/  import-rspamd: /'
expect_eq "import derived podman-rspamd archive into fresh isolated storage" 0 "$import_r_rc"
expect_contains "imported podman-rspamd image matches lock" "(lock match)" "$import_r_out"
ensure_r_out="$(bash "${PROJECT_DIR}/scripts/ensure-image.sh" --image rspamd --isolated "${WORK}/imp-rspamd" 2>&1)"; ensure_r_rc=$?
expect_eq "ensure-image.sh --isolated accepts imported Rspamd image without build" 0 "$ensure_r_rc"
expect_contains "ensure reports imported image; no build attempted" "no build attempted" "$ensure_r_out"

UNBOUND_EXPORT="${OUT}/unbound_1.26.3-deb13u1-r02_oci.tar"
export_u_out="$(bash "${PROJECT_DIR}/scripts/export-image.sh" --image unbound --isolated "$WORK" --output "$UNBOUND_EXPORT" 2>&1)"; export_u_rc=$?
expect_eq "export homologated Unbound image to OCI archive (--uncompressed)" 0 "$export_u_rc"
expect_contains "static OCI validation PASS for exported Unbound archive" "RESULT=PASS" "$export_u_out"
import_u2_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image unbound --archive "$UNBOUND_EXPORT" --isolated "${WORK}/imp-unbound" 2>&1)"; import_u2_rc=$?
expect_eq "re-import exported Unbound archive into fresh isolated storage" 0 "$import_u2_rc"
expect_contains "re-imported Unbound image still matches the unchanged lock" "(lock match)" "$import_u2_out"

# Divergence probe: default save (gzip) rewrites the manifest and breaks the digest pin.
COMPRESSED="${OUT}/rspamd-compressed-default-save.tar"
"${P[@]}" save --format oci-archive -o "$COMPRESSED" "$RSPAMD_TAG" >/dev/null 2>&1; comp_save_rc=$?
expect_eq "control: podman save without --uncompressed exits 0" 0 "$comp_save_rc"
python3 "${PROJECT_DIR}/scripts/oci-archive-check.py" --archive "$COMPRESSED" --lock "$PODMAN_RSPAMD_IMAGE_LOCK" >"${WORK}/compressed-check.txt" 2>&1; comp_check_rc=$?
if [[ "$comp_check_rc" -ne 0 ]]; then ok "static OCI check rejects compressed archive (fail closed): $(grep -m1 '^FAIL ' "${WORK}/compressed-check.txt" || true)"; else bad "static OCI check unexpectedly accepted compressed archive"; fi
comp_import_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image rspamd --archive "$COMPRESSED" --isolated "${WORK}/imp-compressed" 2>&1)"; comp_import_rc=$?
if [[ "$comp_import_rc" -ne 0 && ! -d "${WORK}/imp-compressed/storage" ]]; then ok "import script refuses compressed archive (rc=${comp_import_rc}) without creating storage"; else bad "import script unexpectedly accepted compressed archive"; fi
mkdir -p "${WORK}/imp-compressed/storage" "${WORK}/imp-compressed/run"
PC=(podman --root "${WORK}/imp-compressed/storage" --runroot "${WORK}/imp-compressed/run" --storage-driver overlay)
"${PC[@]}" load -i "$COMPRESSED" >/dev/null 2>&1
comp_digest="$("${PC[@]}" image inspect "$RSPAMD_TAG" --format '{{.Digest}}' 2>/dev/null || true)"
comp_id="$("${PC[@]}" image inspect "$RSPAMD_TAG" --format '{{.Id}}' 2>/dev/null || true)"
expect_eq "compressed archive preserves Image ID (config digest)" "${RSPAMD_LOCK_ID#sha256:}" "$comp_id"
if [[ -n "$comp_digest" && "$comp_digest" != "$RSPAMD_LOCK_DIGEST" ]]; then ok "compressed archive rewrites manifest digest: ${comp_digest} != ${RSPAMD_LOCK_DIGEST}"; else bad "compressed archive did not change the manifest digest as expected"; fi
if "${PC[@]}" image exists "$RSPAMD_PIN" >/dev/null 2>&1; then bad "digest-pinned reference unexpectedly resolves after compressed save/load"; else ok "digest-pinned reference ${RSPAMD_PIN} does not resolve after compressed save/load (pin lost)"; fi

#----------------------------------------------------------------------------
section "12. Default (homologated) environment preservation"
#----------------------------------------------------------------------------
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
expect_not_contains "no podman-rspamd container leaked into default storage" "podman-rspamd-" "$default_containers_after"
expect_not_contains "no podman-rspamd image leaked into default storage" "localhost/podman-rspamd" "$default_images_after"
expect_not_contains "no podman-rspamd network leaked into default storage" "podman-rspamd-net" "$default_networks_after"
expect_not_contains "no podman-rspamd internal Redis network leaked into default storage" "podman-rspamd-redis-net" "$default_networks_after"
expect_not_contains "no podman-rspamd volume leaked into default storage" "podman-rspamd-" "$default_volumes_after"
expect_not_contains "no podman-rspamd secret leaked into default storage" "podman-rspamd-" "$default_secrets_after"

# remove the synthetic marker from the isolated storage only (it is disposable)
echo
echo "== SUMMARY"
printf 'archive_rspamd_sha256=%s size=%s\n' "$(sha256sum "$RSPAMD_EXPORT" | awk '{print $1}')" "$(stat -c '%s' "$RSPAMD_EXPORT")"
printf 'archive_unbound_sha256=%s size=%s\n' "$(sha256sum "$UNBOUND_EXPORT" | awk '{print $1}')" "$(stat -c '%s' "$UNBOUND_EXPORT")"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
