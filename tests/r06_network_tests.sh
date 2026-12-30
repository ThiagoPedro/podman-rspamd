#!/usr/bin/env bash
# R06 deterministic negative/ownership tests for the two-network lifecycle.
# Uses stubbed Podman/systemctl/ip/ss/buildah only (no real Podman storage,
# network or systemd changes). Run as a non-root user.
#
# Covers N07 fail-closed behavior:
#   - install refuses pre-existing homonymous non-internal Redis network,
#     foreign/wrong-label project network, overlapping other Podman subnet,
#     overlapping host route, list/inspect/ip failures BEFORE any mutation;
#   - start refuses divergent existing network before starting units;
#   - uninstall removes both owned networks only with identity+no-users proof,
#     refuses a network with a foreign container attached, refuses divergent
#     or un-inspectable networks without removing them, and never removes
#     foreign resources.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
[[ "$(id -u)" -ne 0 ]] || { echo "Run tests/r06_network_tests.sh as a non-root user." >&2; exit 2; }
for c in python3 sha256sum find; do command -v "$c" >/dev/null 2>&1 || { echo "missing command: $c" >&2; exit 2; }; done

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
expect_eq() { local d="$1" e="$2" a="$3"; if [[ "$a" == "$e" ]]; then ok "$d ($a)"; else bad "$d: expected '$e', got '$a'"; fi; }
expect_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then ok "$d"; else bad "$d (missing '$n')"; fi; }
expect_not_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then bad "$d (unexpected '$n')"; else ok "$d"; fi; }
expect_nonzero() { local d="$1" a="$2"; if [[ "$a" -ne 0 ]]; then ok "$d (rc=$a)"; else bad "$d: expected non-zero rc, got 0"; fi; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-r06-tests.XXXXXX")"
chmod 700 "$WORK"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null || true; rm -rf -- "$WORK"' EXIT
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

def load():
    if state_file.exists():
        return json.loads(state_file.read_text())
    return {"containers": {}, "volumes": {}, "secrets": {}, "networks": {}, "images_all": True, "fail": {}}
def save(s):
    state_file.write_text(json.dumps(s))
def positional(start=1):
    out = []; i = start
    while i < len(args):
        a = args[i]
        if a in ("--format", "-o", "--label", "-e") and i + 1 < len(args):
            i += 2; continue
        if a.startswith("-") or a.startswith("{{") or "=" in a:
            i += 1; continue
        if a == "-":
            i += 1; continue
        out.append(a); i += 1
    return out
def opt(flag):
    if flag in args:
        i = args.index(flag)
        return args[i + 1] if i + 1 < len(args) else ""
    return ""
def fmt(): return opt("--format")
s = load(); fail = s.get("fail", {}); cmd = args[0] if args else ""
if fail.get("all"):
    print("simulated podman failure", file=sys.stderr); sys.exit(125)
if cmd == "info":
    f = fmt()
    if "Rootless" in f: print("true")
    elif "CgroupManager" in f: print("systemd/memory")
    elif "GraphRoot" in f and "RunRoot" not in f: print(os.environ["STUB_GRAPHROOT"])
    elif "RunRoot" in f: print(os.environ["STUB_RUNROOT"])
    else: print("")
    sys.exit(0)
if cmd == "ps":
    for n in s.get("containers", {}): print(n)
    sys.exit(0)
if cmd == "container":
    sub = args[1] if len(args) > 1 else ""
    if sub == "exists": sys.exit(0 if positional(2)[0] in s.get("containers", {}) else 1)
    if sub == "inspect":
        c = s.get("containers", {}).get(positional(2)[0])
        if c is None: sys.exit(1)
        f = fmt()
        if "State.Status" in f: print(c.get("status", "exited"))
        elif "HostConfig.Tmpfs" in f: print(json.dumps(c.get("tmpfs", {})))
        elif "NetworkSettings.Networks" in f: print(c.get("networks", ""))
        elif "Mounts" in f: print(c.get("mounts", ""))
        else: print(c.get("id", "cid"))
        sys.exit(0)
    if sub == "rm":
        s.get("containers", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    sys.exit(0)
if cmd == "inspect":
    c = s.get("containers", {}).get(positional(1)[0])
    if c is None: sys.exit(1)
    f = fmt()
    if "State.Status" in f: print(c.get("status", "exited"))
    elif "HostConfig.Tmpfs" in f: print(json.dumps(c.get("tmpfs", {})))
    elif "NetworkSettings.Networks" in f: print(c.get("networks", ""))
    elif "Mounts" in f: print(c.get("mounts", ""))
    else: print(c.get("id", "cid"))
    sys.exit(0)
if cmd == "rm":
    for n in positional(1): s.get("containers", {}).pop(n, None)
    save(s); sys.exit(0)
if cmd == "volume":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        for n in s.get("volumes", {}): print(n)
        sys.exit(0)
    if sub == "exists": sys.exit(0 if positional(2)[0] in s.get("volumes", {}) else 1)
    if sub == "create":
        name = positional(2)[-1]
        s.setdefault("volumes", {})[name] = {"created": "2026-12-30T00:00:00Z", "labels": {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd"}}
        save(s); sys.exit(0)
    if sub == "inspect":
        name = positional(2)[0]; v = s.get("volumes", {}).get(name)
        if v is None: sys.exit(1)
        f = fmt()
        if "Mountpoint" in f: print(f"/tmp/stub-volumes/{name}")
        else: print(f"{v['created']}|{v['labels'].get('io.github.thiagopedro.podman-rspamd.project','')}")
        sys.exit(0)
    if sub == "rm":
        s.get("volumes", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    if sub == "export":
        name = positional(2)[0]; out = opt("-o")
        with tarfile.open(out, "w") as tf:
            p = Path(state_dir / (name + "-stub-marker.txt")); p.write_text("stub-volume-data\n")
            tf.add(p, arcname="stub-marker.txt"); p.unlink()
        sys.exit(0)
    if sub == "import":
        with tarfile.open(positional(2)[1], "r:*") as tf: list(tf.getmembers())
        sys.exit(0)
    sys.exit(0)
if cmd == "secret":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        for n in s.get("secrets", {}): print(n)
        sys.exit(0)
    if sub == "exists": sys.exit(0 if positional(2)[0] in s.get("secrets", {}) else 1)
    if sub == "create":
        try: sys.stdin.buffer.read()
        except Exception: pass
        vals = [a for a in positional(2) if "=" not in a]
        name = vals[-1]
        s.setdefault("secrets", {})[name] = {"id": "secret-" + name}; save(s); sys.exit(0)
    if sub == "inspect":
        sec = s.get("secrets", {}).get(positional(2)[0])
        if sec is None: sys.exit(1)
        print(sec["id"]); sys.exit(0)
    if sub == "rm":
        s.get("secrets", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    sys.exit(0)
if cmd == "network":
    sub = args[1] if len(args) > 1 else ""
    if sub == "ls":
        if fail.get("network_ls"):
            print("simulated network ls failure", file=sys.stderr); sys.exit(125)
        for n in s.get("networks", {}): print(("netid-" + n) if "-q" in args else n)
        sys.exit(0)
    if sub == "exists": sys.exit(0 if positional(2)[0] in s.get("networks", {}) else 1)
    if sub == "inspect":
        target = positional(2)[0]
        if fail.get("fail_network_inspect"):
            print("simulated network inspect failure", file=sys.stderr); sys.exit(125)
        if target.startswith("netid-"): target = target[len("netid-"):]
        n = s.get("networks", {}).get(target)
        if n is None: sys.exit(1)
        if "ID" in fmt():
            print(n.get("id", "netid-" + target)); sys.exit(0)
        default_sub = "10.222.1.0/24" if target == "podman-rspamd-redis-net" else "10.222.0.0/24"
        default_gw = "10.222.1.1" if target == "podman-rspamd-redis-net" else "10.222.0.1"
        subnets = n.get("subnets", [default_sub])
        labels = n.get("labels", {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd", "io.github.thiagopedro.podman-rspamd.revision": "R04"})
        obj = {"name": target, "driver": n.get("driver", "bridge"),
               "internal": n.get("internal", target == "podman-rspamd-redis-net"),
               "labels": labels, "ipv6_enabled": n.get("ipv6_enabled", False),
               "subnets": [{"subnet": x, "gateway": n.get("gateway", default_gw)} for x in subnets],
               "containers": n.get("containers", {})}
        print(json.dumps([obj])); sys.exit(0)
    if sub == "rm":
        s.get("networks", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    sys.exit(0)
if cmd == "image":
    if len(args) > 1 and args[1] == "exists": sys.exit(0)
    sys.exit(0)
if cmd == "run":
    print("$2$stub"); sys.exit(0)
if cmd in ("unshare", "exec"):
    sys.exit(0)
print("unsupported stub podman command: " + " ".join(args), file=sys.stderr)
sys.exit(125)
PY

cat > "$STUB_BIN/systemctl" <<'SH'
#!/usr/bin/env bash
STUB_DIR="${STUB_DIR:?}"
printf 'systemctl %s\n' "$*" >> "$STUB_DIR/calls.log"
[[ "${1:-}" == "--user" ]] && shift
cmd="${1:-}"; shift || true
case "$cmd" in
  show-environment|daemon-reload|cat) exit 0 ;;
  is-system-running) echo running; exit 0 ;;
  list-unit-files|list-units|list-jobs) exit 0 ;;
  is-active) echo inactive; exit 3 ;;
  stop|start|restart|reset-failed) exit 0 ;;
  *) exit 0 ;;
esac
SH
cat > "$STUB_BIN/ss" <<'SH'
#!/usr/bin/env bash
printf 'ss %s\n' "$*" >> "${STUB_DIR:?}/calls.log"
exit 0
SH
cat > "$STUB_BIN/buildah" <<'SH'
#!/usr/bin/env bash
echo "buildah version 1.39.3 (stub)"
SH
cat > "$STUB_BIN/ip" <<'SH'
#!/usr/bin/env bash
printf 'ip %s\n' "$*" >> "${STUB_DIR:?}/calls.log"
if [[ "${STUB_IP_FAIL:-0}" == "1" ]]; then echo "simulated ip route failure" >&2; exit 1; fi
if [[ -n "${STUB_IP_OUTPUT:-}" ]]; then printf '%s\n' "$STUB_IP_OUTPUT"; else echo '[]'; fi
exit 0
SH
chmod +x "$STUB_BIN"/*

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
make_home() { local h="$1"; rm -rf -- "$h"; mkdir -p "$h/.cache"; }
make_stub() {
  local stub="$1" json="${2:-}"
  [[ -n "$json" ]] || json='{}'
  rm -rf -- "$stub"; mkdir -p "$stub/graphroot" "$stub/runroot"
  printf '%s\n' "$json" > "$stub/podman_state.json"; : > "$stub/calls.log"
}
run_script() {
  local home="$1" stub="$2"; shift 2
  env -i PATH="$STUB_BIN:/usr/bin:/bin" HOME="$home" \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" DBUS_SESSION_BUS_ADDRESS="unix:path=${RUNTIME_DIR}/bus" \
    STUB_DIR="$stub" STUB_GRAPHROOT="$stub/graphroot" STUB_RUNROOT="$stub/runroot" \
    TMPDIR="${home}/.cache" "$@"
}
fixture_hash() { find "$1" -type f -print0 2>/dev/null | sort -z | xargs -0 -r sha256sum | sha256sum | awk '{print $1}'; }
base_state() { printf '%s\n' "$1"; }
no_mutation_calls() {
  local stub="$1"
  if grep -Eq '^(podman (image|pull|run|secret|volume create|network rm|network create)|systemctl --user daemon-reload|systemctl --user start)' "$stub/calls.log"; then
    return 1
  fi
  return 0
}

echo "== R06 network preflight/ownership tests (stubbed Podman/systemd/ip)"

# Temp project copy with image-verification no-op (image identity is covered by
# the real E2E suites); all network preflight/install logic is the real code.
PDIR="$WORK/project_stub"; cp -a "$PROJECT_DIR" "$PDIR"
printf '#!/usr/bin/env bash\nexit 0\n' > "$PDIR/scripts/ensure-image.sh"; chmod +x "$PDIR/scripts/ensure-image.sh"

# 1) install positive control with clean networks.
c="$WORK/install_ok"; make_home "$c/home"; make_stub "$c/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{},"images_all":true,"fail":{}}'
out="$(run_script "$c/home" "$c/stub" bash "$PDIR/scripts/install.sh" 2>&1)"; rc=$?
expect_eq "install clean network preflight succeeds" 0 "$rc"
expect_contains "install logs NETWORK_PREFLIGHT_OK" "NETWORK_PREFLIGHT_OK" "$out"
expect_contains "install installs new internal network Quadlet" "podman-rspamd-redis-net.network" "$out"
if [[ -f "$c/home/.config/containers/systemd/podman-rspamd-redis-net.network" && -f "$c/home/.config/containers/systemd/podman-rspamd-rspamd.container" ]]; then ok "install wrote both revised Quadlet and new network Quadlet"; else bad "install did not write expected Quadlet files"; fi
expect_eq "install records deployment marker" "deployment" "$(cat "$c/home/podman-rspamd/INSTALL_PROFILE" 2>/dev/null)"
expect_contains "install preflight inspected host routes" "ip -j -4 route show table all" "$(cat "$c/stub/calls.log")"

# 2) install refuses pre-existing homonymous non-internal Redis network.
install_neg() {
  local name="$1" state_json="$2" extra_env="$3" needle="$4"
  local d="$WORK/neg_$name"; make_home "$d/home"; make_stub "$d/stub" "$state_json"
  printf 'preserve-%s\n' "$name" > "$d/home/.cache/preserve.txt"
  local before; before="$(fixture_hash "$d/home")"
  local out rc
  out="$(run_script "$d/home" "$d/stub" env $extra_env bash "$PDIR/scripts/install.sh" 2>&1)"; rc=$?
  expect_nonzero "install refuses ${name}" "$rc"
  expect_contains "install ${name}: refusal reason" "$needle" "$out"
  expect_contains "install ${name}: explicit refusal before mutation" "no image, state, secret, Quadlet or network was modified" "$out"
  if no_mutation_calls "$d/stub"; then ok "install ${name}: no image/network/secret/state mutation call"; else bad "install ${name}: mutating call occurred"; cat "$d/stub/calls.log"; fi
  if [[ ! -e "$d/home/podman-rspamd" && ! -e "$d/home/.config/containers/systemd" ]]; then ok "install ${name}: no state/Quadlet created"; else bad "install ${name}: state/Quadlet created"; fi
  expect_eq "install ${name}: fixture preserved" "$before" "$(fixture_hash "$d/home")"
}
install_neg "redis_net_not_internal" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-redis-net":{"internal":false,"subnets":["10.222.1.0/24"]}},"fail":{}}' "" "internal=False expected True"
install_neg "redis_net_wrong_subnet" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-redis-net":{"internal":true,"subnets":["10.222.9.0/24"],"gateway":"10.222.9.1"}},"fail":{}}' "" "subnet=10.222.9.0/24 expected 10.222.1.0/24"
install_neg "foreign_project_name" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-net":{"internal":false,"labels":{"foo":"bar"}}},"fail":{}}' "" "missing/foreign project label"
install_neg "other_overlaps_redis_subnet" '{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"internal":false,"subnets":["10.222.1.0/24"],"gateway":"10.222.1.1"}},"fail":{}}' "" "subnet 10.222.1.0/24 overlaps project subnet 10.222.1.0/24"
install_neg "other_overlaps_original_supernet" '{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"internal":false,"subnets":["10.222.0.0/16"],"gateway":"10.222.0.1"}},"fail":{}}' "" "overlaps project subnet"
install_neg "network_ls_failure" '{"containers":{},"volumes":{},"secrets":{},"networks":{},"fail":{"network_ls":true}}' "" "podman network ls failed"
install_neg "network_inspect_failure" '{"containers":{},"volumes":{},"secrets":{},"networks":{"other":{"subnets":["10.99.0.0/24"]}},"fail":{"fail_network_inspect":true}}' "" "podman network inspect failed"
install_neg "host_route_overlap_redis" '{"containers":{},"volumes":{},"secrets":{},"networks":{},"fail":{}}' 'STUB_IP_OUTPUT=[{"dst":"10.222.1.0/24","dev":"eth0"}]' "host route 10.222.1.0/24 overlaps project subnet 10.222.1.0/24"
install_neg "host_route_inspect_failure" '{"containers":{},"volumes":{},"secrets":{},"networks":{},"fail":{}}' 'STUB_IP_FAIL=1' "host IPv4 route inspection failed"

# 3) start refuses divergent existing Redis network before starting any unit.
d="$WORK/start_divergent"; make_home "$d/home"; make_stub "$d/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-redis-net":{"internal":false}},"fail":{}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/start.sh" 2>&1)"; rc=$?
expect_nonzero "start refuses non-internal existing Redis network" "$rc"
expect_contains "start reports services were not started" "services were not started" "$out"
if grep -Eq '^systemctl --user (start|restart|stop)' "$d/stub/calls.log"; then bad "start called systemctl start/restart/stop despite refused preflight"; cat "$d/stub/calls.log"; else ok "start issued no systemctl start/restart/stop on refusal"; fi

# helper fixture for uninstall tests
make_uninstall_fixture() {
  local home="$1" prof="${2:-deployment}"
  rm -rf -- "$home"; mkdir -p "$home/.cache" "$home/podman-rspamd/config/rspamd/local.d" "$home/podman-rspamd/config/healthchecks" "$home/podman-rspamd/secrets" "$home/.config/containers/systemd"
  printf '%s\n' "$prof" > "$home/podman-rspamd/INSTALL_PROFILE"; chmod 600 "$home/podman-rspamd/INSTALL_PROFILE"
  printf 'synthetic-redis-cred\n' > "$home/podman-rspamd/secrets/redis-password"; printf 'synthetic-ctrl-cred\n' > "$home/podman-rspamd/secrets/controller-password"; chmod 600 "$home/podman-rspamd/secrets/"*
  cp "$PROJECT_DIR/config/rspamd/base/"*.inc "$PROJECT_DIR/config/rspamd/base/"*.conf "$home/podman-rspamd/config/rspamd/local.d/"
  cp "$PROJECT_DIR/config/rspamd/${prof}/"*.conf "$home/podman-rspamd/config/rspamd/local.d/" 2>/dev/null || true
  cp "$PROJECT_DIR/config/rspamd/${prof}/"*.inc "$home/podman-rspamd/config/rspamd/local.d/" 2>/dev/null || true
  cp "$PROJECT_DIR/quadlet/podman-rspamd-net.network" "$home/.config/containers/systemd/"
  cp "$PROJECT_DIR/quadlet/podman-rspamd-redis-net.network" "$home/.config/containers/systemd/"
  cp "$PROJECT_DIR/quadlet/podman-rspamd-redis.container" "$home/.config/containers/systemd/"
  cp "$PROJECT_DIR/quadlet/podman-rspamd-unbound.container" "$home/.config/containers/systemd/"
  if [[ "$prof" == "stateless" ]]; then
    cp "$PROJECT_DIR/quadlet/podman-rspamd-rspamd-stateless.container" "$home/.config/containers/systemd/podman-rspamd-rspamd.container"
  else
    cp "$PROJECT_DIR/quadlet/podman-rspamd-rspamd-data.volume" "$home/.config/containers/systemd/"
    cp "$PROJECT_DIR/quadlet/podman-rspamd-rspamd.container" "$home/.config/containers/systemd/"
  fi
  cp "$PROJECT_DIR/quadlet/podman-rspamd-redis-data.volume" "$home/.config/containers/systemd/"
}

# 4) uninstall normal: both owned networks removed only after identity proof.
d="$WORK/uninstall_ok"; make_uninstall_fixture "$d/home" deployment
make_stub "$d/stub" '{"containers":{},"volumes":{"podman-rspamd-rspamd-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}},"podman-rspamd-redis-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{"podman-rspamd-controller-auth":{"id":"s1"},"podman-rspamd-redis-client-auth":{"id":"s2"},"podman-rspamd-redis-server-auth":{"id":"s3"}},"networks":{"podman-rspamd-net":{"internal":false,"subnets":["10.222.0.0/24"]},"podman-rspamd-redis-net":{"internal":true,"subnets":["10.222.1.0/24"]}},"fail":{}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" 2>&1)"; rc=$?
expect_eq "uninstall normal removes both owned networks" 0 "$rc"
expect_contains "uninstall removed original network" "Removed network: podman-rspamd-net" "$out"
expect_contains "uninstall removed internal Redis network" "Removed network: podman-rspamd-redis-net" "$out"
python3 - "$d/stub/podman_state.json" <<'PY' && ok "uninstall normal left no project network/secret/container" || bad "uninstall normal left project network/secret/container"
import json, sys
s = json.load(open(sys.argv[1]))
assert not s.get("containers") and not s.get("secrets") and "podman-rspamd-net" not in s.get("networks", {}) and "podman-rspamd-redis-net" not in s.get("networks", {}), s
PY
if [[ -d "$d/home/podman-rspamd" && -d "$d/home/podman-rspamd/secrets" ]]; then ok "uninstall without purge preserved state/secrets dirs"; else bad "uninstall without purge removed state/secrets"; fi
expect_eq "uninstall without purge preserved volumes" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["volumes"])))' "$d/stub/podman_state.json")"

# 5) uninstall refuses a network with a foreign container attached.
d="$WORK/uninstall_foreign_attached"; make_uninstall_fixture "$d/home" deployment
make_stub "$d/stub" '{"containers":{"foreign-web":{"id":"cid-foreign","status":"running","networks":"podman-rspamd-redis-net "}},"volumes":{"podman-rspamd-redis-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{},"networks":{"podman-rspamd-net":{"internal":false,"subnets":["10.222.0.0/24"]},"podman-rspamd-redis-net":{"internal":true,"subnets":["10.222.1.0/24"]}},"fail":{}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" 2>&1)"; rc=$?
expect_nonzero "uninstall refuses owned-looking network with foreign container attached" "$rc"
expect_contains "uninstall names attached foreign container" "still has attached container(s): foreign-web" "$out"
if grep -Fq 'podman network rm podman-rspamd-redis-net' "$d/stub/calls.log"; then bad "uninstall removed network with foreign container attached"; else ok "uninstall did not remove network with foreign container attached"; fi
python3 - "$d/stub/podman_state.json" <<'PY' && ok "foreign container and internal network preserved" || bad "foreign container/network changed"
import json, sys
s = json.load(open(sys.argv[1]))
assert "foreign-web" in s["containers"] and "podman-rspamd-redis-net" in s["networks"] and "podman-rspamd-net" not in s["networks"], s
PY

# 6) uninstall refuses divergent foreign network by name (never removes it).
d="$WORK/uninstall_divergent"; make_uninstall_fixture "$d/home" deployment
make_stub "$d/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-net":{"internal":false,"subnets":["10.222.0.0/24"]},"podman-rspamd-redis-net":{"internal":false,"subnets":["10.222.1.0/24"]}},"fail":{}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" 2>&1)"; rc=$?
# Note: the fixture labels are expected, only internal flag diverges.
expect_nonzero "uninstall refuses divergent non-internal Redis network" "$rc"
expect_contains "uninstall reports identity/config mismatch for Redis network" "does not match project identity/config" "$out"
if grep -Fq 'podman network rm podman-rspamd-redis-net' "$d/stub/calls.log"; then bad "uninstall removed divergent foreign network"; else ok "uninstall did not remove divergent foreign network"; fi
python3 - "$d/stub/podman_state.json" <<'PY' && ok "divergent network preserved untouched" || bad "divergent network changed"
import json, sys
s = json.load(open(sys.argv[1]))
assert "podman-rspamd-redis-net" in s["networks"], s
PY

# 7) uninstall inspect/list failures: no network rm, explicit failure.
d="$WORK/uninstall_inspect_fail"; make_uninstall_fixture "$d/home" deployment
make_stub "$d/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-net":{"internal":false,"subnets":["10.222.0.0/24"]},"podman-rspamd-redis-net":{"internal":true,"subnets":["10.222.1.0/24"]}},"fail":{"fail_network_inspect":true}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" 2>&1)"; rc=$?
expect_nonzero "uninstall fails closed on network inspect error" "$rc"
expect_contains "uninstall reports inspect failure explicitly" "network inspect failed" "$out"
if grep -Eq '^podman network rm ' "$d/stub/calls.log"; then bad "uninstall invoked network rm after inspect error"; else ok "uninstall invoked no network rm after inspect error"; fi
python3 - "$d/stub/podman_state.json" <<'PY' && ok "both networks remain after inspect error" || bad "network state changed after inspect error"
import json, sys
s = json.load(open(sys.argv[1]))
assert "podman-rspamd-net" in s["networks"] and "podman-rspamd-redis-net" in s["networks"], s
PY

d="$WORK/uninstall_list_fail"; make_uninstall_fixture "$d/home" deployment
make_stub "$d/stub" '{"containers":{},"volumes":{},"secrets":{},"networks":{"podman-rspamd-net":{"internal":false,"subnets":["10.222.0.0/24"]},"podman-rspamd-redis-net":{"internal":true,"subnets":["10.222.1.0/24"]}},"fail":{"network_ls":true}}'
out="$(run_script "$d/home" "$d/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" 2>&1)"; rc=$?
expect_nonzero "uninstall fails closed on network list error" "$rc"
expect_contains "uninstall reports list failure explicitly" "network list failed" "$out"
if grep -Eq '^podman network rm ' "$d/stub/calls.log"; then bad "uninstall invoked network rm after list error"; else ok "uninstall invoked no network rm after list error"; fi

echo
echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
