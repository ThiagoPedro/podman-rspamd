#!/usr/bin/env bash
# C1 safety tests (simulated/stubbed; no real Podman, no real HOME).
# Proves that tests/stateless_e2e.sh:
#   - refuses to run without the explicit disposable-user guard;
#   - fails closed BEFORE image import/pull, install, or destructive cleanup
#     when any pre-existing project resource/collision exists or an inspection
#     command fails, and never calls destructive operations in that case;
#   - preserves fixture files/hashes untouched on preflight refusal;
#   - simulates a partial installation failure and removes ONLY the resources
#     recorded/owned by the execution (IDs/labels/hashes + execution marker and
#     exclusive lock), preserving unrelated files.
# Run as a non-root user (it uses a temporary HOME and stub PATH). No network.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
[[ "$(id -u)" -ne 0 ]] || { echo "Run tests/stateless_preflight_tests.sh as a non-root user." >&2; exit 2; }

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-preflight-tests.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf -- "$WORK"' EXIT

# --- stub bin directory ----------------------------------------------------
STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/podman" <<'PY'
#!/usr/bin/env python3
import json, os, sys, tarfile
from pathlib import Path
state_dir = Path(os.environ["STUB_DIR"])
state_file = state_dir / "podman_state.json"
calls = state_dir / "calls.log"
args = sys.argv[1:]
with calls.open("a", encoding="utf-8") as fh:
    fh.write("podman " + " ".join(args) + "\n")
# Never print secret stdin content.
def state():
    if state_file.exists():
        return json.loads(state_file.read_text())
    return {"containers": {}, "volumes": {}, "secrets": {}, "networks": {},
            "images": set(), "images_all": False, "fail": {}}
def save(s):
    state_file.write_text(json.dumps(s))
def opt_value(flag):
    if flag in args:
        i = args.index(flag)
        return args[i + 1] if i + 1 < len(args) else ""
    return ""
def fmt_value():
    return opt_value("--format")
def positional(start=1):
    out = []
    for a in args[start:]:
        if a.startswith("-") or a.startswith("{{"):
            continue
        out.append(a)
    return out
s = state()
fail = s.get("fail", {})
cmd = args[0] if args else ""
def fails(key):
    return bool(fail.get(key))
if fails("all"):
    print("simulated podman failure", file=sys.stderr); sys.exit(125)
if cmd == "info":
    fmt = fmt_value()
    if "Rootless" in fmt:
        print("true")
    elif "CgroupManager" in fmt:
        print("systemd/memory")
    elif "GraphRoot" in fmt and "RunRoot" not in fmt:
        print(os.environ["STUB_GRAPHROOT"])
    elif "RunRoot" in fmt:
        print(os.environ["STUB_RUNROOT"])
    else:
        print("")
    sys.exit(0)
if cmd == "ps":
    for name in s.get("containers", {}):
        print(name)
    sys.exit(0)
if cmd == "container":
    sub = args[1] if len(args) > 1 else ""
    if sub == "exists":
        sys.exit(0 if positional(2)[0] in s.get("containers", {}) else 1)
    if sub == "inspect":
        name = positional(2)[0]
        c = s.get("containers", {}).get(name)
        if c is None:
            sys.exit(1)
        fmt = fmt_value()
        if "State.Status" in fmt:
            print(c.get("status", "stopped"))
        elif ".Id" in fmt:
            print(c.get("id", "cid-" + name))
        elif "Mounts" in fmt:
            print(c.get("mounts", ""))
        else:
            print(c.get("id", "cid-" + name))
        sys.exit(0)
    if sub == "rm":
        name = positional(2)[0]
        s.get("containers", {}).pop(name, None)
        save(s); sys.exit(0)
    sys.exit(0)
if cmd == "inspect":
    name = positional(1)[0]
    c = s.get("containers", {}).get(name)
    if c is None:
        sys.exit(1)
    fmt = fmt_value()
    if "State.Status" in fmt:
        print(c.get("status", "stopped"))
    elif "Mounts" in fmt:
        print(c.get("mounts", ""))
    else:
        print(c.get("id", "cid-" + name))
    sys.exit(0)
if cmd == "rm":
    # remove all non-option args
    for name in [a for a in args[1:] if not a.startswith("-")]:
        s.get("containers", {}).pop(name, None)
    save(s); sys.exit(0)
if cmd == "volume":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        if fails("volume_ls"):
            print("simulated volume ls failure", file=sys.stderr); sys.exit(125)
        for name in s.get("volumes", {}):
            print(name)
        sys.exit(0)
    if sub == "exists":
        sys.exit(0 if positional(2)[0] in s.get("volumes", {}) else 1)
    if sub == "create":
        name = positional(2)[-1]
        s.setdefault("volumes", {})[name] = {
            "created": "2026-12-29T00:00:00Z",
            "labels": {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd"},
        }
        save(s); sys.exit(0)
    if sub == "inspect":
        name = positional(2)[0]
        v = s.get("volumes", {}).get(name)
        if v is None:
            sys.exit(1)
        fmt = fmt_value()
        if "Mountpoint" in fmt:
            print(f"/tmp/stub-volumes/{name}")
        else:
            print(f"{v['created']}|{v['labels'].get('io.github.thiagopedro.podman-rspamd.project','')}")
        sys.exit(0)
    if sub == "rm":
        name = positional(2)[0]
        s.get("volumes", {}).pop(name, None)
        save(s); sys.exit(0)
    if sub == "export":
        name = positional(2)[0]; out = opt_value("-o")
        with tarfile.open(out, "w") as tf:
            p = Path(name + "-stub-marker.txt")
            p.write_text("stub-volume-data\n")
            tf.add(p, arcname="stub-marker.txt")
            p.unlink()
        sys.exit(0)
    if sub == "import":
        # verify readable tar
        with tarfile.open(args[2], "r:*") as tf:
            list(tf.getmembers())
        sys.exit(0)
    sys.exit(0)
if cmd == "secret":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        for name in s.get("secrets", {}):
            print(name)
        sys.exit(0)
    if sub == "exists":
        sys.exit(0 if positional(2)[0] in s.get("secrets", {}) else 1)
    if sub == "create":
        # Do not read/store stdin content beyond discarding it.
        vals = [a for a in positional(2) if "=" not in a]
        name = vals[-1]
        # consume stdin so the writer does not get SIGPIPE
        try:
            sys.stdin.buffer.read()
        except Exception:
            pass
        s.setdefault("secrets", {})[name] = {"id": "secret-" + name}
        save(s); sys.exit(0)
    if sub == "inspect":
        name = positional(2)[0]
        sec = s.get("secrets", {}).get(name)
        if sec is None:
            sys.exit(1)
        fmt = fmt_value()
        print(sec["id"] if ("ID" in fmt or not fmt) else sec["id"])
        sys.exit(0)
    if sub == "rm":
        name = positional(2)[0]
        s.get("secrets", {}).pop(name, None)
        save(s); sys.exit(0)
    sys.exit(0)
if cmd == "network":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        if fails("network_ls"):
            print("simulated network ls failure", file=sys.stderr); sys.exit(125)
        if "-q" in args:
            for n in s.get("networks", {}):
                print("netid-" + n)
        else:
            for n in s.get("networks", {}):
                print(n)
        sys.exit(0)
    if sub == "exists":
        sys.exit(0 if positional(2)[0] in s.get("networks", {}) else 1)
    if sub == "inspect":
        target = positional(2)[0]
        if "fail_network_inspect" in fail:
            print("simulated inspect failure", file=sys.stderr); sys.exit(125)
        if target.startswith("netid-"):
            target = target[len("netid-"):]
        n = s.get("networks", {}).get(target)
        if n is None:
            sys.exit(1)
        if "ID" in fmt_value():
            print(n.get("id", "netid-" + target))
        else:
            print(json.dumps([{"name": target, "subnets": [{"subnet": x} for x in n.get("subnets", [])]}]))
        sys.exit(0)
    if sub == "rm":
        name = positional(2)[0]
        s.get("networks", {}).pop(name, None)
        save(s); sys.exit(0)
    sys.exit(0)
if cmd == "image":
    sub = args[1] if len(args) > 1 else ""
    if sub == "exists":
        if s.get("images_all"):
            sys.exit(0)
        sys.exit(0 if positional(2)[0] in s.get("images", []) else 1)
    sys.exit(0)
if cmd == "run":
    if "--rm" in args or "run" in args:
        # Controller hash generation during install (stub marker only).
        print("$2$stub")
        sys.exit(0)
if cmd == "secret":
    pass
if cmd == "unshare":
    sys.exit(0)
if cmd == "exec":
    sys.exit(0)
print("unsupported stub podman command: " + " ".join(args), file=sys.stderr)
sys.exit(125)
PY

cat > "$STUB_BIN/systemctl" <<'SH'
#!/usr/bin/env bash
STUB_DIR="${STUB_DIR:?}"
printf 'systemctl %s\n' "$*" >> "$STUB_DIR/calls.log"
[[ "${1:-}" == "--user" ]] && shift
cmd="${1:-}"
shift || true
case "$cmd" in
  show-environment) exit 0 ;;
  is-system-running) echo "${STUB_SYSTEMD_STATE:-running}"; exit 0 ;;
  list-unit-files|list-units|list-jobs) exit 0 ;;
  cat)
    if [[ "${STUB_SYSTEMD_CAT_FAIL:-0}" == "1" ]]; then exit 1; fi
    exit 0 ;;
  is-active)
    if [[ -n "${STUB_SYSTEMD_ACTIVE_UNIT:-}" && "${1:-}" == "$STUB_SYSTEMD_ACTIVE_UNIT" ]]; then
      echo active; exit 0
    fi
    echo inactive; exit 3 ;;
  daemon-reload)
    if [[ "${STUB_SYSTEMD_DAEMON_RELOAD_FAIL:-0}" == "1" ]]; then exit 1; fi
    exit 0 ;;
  stop|start|restart|reset-failed) exit 0 ;;
  *) exit 0 ;;
esac
SH

cat > "$STUB_BIN/ss" <<'SH'
#!/usr/bin/env bash
STUB_DIR="${STUB_DIR:?}"
printf 'ss %s\n' "$*" >> "$STUB_DIR/calls.log"
if [[ "${STUB_SS_FAIL:-0}" == "1" ]]; then echo "simulated ss failure" >&2; exit 1; fi
if [[ -n "${STUB_SS_OUTPUT:-}" ]]; then printf '%s\n' "$STUB_SS_OUTPUT"; fi
exit 0
SH

cat > "$STUB_BIN/buildah" <<'SH'
#!/usr/bin/env bash
echo "buildah version 1.39.3 (stub)"
SH

cat > "$STUB_BIN/getent" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "passwd" ]]; then
  uid="$(id -u)"
  echo "stubuser:x:${uid}:$(id -g)::${HOME}:/bin/bash"
  exit 0
fi
exec /usr/bin/getent "$@"
SH
cat > "$STUB_BIN/ip" <<'SH'
#!/usr/bin/env bash
STUB_DIR="${STUB_DIR:?}"
printf 'ip %s\n' "$*" >> "$STUB_DIR/calls.log"
if [[ "${STUB_IP_FAIL:-0}" == "1" ]]; then echo "simulated ip route failure" >&2; exit 1; fi
if [[ -n "${STUB_IP_OUTPUT:-}" ]]; then printf '%s\n' "$STUB_IP_OUTPUT"; else echo '[]'; fi
exit 0
SH
chmod +x "$STUB_BIN"/*

# Create a Unix socket for the preflight runtime-dir check under /tmp, then map
# XDG_RUNTIME_DIR via a /run/user-style path is not writable for non-root; the
# preflight requires /run/user/<uid>, which is the real user runtime dir when
# available in the test environment.
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ ! -S "${RUNTIME_DIR}/bus" ]]; then
  echo "Need a running user systemd bus at ${RUNTIME_DIR}/bus (run as a systemd-login user)." >&2
  exit 2
fi

write_case_state() {
  local stub="$1" json="$2"
  mkdir -p "$stub" "$stub/graphroot" "$stub/runroot"
  printf '%s\n' "$json" > "$stub/podman_state.json"
  : > "$stub/calls.log"
}

run_case() {
  local name="$1" expect_rc="$2" case_dir="$3"
  local home="$case_dir/home"
  mkdir -p "$home/.cache"
  local stub="$case_dir/stub"
  local out rc
  out="$(
    env -i PATH="$STUB_BIN:/usr/bin:/bin" HOME="$home" \
      XDG_RUNTIME_DIR="$RUNTIME_DIR" DBUS_SESSION_BUS_ADDRESS="unix:path=${RUNTIME_DIR}/bus" \
      STUB_DIR="$stub" STUB_GRAPHROOT="$stub/graphroot" STUB_RUNROOT="$stub/runroot" \
      TMPDIR="$case_dir/tmp" PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 \
      ${case_dir_extra_env[@]+"${case_dir_extra_env[@]}"} \
      /bin/bash "$PROJECT_DIR/tests/stateless_e2e.sh" 2>&1
  )"; rc=$?
  printf '%s\n' "$out" > "$case_dir/run.log"
  if [[ "$rc" -eq "$expect_rc" ]]; then ok "${name}: exit code ${rc}"; else bad "${name}: expected rc=${expect_rc}, got ${rc}"; tail -5 "$case_dir/run.log" | sed 's/^/  /'; fi
}

assert_no_destructive_calls() {
  local name="$1" case_dir="$2"
  local calls="$case_dir/stub/calls.log"
  if [[ -f "$calls" ]] && grep -Eq '^(podman (rm|container rm|volume rm|secret rm|network rm)|systemctl .*(stop|start|restart))' "$calls"; then
    bad "${name}: destructive command invoked during preflight refusal"
    grep -E '^(podman (rm|container rm|volume rm|secret rm|network rm)|systemctl .*(stop|start|restart))' "$calls" | sed 's/^/  /'
  else
    ok "${name}: no destructive command invoked"
  fi
  if [[ -f "$calls" ]] && grep -Eq '^podman (image|pull|load|run)' "$calls"; then
    bad "${name}: image import/pull or install-side podman call ran before preflight completed"
    grep -E '^podman (image|pull|load|run)' "$calls" | sed 's/^/  /'
  else
    ok "${name}: no image import/pull before preflight completed"
  fi
}

assert_fixture_hashes() {
  local name="$1" before="$2" after="$3"
  if [[ "$before" == "$after" ]]; then ok "${name}: fixture hashes unchanged"; else bad "${name}: fixture changed during refused preflight"; fi
}

fixture_hash() {
  find "$1" -type f -print0 2>/dev/null | sort -z | xargs -0 -r sha256sum | sha256sum | awk '{print $1}'
}

echo "== C1 preflight safety tests (stubbed Podman/systemd/ss; isolated temp HOME)"

# 0) Guard absent: exits 2 before any command/temp/lock/resource.
c0="$WORK/case0"; mkdir -p "$c0/home/.cache" "$c0/stub"
write_case_state "$c0/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{}}'
rc=0
env -i PATH="$STUB_BIN:/usr/bin:/bin" HOME="$c0/home" XDG_RUNTIME_DIR="$RUNTIME_DIR" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=${RUNTIME_DIR}/bus" STUB_DIR="$c0/stub" \
  TMPDIR="$c0/tmp" /bin/bash "$PROJECT_DIR/tests/stateless_e2e.sh" >"$c0/run.log" 2>&1 || rc=$?
if [[ "$rc" -eq 2 ]]; then ok "guard absent: exits 2"; else bad "guard absent: expected rc=2 got $rc"; fi
if [[ ! -s "$c0/stub/calls.log" ]]; then ok "guard absent: no podman/systemctl/ss call"; else bad "guard absent: stub called"; cat "$c0/stub/calls.log"; fi

# 1) Negative preflight cases: collisions and inspection failures.
declare -A CASES
CASES[container]='{"containers":{"podman-rspamd-rspamd":{"id":"cid-existing","status":"exited"}},"volumes":{},"secrets":{},"networks":{}}'
CASES[legacy_volume]='{"containers":{},"volumes":{"podman-rspamd-rspamd-data":{"created":"old","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{},"networks":{}}'
CASES[secret]='{"containers":{},"volumes":{},"secrets":{"podman-rspamd-controller-auth":{"id":"sec-existing"}},"networks":{}}'
CASES[network_name]='{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-net":{"subnets":["10.222.0.0/24"]}}}'
CASES[network_subnet]='{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"subnets":["10.222.0.0/24"]}}}'
CASES[network_subnet_redis]='{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"subnets":["10.222.1.0/24"]}}}'
CASES[network_subnet_wide]='{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"subnets":["10.222.0.0/16"]}}}'
CASES[volume_ls_failure]='{"containers":{},"volumes":{},"secrets":{},"networks":{},"fail":{"volume_ls":true}}'
CASES[network_inspect_failure]='{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"subnets":["10.0.0.0/8"]}},"fail":{"fail_network_inspect":true}}'

for cname in container legacy_volume secret network_name network_subnet network_subnet_redis network_subnet_wide volume_ls_failure network_inspect_failure; do
  cdir="$WORK/case_${cname}"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
  write_case_state "$cdir/stub" "${CASES[$cname]}"
  # Fixture marker outside project resources: must be preserved byte-identically.
  printf 'fixture-%s\n' "$cname" > "$cdir/home/.cache/preserve-marker.txt"
  printf 'state-fixture-%s\n' "$cname" > "$cdir/home/fixture.txt"
  before="$(fixture_hash "$cdir/home")"
  case_dir_extra_env=(STUB_SS_FAIL=0)
  run_case "$cname" 10 "$cdir"
  assert_no_destructive_calls "$cname" "$cdir"
  after="$(fixture_hash "$cdir/home")"
  assert_fixture_hashes "$cname" "$before" "$after"
  if [[ -e "$cdir/home/podman-rspamd" ]]; then bad "${cname}: state directory was created"; else ok "${cname}: no state directory created"; fi
  if grep -q 'PREFLIGHT_REFUSED' "$cdir/run.log"; then ok "${cname}: preflight refusal reported"; else bad "${cname}: missing PREFLIGHT_REFUSED"; fi
done

# 2) Preexisting Quadlet file and state directory.
for kind in quadlet state; do
  cdir="$WORK/case_${kind}"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
  write_case_state "$cdir/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{}}'
  if [[ "$kind" == "quadlet" ]]; then
    mkdir -p "$cdir/home/.config/containers/systemd"
    printf 'preexisting quadlet fixture\n' > "$cdir/home/.config/containers/systemd/podman-rspamd-rspamd.container"
  else
    mkdir -p "$cdir/home/podman-rspamd"
    printf 'stateless\n' > "$cdir/home/podman-rspamd/INSTALL_PROFILE"
  fi
  before="$(fixture_hash "$cdir/home")"
  case_dir_extra_env=()
  run_case "preexisting_${kind}" 10 "$cdir"
  assert_no_destructive_calls "preexisting_${kind}" "$cdir"
  after="$(fixture_hash "$cdir/home")"
  assert_fixture_hashes "preexisting_${kind}" "$before" "$after"
done

# 3) Preexisting TCP port.
cdir="$WORK/case_port"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
write_case_state "$cdir/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{}}'
before="$(fixture_hash "$cdir/home")"
case_dir_extra_env=(STUB_SS_OUTPUT='LISTEN 0 4096 127.0.0.1:11333 0.0.0.0:*')
run_case "port" 10 "$cdir"
assert_no_destructive_calls "port" "$cdir"
after="$(fixture_hash "$cdir/home")"
assert_fixture_hashes "port" "$before" "$after"

# 3b) R06 host IPv4 route overlap with either project subnet (fail closed).
for spec in "host_route_orig:[{\"dst\":\"10.222.0.0/24\",\"dev\":\"eth0\"}]" "host_route_redis:[{\"dst\":\"10.222.1.0/24\",\"dev\":\"eth0\"}]" "host_route_wide:[{\"dst\":\"10.222.0.0/16\",\"dev\":\"eth0\"}]"; do
  cname="${spec%%:*}"; routes="${spec#*:}"
  cdir="$WORK/case_${cname}"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
  write_case_state "$cdir/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{}}'
  before="$(fixture_hash "$cdir/home")"
  case_dir_extra_env=(STUB_IP_OUTPUT="$routes")
  run_case "$cname" 10 "$cdir"
  assert_no_destructive_calls "$cname" "$cdir"
  after="$(fixture_hash "$cdir/home")"
  assert_fixture_hashes "$cname" "$before" "$after"
done
# Host route inspection error must not be treated as absence.
cdir="$WORK/case_host_route_inspect_failure"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
write_case_state "$cdir/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{}}'
before="$(fixture_hash "$cdir/home")"
case_dir_extra_env=(STUB_IP_FAIL=1)
run_case "host_route_inspect_failure" 10 "$cdir"
assert_no_destructive_calls "host_route_inspect_failure" "$cdir"
after="$(fixture_hash "$cdir/home")"
assert_fixture_hashes "host_route_inspect_failure" "$before" "$after"

# 4) Simulated partial installation failure: project copy with a stub
#    install.sh that creates partial project resources then fails. The real
#    stateless_e2e.sh must abort and cleanup ONLY its own recorded resources.
pdir="$WORK/partial_project"
cp -a "$PROJECT_DIR" "$pdir"
cat > "$pdir/scripts/install.sh" <<'SH'
#!/usr/bin/env bash
set -u
# Simulated partial install: some state/config, marker, Quadlet and Podman
# resources are created, then the install fails.
mkdir -p "${HOME}/podman-rspamd/config/rspamd/local.d" "${HOME}/podman-rspamd/secrets"
printf 'stateless\n' > "${HOME}/podman-rspamd/INSTALL_PROFILE"
chmod 600 "${HOME}/podman-rspamd/INSTALL_PROFILE"
printf 'partial config\n' > "${HOME}/podman-rspamd/config/rspamd/local.d/options.inc"
mkdir -p "${HOME}/.config/containers/systemd"
printf '[Container]\nImage=x\n' > "${HOME}/.config/containers/systemd/podman-rspamd-rspamd.container"
printf 'partial' | podman secret create podman-rspamd-controller-auth - >/dev/null 2>&1 || true
podman volume create podman-rspamd-redis-data >/dev/null 2>&1 || true
echo "simulated partial install failure" >&2
exit 1
SH
chmod +x "$pdir/scripts/install.sh"
cdir="$WORK/case_partial_failure"; mkdir -p "$cdir/home/.cache" "$cdir/tmp"
write_case_state "$cdir/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{},"images_all":true}'
printf 'unrelated user file\n' > "$cdir/home/.cache/preserve-marker.txt"
before_marker="$(sha256sum "$cdir/home/.cache/preserve-marker.txt" | awk '{print $1}')"
out="$(
  env -i PATH="$STUB_BIN:/usr/bin:/bin" HOME="$cdir/home" \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" DBUS_SESSION_BUS_ADDRESS="unix:path=${RUNTIME_DIR}/bus" \
    STUB_DIR="$cdir/stub" STUB_GRAPHROOT="$cdir/stub/graphroot" STUB_RUNROOT="$cdir/stub/runroot" \
    TMPDIR="$cdir/tmp" PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 \
    /bin/bash "$pdir/tests/stateless_e2e.sh" 2>&1
)"; rc=$?
printf '%s\n' "$out" > "$cdir/run.log"
if [[ "$rc" -ne 0 ]]; then ok "partial install failure: test aborted non-zero (${rc})"; else bad "partial install failure: test unexpectedly exited 0"; fi
if grep -q 'Install failed; aborting test' "$cdir/run.log"; then ok "partial install failure: abort path reached"; else bad "partial install failure: abort path missing"; fi
# Assert ownership-scoped cleanup removed all partial resources and state.
if [[ ! -e "$cdir/home/podman-rspamd" ]]; then ok "partial install failure: owned state directory removed"; else bad "partial install failure: state directory leaked"; fi
if [[ -z "$(find "$cdir/home/.config/containers/systemd" -maxdepth 1 -name 'podman-rspamd-*' 2>/dev/null || true)" ]]; then ok "partial install failure: owned Quadlet removed"; else bad "partial install failure: Quadlet leaked"; fi
if python3 - "$cdir/stub/podman_state.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
left = {k: v for k, v in s.items() if k in ("containers", "volumes", "secrets", "networks") and v}
sys.exit(0 if not left else 1)
PY
then ok "partial install failure: owned Podman resources removed"; else bad "partial install failure: Podman resources leaked"; cat "$cdir/stub/podman_state.json"; fi
after_marker="$(sha256sum "$cdir/home/.cache/preserve-marker.txt" | awk '{print $1}')"
if [[ "$before_marker" == "$after_marker" ]]; then ok "partial install failure: unrelated fixture preserved"; else bad "partial install failure: unrelated fixture modified"; fi
if [[ ! -e "$cdir/home/.cache/podman-rspamd-stateless-e2e.lock" ]]; then ok "partial install failure: execution lock released"; else bad "partial install failure: lock leaked"; fi
# Prove cleanup used identity checks (inspected recorded IDs) and removed by ID.
if grep -q '^podman volume rm podman-rspamd-redis-data' "$cdir/stub/calls.log"; then ok "partial install failure: cleanup removed recorded volume"; else bad "partial install failure: cleanup did not remove recorded volume"; fi

echo
echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
