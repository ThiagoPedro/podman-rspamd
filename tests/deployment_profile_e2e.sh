#!/usr/bin/env bash
# Isolated homologation of the default `deployment` profile.
#
# Uses ONLY disposable, isolated resources (dedicated Podman storage/runroot,
# R06 networks podman-rspamd-net 10.222.0.0/24 + internal
# podman-rspamd-redis-net 10.222.1.0/24 inside that storage, loopback ports
# 28132-28134 and a temporary state directory under ~/.cache removed by exact
# path). The default Podman storage is snapshotted before/after and must remain
# unchanged.
#
# What it validates (without lowering Bayes thresholds):
#   - deployment profile copied from config/rspamd/{base,deployment}
#   - rspamadm configtest: syntax OK and no configuration errors
#   - sanitized effective config: min_learns=200, min_tokens=11, new_schema=true,
#     greylist.enabled=False (as documented), internal DNS, redacted secrets
#   - Redis authentication, Unbound recursion/DNSSEC/RBL, HTTP controller/scan,
#     readiness, Milter, GTUBE and upstream default password q1 refusal
#   - Bayes learning works via Redis while one sample per class does not bypass
#     the deployment min_learns=200 threshold
#
# Prerequisites: rootless Podman (tested 5.4.2), Buildah, Python 3, network
# egress for the pinned Redis image/DNS/RBL, and the external Unbound OCI
# archive (unbound_1.26.3-deb13u1-r02_oci.tar). The Rspamd image is imported
# from an OCI archive when supplied (--rspamd-archive) or built in isolated
# storage from the pinned official base otherwise.
#
# Usage:
#   bash tests/deployment_profile_e2e.sh --unbound-archive PATH [--rspamd-archive PATH]
#   UNBOUND_OCI_ARCHIVE=/path/... [RSPAMD_OCI_ARCHIVE=/path/...] bash tests/deployment_profile_e2e.sh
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
RSPAMD_ARCHIVE="${RSPAMD_OCI_ARCHIVE:-}"
while (($#)); do
  case "$1" in
    --unbound-archive) [[ $# -ge 2 ]] || { echo "--unbound-archive requires a path" >&2; exit 2; }; UNBOUND_ARCHIVE="$2"; shift 2 ;;
    --rspamd-archive) [[ $# -ge 2 ]] || { echo "--rspamd-archive requires a path" >&2; exit 2; }; RSPAMD_ARCHIVE="$2"; shift 2 ;;
    *) echo "Usage: $0 --unbound-archive PATH [--rspamd-archive PATH]" >&2; exit 2 ;;
  esac
done
[[ -n "$UNBOUND_ARCHIVE" && -f "$UNBOUND_ARCHIVE" ]] || {
  echo "ERROR: homologated Unbound OCI archive required: --unbound-archive PATH (or UNBOUND_OCI_ARCHIVE)." >&2
  exit 2
}
if [[ -n "$RSPAMD_ARCHIVE" ]]; then
  [[ -f "$RSPAMD_ARCHIVE" ]] || { echo "ERROR: Rspamd OCI archive not found: $RSPAMD_ARCHIVE" >&2; exit 2; }
  RSPAMD_ARCHIVE="$(cd "$(dirname "$RSPAMD_ARCHIVE")" && pwd -P)/$(basename "$RSPAMD_ARCHIVE")"
fi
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
WORK="$(mktemp -d "${HOME}/.cache/podman-rspamd-deploy.XXXXXX")"
STATE="${WORK}/state"
mkdir -p "$STATE"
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
printf 'profile=deployment (default)\n'
printf 'rspamd_source=%s\n' "$([[ -n "$RSPAMD_ARCHIVE" ]] && echo "oci-archive import" || echo "isolated build")"

remember_cid() {
  "${P[@]}" inspect --format '{{.Id}}' "$1" 2>/dev/null >> "${WORK}/container-ids" || true
}

cleanup() {
  local cid u
  for c in "${CONTAINERS[@]}"; do
    "${P[@]}" rm -f -t 0 "$c" >/dev/null 2>&1 || true
  done
  "${P[@]}" network rm "$REDIS_NETWORK" "$NETWORK" >/dev/null 2>&1 || true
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
section "1. Locked images in isolated storage (import or isolated build)"
#----------------------------------------------------------------------------
if [[ -n "$RSPAMD_ARCHIVE" ]]; then
  import_r_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image rspamd --archive "$RSPAMD_ARCHIVE" --isolated "$WORK" 2>&1)"; import_r_rc=$?
  printf '%s\n' "$import_r_out" | tail -6 | sed 's/^/  import-rspamd: /'
  expect_eq "import locked podman-rspamd OCI archive into isolated storage" 0 "$import_r_rc"
  expect_contains "imported podman-rspamd image verifies lock identity" "(lock match)" "$import_r_out"
  [[ "$import_r_rc" -eq 0 ]] || fatal "podman-rspamd archive import failed"
else
  "${P[@]}" pull --platform linux/amd64 "$RSPAMD_BASE_IMAGE" >"${WORK}/pull-rspamd-base.log" 2>&1; pull_rc=$?
  expect_eq "pull official pinned Rspamd base image into isolated storage" 0 "$pull_rc"
  [[ "$pull_rc" -eq 0 ]] || fatal "cannot pull official Rspamd base image (network required) or pass --rspamd-archive"
  build_out="$(PODMAN_RSPAMD_PODMAN="$PC_STR" PODMAN_RSPAMD_HOME="${WORK}/build-state" bash "${PROJECT_DIR}/scripts/build-rspamd-image.sh" 2>&1)"; build_rc=$?
  printf '%s\n' "$build_out" | tail -10 | sed 's/^/  build: /'
  expect_eq "isolated build of derived podman-rspamd image verifies the lock" 0 "$build_rc"
  expect_contains "isolated build reports lock match" "(lock match)" "$build_out"
  [[ "$build_rc" -eq 0 ]] || fatal "isolated podman-rspamd build failed"
fi

import_u_out="$(bash "${PROJECT_DIR}/scripts/import-image.sh" --image unbound --archive "$UNBOUND_ARCHIVE" --isolated "$WORK" 2>&1)"; import_u_rc=$?
printf '%s\n' "$import_u_out" | tail -6 | sed 's/^/  import-unbound: /'
expect_eq "import homologated Unbound OCI archive into isolated storage" 0 "$import_u_rc"
expect_contains "Unbound import verifies lock identity" "(lock match)" "$import_u_out"
[[ "$import_u_rc" -eq 0 ]] || fatal "Unbound import failed"

"${P[@]}" pull --platform linux/amd64 "$REDIS_IMAGE" >"${WORK}/pull-redis.log" 2>&1; redis_pull_rc=$?
expect_eq "pull official pinned Redis image into isolated storage" 0 "$redis_pull_rc"
[[ "$redis_pull_rc" -eq 0 ]] || fatal "cannot pull official Redis image (network required)"

#----------------------------------------------------------------------------
section "2. Deployment profile materialization and isolated runtime"
#----------------------------------------------------------------------------
PROFILE=deployment
install -d -m 0755 "${STATE}/config/rspamd/local.d" "${STATE}/config/healthchecks" "${STATE}/secrets"
chmod 0700 "${STATE}/secrets"
install -m 0644 "${PROJECT_DIR}"/config/rspamd/base/*.inc "${PROJECT_DIR}"/config/rspamd/base/*.conf "${STATE}/config/rspamd/local.d/"
install -m 0644 "${PROJECT_DIR}"/config/rspamd/${PROFILE}/*.conf "${STATE}/config/rspamd/local.d/"
install -m 0755 "${PROJECT_DIR}"/config/healthchecks/*.sh "${PROJECT_DIR}"/config/healthchecks/*.py "${STATE}/config/healthchecks/"
cmp -s "${PROJECT_DIR}/config/rspamd/deployment/classifier-bayes.conf" "${STATE}/config/rspamd/local.d/classifier-bayes.conf"; cmp_b=$?
cmp -s "${PROJECT_DIR}/config/rspamd/deployment/greylist.conf" "${STATE}/config/rspamd/local.d/greylist.conf"; cmp_g=$?
expect_eq "runtime classifier-bayes.conf is the deployment profile file" 0 "$cmp_b"
expect_eq "runtime greylist.conf is the deployment profile file" 0 "$cmp_g"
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

"${P[@]}" run -d --name podman-rspamd-unbound --network "$NETWORK" --ip 10.222.0.2 \
  --network-alias podman-rspamd-unbound \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  -v "${STATE}/config/healthchecks/unbound.sh:/etc/podman-rspamd/unbound-healthcheck.sh:ro" \
  --health-cmd '/bin/bash /etc/podman-rspamd/unbound-healthcheck.sh' \
  --health-interval 5s --health-timeout 5s --health-retries 3 --health-start-period 3s \
  "$UNBOUND_PIN" >/dev/null
remember_cid podman-rspamd-unbound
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

wait_healthy podman-rspamd-unbound 30 || bad "unbound did not become healthy"
wait_healthy podman-rspamd-redis 30 || bad "redis did not become healthy"
wait_healthy podman-rspamd-rspamd 60 || bad "rspamd did not become healthy"
expect_eq "Unbound container running/healthy (manual healthcheck run)" "running/healthy" "$("${P[@]}" inspect --format '{{.State.Status}}/{{.State.Health.Status}}' podman-rspamd-unbound 2>/dev/null)"
expect_eq "Redis container running/healthy (manual healthcheck run)" "running/healthy" "$("${P[@]}" inspect --format '{{.State.Status}}/{{.State.Health.Status}}' podman-rspamd-redis 2>/dev/null)"
expect_eq "Rspamd container running/healthy (manual healthcheck run)" "running/healthy" "$("${P[@]}" inspect --format '{{.State.Status}}/{{.State.Health.Status}}' podman-rspamd-rspamd 2>/dev/null)"
r_out="$(readiness 2>&1)"; r_rc=$?
printf '  %s\n' "$r_out"
if [[ "$r_rc" -eq 0 && "$r_out" == READY* ]]; then ok "Rspamd readiness /ready authenticated + /ping (host probe)"; else bad "Rspamd readiness failed: $r_out"; fi

#----------------------------------------------------------------------------
section "3. Deployment configtest and sanitized effective configuration"
#----------------------------------------------------------------------------
configtest_out="$("${P[@]}" exec podman-rspamd-rspamd rspamadm configtest 2>&1)"; configtest_rc=$?
printf '%s\n' "$configtest_out" | sed 's/^/  configtest: /'
expect_eq "rspamadm configtest exit code" 0 "$configtest_rc"
expect_contains "rspamadm configtest reports syntax OK" "syntax OK" "$configtest_out"
if grep -qi 'error' <<<"$configtest_out"; then bad "rspamadm configtest output contains an error"; else ok "rspamadm configtest output contains no configuration errors"; fi
san_cfg="$(PODMAN_CMD="$PC_STR" python3 "${TESTS_DIR}/sanitized_config.py" 2>&1)"; san_rc=$?
printf '%s\n' "$san_cfg" | sed 's/^/  config: /'
expect_eq "sanitized config dump exit code" 0 "$san_rc"
expect_contains "effective options.task_timeout is 15" "options.task_timeout = 15" "$san_cfg"
expect_contains "effective DNS nameserver is internal Unbound 10.222.0.2:5335" "['10.222.0.2:5335']" "$san_cfg"
expect_contains "effective Redis backend is redis" "backend=redis" "$san_cfg"
expect_contains "deployment min_learns=200 active (not lab 1)" "min_learns=200" "$san_cfg"
expect_contains "deployment min_tokens=11 active" "min_tokens=11" "$san_cfg"
expect_contains "deployment new_schema=true active" "new_schema=True" "$san_cfg"
expect_contains "greylisting disabled per documented deployment configuration" "greylist.enabled = False" "$san_cfg"
expect_contains "effective Redis password is redacted" "redis.password = [SET, REDACTED]" "$san_cfg"
expect_contains "effective controller password is redacted" "password=[SET, REDACTED]" "$san_cfg"
expect_contains "controller secure_ip is documentation TEST-NET only (no loopback trust)" "secure_ip=192.0.2.1" "$san_cfg"
expect_not_contains "sanitized config output contains no PBKDF2 hash" '$2$' "$san_cfg"

#----------------------------------------------------------------------------
section "4. Redis authentication"
#----------------------------------------------------------------------------
getent_redis="$("${P[@]}" exec podman-rspamd-rspamd getent hosts podman-rspamd-redis 2>&1)"
expect_contains "Rspamd resolves podman-rspamd-redis to 10.222.1.2" "10.222.1.2" "$getent_redis"
rspamd_nets="$("${P[@]}" inspect podman-rspamd-rspamd --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
redis_nets="$("${P[@]}" inspect podman-rspamd-redis --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
unbound_nets="$("${P[@]}" inspect podman-rspamd-unbound --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
expect_contains "isolated Redis is attached to internal Redis network" "$REDIS_NETWORK" "$redis_nets"
expect_not_contains "isolated Redis is not attached to original network" "$NETWORK" "$redis_nets"
expect_contains "isolated Rspamd is attached to original network" "$NETWORK" "$rspamd_nets"
expect_contains "isolated Rspamd is attached to internal Redis network" "$REDIS_NETWORK" "$rspamd_nets"
expect_contains "isolated Unbound is attached to original network" "$NETWORK" "$unbound_nets"
expect_not_contains "isolated Unbound is not attached to internal Redis network" "$REDIS_NETWORK" "$unbound_nets"
probe0="$(PODMAN_CMD="$PC_STR" bash "${TESTS_DIR}/redis_probe.sh" 2>&1)"; probe0_rc=$?
printf '%s\n' "$probe0" | grep -E 'auth_ping|noauth_ping|wrongpass_ping' | sed 's/^/  redis: /'
expect_eq "Redis probe exit code" 0 "$probe0_rc"
expect_contains "authenticated Redis PING returns PONG" "auth_ping=PONG" "$probe0"
expect_contains "Redis refuses unauthenticated PING" "NOAUTH" "$probe0"
expect_contains "Redis refuses wrong password" "WRONGPASS" "$probe0"
ports_r="$("${P[@]}" port podman-rspamd-rspamd)"
expect_contains "Rspamd publishes controller on loopback 127.0.0.1:28134" "127.0.0.1:28134" "$ports_r"
expect_not_contains "Rspamd publishes no wildcard address" "0.0.0.0" "$ports_r"
expect_eq "Redis publishes no host port" "" "$("${P[@]}" port podman-rspamd-redis 2>/dev/null || true)"
expect_eq "Unbound publishes no host port" "" "$("${P[@]}" port podman-rspamd-unbound 2>/dev/null || true)"

#----------------------------------------------------------------------------
section "5. Unbound recursion, DNSSEC and RBL test points"
#----------------------------------------------------------------------------
getent_unbound="$("${P[@]}" exec podman-rspamd-rspamd getent hosts podman-rspamd-unbound 2>&1)"
expect_contains "Rspamd resolves podman-rspamd-unbound to 10.222.0.2" "10.222.0.2" "$getent_unbound"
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
rbl_rc=1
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
section "6. HTTP controller/scan, authentication, Milter and GTUBE"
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
    ready)
      expect_contains "controller /ready with upstream default password q1 refused (401)" "upstream default password q1: HTTP 401" "$out"
      ;;
    auth)
      expect_contains "controller /stat read with upstream default password q1 refused (401)" "/stat (read) with upstream default password q1: HTTP 401" "$out"
      expect_contains "controller /learnham write with upstream default password q1 refused (401)" "/learnham (write) with upstream default password q1: HTTP 401" "$out"
      expect_contains "controller /saveactions config write with upstream default password q1 refused (401)" "/saveactions (config write) with upstream default password q1: HTTP 401" "$out"
      ;;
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

#----------------------------------------------------------------------------
section "7. Deployment Bayes thresholds (no artificial reduction)"
#----------------------------------------------------------------------------
bayes_out="$(cd "${TESTS_DIR}" && python3 http_checks.py bayes-limited 2>&1)"; bayes_rc=$?
printf '%s\n' "$bayes_out" | sed 's/^/  bayes-limited: /'
expect_eq "http_checks.py bayes-limited exit code" 0 "$bayes_rc"
expect_contains "deployment learns through Redis endpoints" "HTTP 200 success=true" "$bayes_out"
expect_contains "one synthetic sample per class does not emit BAYES_SPAM under min_learns=200" "min_learns=200 threshold not reduced" "$bayes_out"
expect_contains "Bayes-limited reports no failures" "SUMMARY failures=0" "$bayes_out"
probe1="$(PODMAN_CMD="$PC_STR" bash "${TESTS_DIR}/redis_probe.sh" 2>&1)"
printf '%s\n' "$probe1" | grep -E 'has_bayes|bayes_.*token|dbsize' | sed 's/^/  redis: /'
expect_contains "Redis stores learned Bayes state after deployment learn calls" "has_bayes_spam_keys=1" "$probe1"
expect_contains "Redis stores learned ham state after deployment learn calls" "has_bayes_ham_keys=1" "$probe1"

#----------------------------------------------------------------------------
section "8. Default environment preservation and cleanup"
#----------------------------------------------------------------------------
for c in "${CONTAINERS[@]}"; do "${P[@]}" rm -f -t 0 "$c" >/dev/null 2>&1 || true; done
"${P[@]}" network rm "$REDIS_NETWORK" >/dev/null 2>&1 || true
"${P[@]}" network rm "$NETWORK" >/dev/null 2>&1 || true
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

echo
echo "== SUMMARY"
printf 'profile=deployment\n'
printf 'rspamd_source=%s\n' "$([[ -n "$RSPAMD_ARCHIVE" ]] && echo "oci-archive import" || echo "isolated build")"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
