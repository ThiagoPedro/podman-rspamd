#!/usr/bin/env bash
# Validate the versioned Quadlet sources:
#   1. generate systemd units into a temporary directory with the Podman
#      Quadlet generator (QUADLET_UNIT_DIRS, no effect on the user manager);
#   2. assert images are digest-pinned, ports are loopback-only, secrets,
#      volumes, healthchecks and hardening options are present, and no
#      prohibited/unsafe option is generated;
#   3. run `systemd-analyze verify` on the generated units (when available).
# Nothing is installed, started or modified outside the temporary directory.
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
expect_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then ok "$desc"; else bad "$desc (missing '$needle')"; fi
}
expect_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then bad "$desc (unexpected '$needle')"; else ok "$desc"; fi
}

RSPAMD_DIGEST="$(lock_required "$PODMAN_RSPAMD_IMAGE_LOCK" PODMAN_RSPAMD_IMAGE_DIGEST)"
UNBOUND_DIGEST="$(lock_required "$UNBOUND_IMAGE_LOCK" UNBOUND_IMAGE_DIGEST)"

GENERATOR=""
for cand in /usr/lib/systemd/user-generators/podman-user-generator /usr/libexec/podman/quadlet; do
  if [[ -x "$cand" ]]; then GENERATOR="$cand"; break; fi
done
[[ -n "$GENERATOR" ]] || { echo "Quadlet generator not found (install podman >= 4.4 / systemd user generator)." >&2; exit 2; }

mkdir -p "${TMPDIR:-${HOME}/.cache}" 2>/dev/null || true
WORK="$(mktemp -d "${TMPDIR:-${HOME}/.cache}/podman-rspamd-quadlet.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "${WORK}/quadlets" "${WORK}/out" "${WORK}/stateless-quadlets" "${WORK}/stateless-out"
# Legacy/deployment+lab profile Quadlet set (rspamd-data volume + persistent container).
for f in "${QUADLET_FILES[@]}"; do
  [[ -f "${PROJECT_DIR}/quadlet/${f}" ]] && cp "${PROJECT_DIR}/quadlet/${f}" "${WORK}/quadlets/${f}"
  [[ -f "${PROJECT_DIR}/quadlet/${f}" ]] && ok "Quadlet source present: ${f}" || bad "Quadlet source missing: ${f}"
done
[[ -f "${PROJECT_DIR}/quadlet/podman-rspamd-rspamd-stateless.container" ]] \
  && ok "Quadlet source present: podman-rspamd-rspamd-stateless.container" \
  || bad "Quadlet source missing: podman-rspamd-rspamd-stateless.container"
# Stateless profile set: installed as the canonical rspamd.container name, no rspamd-data volume.
for f in podman-rspamd-net.network podman-rspamd-redis-net.network podman-rspamd-redis-data.volume podman-rspamd-unbound.container podman-rspamd-redis.container; do
  cp "${PROJECT_DIR}/quadlet/${f}" "${WORK}/stateless-quadlets/${f}"
done
cp "${PROJECT_DIR}/quadlet/podman-rspamd-rspamd-stateless.container" \
   "${WORK}/stateless-quadlets/podman-rspamd-rspamd.container"

# 1) Generate units with the real Podman Quadlet generator into temp dirs.
if [[ "$GENERATOR" == */podman-user-generator ]]; then
  QUADLET_UNIT_DIRS="${WORK}/quadlets" "$GENERATOR" "${WORK}/out" "${WORK}/out" "${WORK}/out" >"${WORK}/gen.out" 2>"${WORK}/gen.err"
else
  echo "Unsupported generator layout: ${GENERATOR}" >&2
  exit 2
fi
gen_rc=$?
if [[ "$gen_rc" -eq 0 ]]; then ok "Podman Quadlet generator exited 0 (all legacy source files parsed)"; else bad "Quadlet generator failed (rc=${gen_rc})"; sed 's/^/  gen-err: /' "${WORK}/gen.err"; fi
[[ -s "${WORK}/gen.err" ]] && { bad "Quadlet generator reported diagnostics"; sed 's/^/  gen-err: /' "${WORK}/gen.err"; } || ok "Quadlet generator produced no diagnostics"
if [[ "$GENERATOR" == */podman-user-generator ]]; then
  QUADLET_UNIT_DIRS="${WORK}/stateless-quadlets" "$GENERATOR" "${WORK}/stateless-out" "${WORK}/stateless-out" "${WORK}/stateless-out" >"${WORK}/gen-stateless.out" 2>"${WORK}/gen-stateless.err"
  sgen_rc=$?
else
  sgen_rc=1
fi
if [[ "$sgen_rc" -eq 0 ]]; then ok "Podman Quadlet generator exited 0 (all stateless source files parsed)"; else bad "Quadlet generator failed for stateless profile (rc=${sgen_rc})"; sed 's/^/  gen-err: /' "${WORK}/gen-stateless.err"; fi
[[ -s "${WORK}/gen-stateless.err" ]] && { bad "Quadlet generator reported stateless diagnostics"; sed 's/^/  gen-err: /' "${WORK}/gen-stateless.err"; } || ok "Quadlet generator produced no stateless diagnostics"

expected_services=(
  "podman-rspamd-net-network.service"
  "podman-rspamd-redis-net-network.service"
  "podman-rspamd-rspamd-data-volume.service"
  "podman-rspamd-redis-data-volume.service"
  "podman-rspamd-unbound.service"
  "podman-rspamd-redis.service"
  "podman-rspamd-rspamd.service"
)
for svc in "${expected_services[@]}"; do
  [[ -s "${WORK}/out/${svc}" ]] && ok "Generated unit: ${svc}" || bad "Missing generated unit: ${svc}"
done
for svc in podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service; do
  if [[ -L "${WORK}/out/default.target.wants/${svc}" ]]; then ok "Generated default.target.wants symlink: ${svc}"; else bad "Missing default.target.wants symlink: ${svc}"; fi
done

# 2) Inspect generated ExecStart commands.
rspamd_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-rspamd.service")"
redis_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-redis.service")"
unbound_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-unbound.service")"
net_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-net-network.service")"
redis_net_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-redis-net-network.service")"
rspamd_vol_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-rspamd-data-volume.service")"
redis_vol_exec="$(grep -m1 '^ExecStart=' "${WORK}/out/podman-rspamd-redis-data-volume.service")"
all_exec="${rspamd_exec}"$'\n'"${redis_exec}"$'\n'"${unbound_exec}"$'\n'"${net_exec}"$'\n'"${redis_net_exec}"$'\n'"${rspamd_vol_exec}"$'\n'"${redis_vol_exec}"
rspamd_unit="$(cat "${WORK}/out/podman-rspamd-rspamd.service")"
redis_unit="$(cat "${WORK}/out/podman-rspamd-redis.service")"
unbound_unit="$(cat "${WORK}/out/podman-rspamd-unbound.service")"

expect_contains "Rspamd unit uses native /usr/bin/podman run" "ExecStart=/usr/bin/podman run --name podman-rspamd-rspamd" "$rspamd_exec"
expect_contains "Rspamd unit uses the digest-pinned derived image from the lock" "localhost/podman-rspamd@${RSPAMD_DIGEST}" "$rspamd_exec"
expect_contains "Rspamd unit sets --pull never (no automatic updates)" "--pull never" "$rspamd_exec"
expect_contains "Rspamd unit attaches first to original network with static IP 10.222.0.4" "--network podman-rspamd-net:ip=10.222.0.4" "$rspamd_exec"
expect_contains "Rspamd unit attaches second to internal Redis network with static IP 10.222.1.3" "--network podman-rspamd-redis-net:ip=10.222.1.3" "$rspamd_exec"
expect_contains "Rspamd network order is original then internal Redis" "--network podman-rspamd-net:ip=10.222.0.4 --network podman-rspamd-redis-net:ip=10.222.1.3" "$rspamd_exec"
expect_not_contains "Rspamd unit has no global --ip option (multi-network)" " --ip " "$rspamd_exec"
expect_contains "Rspamd unit requires original network service" "Requires=podman-rspamd-net-network.service" "$rspamd_unit"
expect_contains "Rspamd unit requires internal Redis network service" "Requires=podman-rspamd-redis-net-network.service" "$rspamd_unit"
expect_contains "Rspamd unit publishes Milter only on 127.0.0.1:11332" "--publish 127.0.0.1:11332:11332" "$rspamd_exec"
expect_contains "Rspamd unit publishes normal worker only on 127.0.0.1:11333" "--publish 127.0.0.1:11333:11333" "$rspamd_exec"
expect_contains "Rspamd unit publishes controller only on 127.0.0.1:11334" "--publish 127.0.0.1:11334:11334" "$rspamd_exec"
expect_not_contains "Rspamd unit has no wildcard publish" "0.0.0.0" "$rspamd_exec"
expect_contains "Rspamd unit mounts named volume at /var/lib/rspamd" "-v podman-rspamd-rspamd-data:/var/lib/rspamd" "$rspamd_exec"
expect_contains "Rspamd unit mounts local.d read-only" "%h/podman-rspamd/config/rspamd/local.d:/etc/rspamd/local.d:ro" "$rspamd_exec"
expect_contains "Rspamd unit mounts liveness script read-only" "%h/podman-rspamd/config/healthchecks/rspamd-liveness.sh:/etc/podman-rspamd/rspamd-liveness.sh:ro" "$rspamd_exec"
expect_contains "Rspamd unit mounts controller auth secret" "--secret podman-rspamd-controller-auth" "$rspamd_exec"
expect_contains "Rspamd unit mounts Redis client auth secret" "--secret podman-rspamd-redis-client-auth" "$rspamd_exec"
expect_contains "Rspamd unit drops all capabilities" "--cap-drop all" "$rspamd_exec"
expect_contains "Rspamd unit sets no-new-privileges" "--security-opt=no-new-privileges" "$rspamd_exec"
expect_contains "Rspamd unit healthcheck runs liveness script" '--health-cmd "/bin/bash /etc/podman-rspamd/rspamd-liveness.sh"' "$rspamd_exec"
expect_contains "Rspamd unit healthcheck failure kills container" "--health-on-failure kill" "$rspamd_exec"

expect_contains "Redis unit uses the digest-pinned official Redis image" "${REDIS_IMAGE}" "$redis_exec"
expect_contains "Redis unit sets --pull never" "--pull never" "$redis_exec"
expect_contains "Redis unit attaches ONLY to internal Redis network with static IP 10.222.1.2" "--network podman-rspamd-redis-net:ip=10.222.1.2" "$redis_exec"
expect_not_contains "Redis unit is not attached to the original network" "--network podman-rspamd-net" "$redis_exec"
expect_contains "Redis unit keeps DNS alias podman-rspamd-redis" "--network-alias podman-rspamd-redis" "$redis_exec"
expect_not_contains "Redis unit has no global --ip option" " --ip " "$redis_exec"
expect_contains "Redis unit requires internal Redis network service" "Requires=podman-rspamd-redis-net-network.service" "$redis_unit"
expect_not_contains "Redis unit does not require the original network service" "podman-rspamd-net-network.service" "$redis_unit"
expect_contains "Redis unit mounts server auth secret" "--secret podman-rspamd-redis-server-auth" "$redis_exec"
expect_contains "Redis unit mounts named volume /data" "-v podman-rspamd-redis-data:/data" "$redis_exec"
expect_contains "Redis unit sets no-new-privileges" "--security-opt=no-new-privileges" "$redis_exec"
expect_not_contains "Redis unit publishes no port" "--publish" "$redis_exec"
expect_not_contains "Redis unit has no privileged flag" "--privileged" "$redis_exec"
expect_contains "Redis unit healthcheck runs authenticated PING script" "--health-cmd \"/bin/bash /etc/podman-rspamd/redis-healthcheck.sh\"" "$redis_exec"

expect_contains "Unbound unit uses the locked local Unbound digest" "localhost/rspamd-lab-unbound@${UNBOUND_DIGEST}" "$unbound_exec"
expect_contains "Unbound unit sets --pull never" "--pull never" "$unbound_exec"
expect_contains "Unbound unit attaches only to original network" "--network podman-rspamd-net " "$unbound_exec"
expect_not_contains "Unbound unit is not attached to internal Redis network" "podman-rspamd-redis-net" "$unbound_exec"
expect_contains "Unbound unit static IP 10.222.0.2" "--ip 10.222.0.2" "$unbound_exec"
expect_contains "Unbound unit requires original network service" "Requires=podman-rspamd-net-network.service" "$unbound_unit"
expect_not_contains "Unbound unit does not require internal Redis network service" "podman-rspamd-redis-net-network.service" "$unbound_unit"
expect_contains "Unbound unit runs with read-only rootfs" "--read-only" "$unbound_exec"
expect_contains "Unbound unit drops all capabilities" "--cap-drop all" "$unbound_exec"
expect_contains "Unbound unit sets no-new-privileges" "--security-opt=no-new-privileges" "$unbound_exec"
expect_not_contains "Unbound unit publishes no port" "--publish" "$unbound_exec"
expect_contains "Unbound unit healthcheck runs TCP 5335 script" "--health-cmd \"/bin/bash /etc/podman-rspamd/unbound-healthcheck.sh\"" "$unbound_exec"

expect_contains "Network unit creates podman-rspamd-net bridge 10.222.0.0/24" "podman network create --ignore --driver bridge --subnet 10.222.0.0/24 --gateway 10.222.0.1" "$net_exec"
expect_not_contains "Original network unit is not internal" "--internal" "$net_exec"
expect_contains "Network unit labels project/revision" "io.github.thiagopedro.podman-rspamd.revision=R04" "$net_exec"
expect_contains "Redis network unit creates internal bridge 10.222.1.0/24" "podman network create --ignore --internal --driver bridge --subnet 10.222.1.0/24 --gateway 10.222.1.1" "$redis_net_exec"
expect_contains "Redis network unit labels project" "io.github.thiagopedro.podman-rspamd.project=podman-rspamd" "$redis_net_exec"
expect_contains "Redis network unit labels revision" "io.github.thiagopedro.podman-rspamd.revision=R04" "$redis_net_exec"
expect_contains "Rspamd data volume unit creates named volume" "podman volume create" "$rspamd_vol_exec"
expect_contains "Rspamd data volume name" "podman-rspamd-rspamd-data" "$rspamd_vol_exec"
expect_contains "Redis data volume unit creates named volume" "podman volume create" "$redis_vol_exec"
expect_contains "Redis data volume name" "podman-rspamd-redis-data" "$redis_vol_exec"

# Forbidden / unsafe patterns in any generated command.
expect_not_contains "No Docker runtime in generated ExecStart" "docker " "$all_exec"
expect_not_contains "No --privileged in generated ExecStart" "--privileged" "$all_exec"
expect_not_contains "No host networking in generated ExecStart" "--network host" "$all_exec"
expect_not_contains "No host networking (=) in generated ExecStart" "--network=host" "$all_exec"
expect_not_contains "No cap-add in generated ExecStart" "--cap-add" "$all_exec"
expect_not_contains "No AutoUpdate label in generated ExecStart" "io.containers.autoupdate" "$all_exec"
expect_not_contains "No floating latest tag in generated ExecStart" ":latest" "$all_exec"
expect_not_contains "No implicit podman-user-wait-network-online dependency" "podman-user-wait-network-online" "$(cat "${WORK}/out"/podman-rspamd-*.service)"

# Every image reference in generated ExecStart lines must be pinned by digest.
while IFS= read -r ref; do
  [[ -z "$ref" ]] && continue
  if [[ "$ref" == *@sha256:* ]]; then ok "Generated image reference is digest-pinned: ${ref%% *}"; else bad "Unpinned image reference generated: ${ref}"; fi
done < <(grep -hoE '(localhost|docker\.io)/[a-z0-9._/-]+(@sha256:[0-9a-f]{64}|:[A-Za-z0-9._-]+)' <<<"$all_exec" | sort -u)

# 3) Stateless profile Quadlet assertions (ephemeral tmpfs, no rspamd-data volume).
s_expected_services=(
  "podman-rspamd-net-network.service"
  "podman-rspamd-redis-net-network.service"
  "podman-rspamd-redis-data-volume.service"
  "podman-rspamd-unbound.service"
  "podman-rspamd-redis.service"
  "podman-rspamd-rspamd.service"
)
for svc in "${s_expected_services[@]}"; do
  [[ -s "${WORK}/stateless-out/${svc}" ]] && ok "Stateless generated unit: ${svc}" || bad "Missing stateless generated unit: ${svc}"
done
if [[ -e "${WORK}/stateless-out/podman-rspamd-rspamd-data-volume.service" ]]; then
  bad "Stateless profile must not generate a rspamd-data volume unit"
else
  ok "Stateless profile generates no rspamd-data volume unit"
fi
for svc in podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service; do
  if [[ -L "${WORK}/stateless-out/default.target.wants/${svc}" ]]; then ok "Stateless default.target.wants symlink: ${svc}"; else bad "Missing stateless default.target.wants symlink: ${svc}"; fi
done
srspamd_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-rspamd.service")"
sredis_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-redis.service")"
sunbound_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-unbound.service")"
snet_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-net-network.service")"
sredis_net_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-redis-net-network.service")"
sredis_vol_exec="$(grep -m1 '^ExecStart=' "${WORK}/stateless-out/podman-rspamd-redis-data-volume.service")"
sall_exec="${srspamd_exec}"$'\n'"${sredis_exec}"$'\n'"${sunbound_exec}"$'\n'"${snet_exec}"$'\n'"${sredis_net_exec}"$'\n'"${sredis_vol_exec}"
srspamd_unit="$(cat "${WORK}/stateless-out/podman-rspamd-rspamd.service")"
sredis_unit="$(cat "${WORK}/stateless-out/podman-rspamd-redis.service")"
sunbound_unit="$(cat "${WORK}/stateless-out/podman-rspamd-unbound.service")"

expect_contains "Stateless Rspamd unit uses native /usr/bin/podman run" "ExecStart=/usr/bin/podman run --name podman-rspamd-rspamd" "$srspamd_exec"
expect_contains "Stateless Rspamd unit uses the digest-pinned derived image" "localhost/podman-rspamd@${RSPAMD_DIGEST}" "$srspamd_exec"
expect_contains "Stateless Rspamd unit sets --pull never" "--pull never" "$srspamd_exec"
expect_contains "Stateless Rspamd unit attaches first to original network with static IP 10.222.0.4" "--network podman-rspamd-net:ip=10.222.0.4" "$srspamd_exec"
expect_contains "Stateless Rspamd unit attaches second to internal Redis network with static IP 10.222.1.3" "--network podman-rspamd-redis-net:ip=10.222.1.3" "$srspamd_exec"
expect_contains "Stateless Rspamd network order is original then internal Redis" "--network podman-rspamd-net:ip=10.222.0.4 --network podman-rspamd-redis-net:ip=10.222.1.3" "$srspamd_exec"
expect_not_contains "Stateless Rspamd unit has no global --ip option" " --ip " "$srspamd_exec"
expect_contains "Stateless Rspamd unit requires original network service" "Requires=podman-rspamd-net-network.service" "$srspamd_unit"
expect_contains "Stateless Rspamd unit requires internal Redis network service" "Requires=podman-rspamd-redis-net-network.service" "$srspamd_unit"
expect_contains "Stateless Rspamd unit publishes only loopback Milter" "--publish 127.0.0.1:11332:11332" "$srspamd_exec"
expect_contains "Stateless Rspamd unit publishes only loopback normal" "--publish 127.0.0.1:11333:11333" "$srspamd_exec"
expect_contains "Stateless Rspamd unit publishes only loopback controller" "--publish 127.0.0.1:11334:11334" "$srspamd_exec"
expect_not_contains "Stateless Rspamd unit has no wildcard publish" "0.0.0.0" "$srspamd_exec"
expect_contains "Stateless Rspamd unit mounts ephemeral tmpfs at /var/lib/rspamd with chown=true" "--mount type=tmpfs,destination=/var/lib/rspamd,tmpfs-size=67108864,tmpfs-mode=0750,chown=true" "$srspamd_exec"
expect_not_contains "Stateless Rspamd unit does not mount rspamd-data named volume" "podman-rspamd-rspamd-data" "$srspamd_exec"
expect_not_contains "Stateless Rspamd unit uses no -v volume at /var/lib/rspamd" "-v podman-rspamd-rspamd-data:/var/lib/rspamd" "$srspamd_exec"
expect_contains "Stateless Rspamd unit mounts local.d read-only" "%h/podman-rspamd/config/rspamd/local.d:/etc/rspamd/local.d:ro" "$srspamd_exec"
expect_contains "Stateless Rspamd unit mounts liveness script read-only" "%h/podman-rspamd/config/healthchecks/rspamd-liveness.sh:/etc/podman-rspamd/rspamd-liveness.sh:ro" "$srspamd_exec"
expect_contains "Stateless Rspamd unit mounts controller auth secret" "--secret podman-rspamd-controller-auth" "$srspamd_exec"
expect_contains "Stateless Rspamd unit mounts Redis client auth secret" "--secret podman-rspamd-redis-client-auth" "$srspamd_exec"
expect_contains "Stateless Rspamd unit drops all capabilities" "--cap-drop all" "$srspamd_exec"
expect_contains "Stateless Rspamd unit sets no-new-privileges" "--security-opt=no-new-privileges" "$srspamd_exec"
expect_contains "Stateless Rspamd unit healthcheck runs liveness script" '--health-cmd "/bin/bash /etc/podman-rspamd/rspamd-liveness.sh"' "$srspamd_exec"
expect_contains "Stateless Rspamd unit healthcheck failure kills container" "--health-on-failure kill" "$srspamd_exec"
expect_contains "Stateless Redis unit keeps persistent named volume /data" "-v podman-rspamd-redis-data:/data" "$sredis_exec"
expect_contains "Stateless Redis unit mounts server auth secret" "--secret podman-rspamd-redis-server-auth" "$sredis_exec"
expect_contains "Stateless Redis unit attaches ONLY to internal Redis network with static IP 10.222.1.2" "--network podman-rspamd-redis-net:ip=10.222.1.2" "$sredis_exec"
expect_not_contains "Stateless Redis unit is not attached to the original network" "--network podman-rspamd-net" "$sredis_exec"
expect_contains "Stateless Redis unit requires internal Redis network service" "Requires=podman-rspamd-redis-net-network.service" "$sredis_unit"
expect_not_contains "Stateless Redis unit does not require the original network service" "podman-rspamd-net-network.service" "$sredis_unit"
expect_contains "Stateless Unbound unit stays only on original network" "--network podman-rspamd-net " "$sunbound_exec"
expect_not_contains "Stateless Unbound unit is not attached to internal Redis network" "podman-rspamd-redis-net" "$sunbound_exec"
expect_not_contains "Stateless Unbound unit does not require internal Redis network service" "podman-rspamd-redis-net-network.service" "$sunbound_unit"
expect_contains "Stateless Redis network unit creates internal bridge 10.222.1.0/24" "podman network create --ignore --internal --driver bridge --subnet 10.222.1.0/24 --gateway 10.222.1.1" "$sredis_net_exec"
expect_not_contains "Stateless Redis unit publishes no port" "--publish" "$sredis_exec"
expect_not_contains "No Docker runtime in stateless ExecStart" "docker " "$sall_exec"
expect_not_contains "No --privileged in stateless ExecStart" "--privileged" "$sall_exec"
expect_not_contains "No host networking in stateless ExecStart" "--network host" "$sall_exec"
expect_not_contains "No cap-add in stateless ExecStart" "--cap-add" "$sall_exec"
expect_not_contains "No AutoUpdate label in stateless ExecStart" "io.containers.autoupdate" "$sall_exec"
expect_not_contains "No floating latest tag in stateless ExecStart" ":latest" "$sall_exec"
expect_not_contains "No wait-network-online dependency in stateless units" "podman-user-wait-network-online" "$(cat "${WORK}/stateless-out"/podman-rspamd-*.service)"

# 3) Validate generated units with systemd-analyze when available.
if command -v systemd-analyze >/dev/null 2>&1; then
  verify_out="$(SYSTEMD_UNIT_PATH="${WORK}/out:" systemd-analyze verify --man=no "${WORK}/out"/podman-rspamd-*.service 2>&1)"; verify_rc=$?
  if [[ "$verify_rc" -eq 0 && -z "$verify_out" ]]; then
    ok "systemd-analyze verify accepts the generated units"
  else
    bad "systemd-analyze verify reported problems (rc=${verify_rc})"
    printf '%s\n' "$verify_out" | sed 's/^/  verify: /'
  fi
  sverify_out="$(SYSTEMD_UNIT_PATH="${WORK}/stateless-out:" systemd-analyze verify --man=no "${WORK}/stateless-out"/podman-rspamd-*.service 2>&1)"; sverify_rc=$?
  if [[ "$sverify_rc" -eq 0 && -z "$sverify_out" ]]; then
    ok "systemd-analyze verify accepts the generated stateless units"
  else
    bad "systemd-analyze verify reported stateless problems (rc=${sverify_rc})"
    printf '%s\n' "$sverify_out" | sed 's/^/  verify: /'
  fi
else
  bad "systemd-analyze not available for unit verification"
fi

echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
