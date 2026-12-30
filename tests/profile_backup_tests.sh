#!/usr/bin/env bash
# C2/C3 safety tests (simulated/stubbed Podman/systemd; isolated temp HOME).
# Covers:
#   C2: invalid/truncated/unreadable/empty marker, absent marker in R05
#       stateless vs legitimate R04.1 legacy absence, marker/Quadlet/config
#       divergence, profile switch with active stack refused, install failure
#       rollback (marker/config/Quadlets restored, volumes untouched),
#       legacy idempotent update, profile switch with stack removed.
#   C3: new R05.1 backup metadata/marker covered by manifest; stateless and
#       deployment/lab real backup/restore (stubbed Podman storage); legacy
#       R04.1 backup compatibility; old R05 backup (BACKUP_INFO not covered)
#       refused; corrupted metadata/marker; file omitted from manifest;
#       invalid manifest; extra/missing/unexpected volume; failures happen
#       before creating state/volumes; legacy volume preserved when stateless.
# Run as a non-root user; no network, no real Podman storage.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
[[ "$(id -u)" -ne 0 ]] || { echo "Run tests/profile_backup_tests.sh as a non-root user." >&2; exit 2; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 2; }; }
for c in python3 tar sha256sum find; do require_cmd "$c"; done

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
expect_rc() { local d="$1" e="$2" a="$3"; if [[ "$a" -eq "$e" ]]; then ok "$d (rc=$a)"; else bad "$d: expected rc=$e got $a"; fi; }
expect_nonzero() { local d="$1" a="$2"; if [[ "$a" -ne 0 ]]; then ok "$d (rc=$a)"; else bad "$d: expected non-zero rc, got 0"; fi; }
expect_eq() { local d="$1" e="$2" a="$3"; if [[ "$a" == "$e" ]]; then ok "$d ($a)"; else bad "$d: expected '$e', got '$a'"; fi; }
expect_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then ok "$d"; else bad "$d (missing '$n')"; fi; }
expect_not_contains() { local d="$1" n="$2" h="$3"; if grep -Fq -- "$n" <<<"$h"; then bad "$d (unexpected '$n')"; else ok "$d"; fi; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/podman-rspamd-profile-tests.XXXXXX")"
chmod 700 "$WORK"
cleanup_work() {
  if [[ "${KEEP_WORK:-0}" == "1" ]]; then
    echo "preserved test work dir: $WORK"
  else
    chmod -R u+rwX "$WORK" 2>/dev/null || true
    rm -rf -- "$WORK"
  fi
}
trap cleanup_work EXIT
STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"

# --- stateful stub podman ---------------------------------------------------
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
    out = []
    i = start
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
def fmt():
    return opt("--format")
s = load()
fail = s.get("fail", {})
cmd = args[0] if args else ""
if fail.get("all"):
    print("simulated podman failure", file=sys.stderr); sys.exit(125)
if cmd == "info":
    f = fmt()
    if "Rootless" in f: print("true")
    elif "CgroupManager" in f: print("systemd/memory")
    elif "GraphRoot" in f and "RunRoot" not in f: print(os.environ.get("STUB_GRAPHROOT", state_dir / "graphroot"))
    elif "RunRoot" in f: print(os.environ.get("STUB_RUNROOT", state_dir / "runroot"))
    else: print("")
    sys.exit(0)
if cmd in ("ps",):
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
        elif ".Id" in f: print(c.get("id", "cid"))
        elif "HostConfig.Tmpfs" in f: print(json.dumps(c.get("tmpfs", {})))
        elif "Mounts" in f: print(c.get("mounts", ""))
        else: print(c.get("id", "cid"))
        sys.exit(0)
    if sub == "rm":
        s.get("containers", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    sys.exit(0)
if cmd in ("inspect",):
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
        s.setdefault("volumes", {})[name] = {"created": "2026-12-29T00:00:00Z",
            "labels": {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd"}}
        save(s); sys.exit(0)
    if sub == "inspect":
        name = positional(2)[0]; v = s.get("volumes", {}).get(name)
        if v is None: sys.exit(1)
        f = fmt()
        if "Mountpoint" in f:
            mp = state_dir / "mounts" / name; mp.mkdir(parents=True, exist_ok=True); print(mp)
        else:
            print(f"{v['created']}|{v['labels'].get('io.github.thiagopedro.podman-rspamd.project','')}")
        sys.exit(0)
    if sub == "rm":
        s.get("volumes", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    if sub == "export":
        name = positional(2)[0]; out = opt("-o")
        with tarfile.open(out, "w") as tf:
            marker = state_dir / f"{name}-export.txt"
            marker.write_text(f"synthetic volume {name}\n")
            tf.add(marker, arcname="marker.txt")
            marker.unlink()
        sys.exit(0)
    if sub == "import":
        with tarfile.open(positional(2)[1], "r:*") as tf:
            list(tf.getmembers())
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
        name = positional(2)[-1]
        s.setdefault("secrets", {})[name] = {"id": "secret-" + name}
        save(s); sys.exit(0)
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
        for n in s.get("networks", {}): print(("netid-" + n) if "-q" in args else n)
        sys.exit(0)
    if sub == "exists": sys.exit(0 if positional(2)[0] in s.get("networks", {}) else 1)
    if sub == "inspect":
        target = positional(2)[0]
        if target.startswith("netid-"): target = target[6:]
        n = s.get("networks", {}).get(target)
        if n is None: sys.exit(1)
        if "ID" in fmt(): print("netid-" + target)
        else:
            default_sub = "10.222.1.0/24" if target == "podman-rspamd-redis-net" else "10.222.0.0/24"
            default_gw = "10.222.1.1" if target == "podman-rspamd-redis-net" else "10.222.0.1"
            subnets = n.get("subnets", [default_sub])
            labels = n.get("labels", {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd", "io.github.thiagopedro.podman-rspamd.revision": "R04"})
            print(json.dumps([{"name": target, "driver": n.get("driver", "bridge"), "internal": n.get("internal", target == "podman-rspamd-redis-net"), "labels": labels, "ipv6_enabled": n.get("ipv6_enabled", False), "subnets": [{"subnet": x, "gateway": n.get("gateway", default_gw)} for x in subnets], "containers": n.get("containers", {})}]))
        sys.exit(0)
    if sub == "rm":
        s.get("networks", {}).pop(positional(2)[0], None); save(s); sys.exit(0)
    sys.exit(0)
if cmd == "image":
    if len(args) > 1 and args[1] == "exists":
        sys.exit(0)
    sys.exit(0)
if cmd == "run":
    print("$2$stub")
    sys.exit(0)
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
cmd="${1:-}"; shift || true
case "$cmd" in
  show-environment) exit 0 ;;
  is-system-running) echo running; exit 0 ;;
  list-unit-files|list-units|list-jobs) exit 0 ;;
  cat) [[ "${STUB_SYSTEMD_CAT_FAIL:-0}" == "1" ]] && exit 1; exit 0 ;;
  is-active)
    if [[ -n "${STUB_SYSTEMD_ACTIVE_UNIT:-}" && "${1:-}" == "$STUB_SYSTEMD_ACTIVE_UNIT" ]]; then echo active; exit 0; fi
    echo inactive; exit 3 ;;
  daemon-reload) [[ "${STUB_SYSTEMD_DAEMON_RELOAD_FAIL:-0}" == "1" ]] && exit 1; exit 0 ;;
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
echo '[]'
SH
chmod +x "$STUB_BIN"/*

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
make_home() {
  local home="$1"; rm -rf -- "$home"; mkdir -p "$home/.cache"
}
make_stub() {
  local stub="$1"
  local json="${2:-}"
  if [[ -z "$json" ]]; then json='{}'; fi
  rm -rf -- "$stub"; mkdir -p "$stub/graphroot" "$stub/runroot"
  printf '%s\n' "$json" > "$stub/podman_state.json"
  : > "$stub/calls.log"
}
stub_load_volumes() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(" ".join(sorted(s.get("volumes",{}))))' "$1/podman_state.json"; }
stub_set_volumes() {
  local stub="$1"; shift
  python3 - "$stub/podman_state.json" "$@" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p))
s["volumes"] = {n: {"created": "2026-12-29T00:00:00Z", "labels": {"io.github.thiagopedro.podman-rspamd.project": "podman-rspamd"}} for n in sys.argv[2:]}
json.dump(s, open(p, "w"))
PY
}
stub_has_destructive_calls() {
  local stub="$1"
  grep -Eq '^(podman (rm|container rm|volume rm|secret rm|network rm)|systemctl .*(stop|start|restart))' "$stub/calls.log" 2>/dev/null
}

# Materialize a fixture state directory + project Quadlets for a profile.
# make_fixture <home> <profile|marker_override> <state_layout_profile> <quadlet_profile> <write_marker:1|0>
make_fixture() {
  local home="$1" marker_profile="$2" state_profile="$3" quad_profile="$4" write_marker="$5"
  local st="$home/podman-rspamd" qd="$home/.config/containers/systemd"
  rm -rf -- "$st" "$qd"
  mkdir -p "$st/config/rspamd/local.d" "$st/secrets" "$st/config/healthchecks" "$qd"
  printf 'synthetic-redis-cred\n' > "$st/secrets/redis-password"
  printf 'synthetic-ctrl-cred\n' > "$st/secrets/controller-password"
  chmod 600 "$st/secrets/"*
  cp "$PROJECT_DIR/config/rspamd/base/"*.inc "$PROJECT_DIR/config/rspamd/base/"*.conf "$st/config/rspamd/local.d/"
  cp "$PROJECT_DIR/config/healthchecks/"* "$st/config/healthchecks/"
  if [[ "$state_profile" == "stateless" ]]; then
    cp "$PROJECT_DIR/config/rspamd/stateless/"* "$st/config/rspamd/local.d/"
  else
    cp "$PROJECT_DIR/config/rspamd/deployment/"* "$st/config/rspamd/local.d/"
  fi
  if [[ "$quad_profile" == "stateless" ]]; then
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-rspamd-stateless.container" "$qd/podman-rspamd-rspamd.container"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-net.network" "$qd/podman-rspamd-net.network"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis-net.network" "$qd/podman-rspamd-redis-net.network"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis-data.volume" "$qd/podman-rspamd-redis-data.volume"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-unbound.container" "$qd/podman-rspamd-unbound.container"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis.container" "$qd/podman-rspamd-redis.container"
  elif [[ "$quad_profile" == "legacy" ]]; then
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-rspamd.container" "$qd/podman-rspamd-rspamd.container"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-rspamd-data.volume" "$qd/podman-rspamd-rspamd-data.volume"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-net.network" "$qd/podman-rspamd-net.network"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis-net.network" "$qd/podman-rspamd-redis-net.network"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis-data.volume" "$qd/podman-rspamd-redis-data.volume"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-unbound.container" "$qd/podman-rspamd-unbound.container"
    install -m 0644 "$PROJECT_DIR/quadlet/podman-rspamd-redis.container" "$qd/podman-rspamd-redis.container"
  fi
  if [[ "$write_marker" == "1" ]]; then
    printf '%s\n' "$marker_profile" > "$st/INSTALL_PROFILE"
    chmod 600 "$st/INSTALL_PROFILE"
  fi
}
fixture_hash() { find "$1" -type f -print0 2>/dev/null | sort -z | xargs -0 -r sha256sum | sha256sum | awk '{print $1}'; }
run_script() {
  local home="$1" stub="$2"; shift 2
  env -i PATH="$STUB_BIN:/usr/bin:/bin" HOME="$home" \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" DBUS_SESSION_BUS_ADDRESS="unix:path=${RUNTIME_DIR}/bus" \
    STUB_DIR="$stub" STUB_GRAPHROOT="$stub/graphroot" STUB_RUNROOT="$stub/runroot" \
    TMPDIR="${home}/.cache" "$@"
}

echo "== C2/C3 profile, backup and restore safety tests (stubbed Podman/systemd)"
cd "$PROJECT_DIR" || exit 2

# --------------------------------------------------------------------------
# C2: invalid/truncated/empty/unreadable marker refuse before any destruction
# --------------------------------------------------------------------------
for spec in "invalid:bogus" "empty:" "truncated:stat"; do
  name="${spec%%:*}"; val="${spec#*:}"
  cdir="$WORK/c2_${name}"; make_home "$cdir/home"; make_stub "$cdir/stub"
  make_fixture "$cdir/home" "$val" stateless stateless 1
  if [[ -z "$val" ]]; then : > "$cdir/home/podman-rspamd/INSTALL_PROFILE"; fi
  stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
  before="$(fixture_hash "$cdir/home")"
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
  expect_nonzero "${name} marker: uninstall --purge refuses" "$rc"
  if stub_has_destructive_calls "$cdir/stub"; then bad "${name} marker: destructive calls occurred"; else ok "${name} marker: no destructive call"; fi
  expect_eq "${name} marker: volumes preserved" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
  expect_eq "${name} marker: state unchanged" "$before" "$(fixture_hash "$cdir/home")"
  expect_contains "${name} marker: repair guidance" "Repair guidance" "$out"
  # backup must also refuse and create no output
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$cdir/backup" 2>&1)"; rc=$?
  expect_nonzero "${name} marker: backup refuses" "$rc"
  if [[ ! -e "$cdir/backup" ]]; then ok "${name} marker: backup created no output dir"; else bad "${name} marker: backup output dir created"; fi
done

# unreadable marker (chmod 000)
cdir="$WORK/c2_unreadable"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" stateless stateless stateless 1
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
before="$(fixture_hash "$cdir/home")"
chmod 000 "$cdir/home/podman-rspamd/INSTALL_PROFILE"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
expect_nonzero "unreadable marker: uninstall refuses" "$rc"
if stub_has_destructive_calls "$cdir/stub"; then bad "unreadable marker: destructive calls"; else ok "unreadable marker: no destructive call"; fi
expect_eq "unreadable marker: volumes preserved" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
chmod 600 "$cdir/home/podman-rspamd/INSTALL_PROFILE"
expect_eq "unreadable marker: state unchanged" "$before" "$(fixture_hash "$cdir/home")"

# absent marker in R05 stateless state (stateless config + tmpfs Quadlet)
cdir="$WORK/c2_absent_r05_stateless"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" x stateless stateless 0
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
before="$(fixture_hash "$cdir/home")"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
expect_nonzero "absent marker in R05 stateless: uninstall refuses" "$rc"
if stub_has_destructive_calls "$cdir/stub"; then bad "absent R05: destructive calls"; else ok "absent R05: no destructive call"; fi
expect_eq "absent R05: volumes preserved" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
expect_eq "absent R05: state unchanged" "$before" "$(fixture_hash "$cdir/home")"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$cdir/backup" 2>&1)"; rc=$?
expect_nonzero "absent marker in R05 stateless: backup refuses" "$rc"
[[ ! -e "$cdir/backup" ]] && ok "absent R05: backup created no output" || bad "absent R05: backup output created"

# divergent marker/Quadlet/config
for spec in \
  "marker_stateless_quadlet_legacy:stateless:stateless:legacy" \
  "marker_deployment_quadlet_stateless:deployment:deployment:stateless" \
  "marker_lab_quadlet_stateless:lab:lab:stateless"; do
  name="${spec%%:*}"; rest="${spec#*:}"; marker="${rest%%:*}"; rest="${rest#*:}"; statep="${rest%%:*}"; quadp="${rest##*:}"
  cdir="$WORK/c2_${name}"; make_home "$cdir/home"; make_stub "$cdir/stub"
  make_fixture "$cdir/home" "$marker" "$statep" "$quadp" 1
  stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
  before="$(fixture_hash "$cdir/home")"
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
  expect_nonzero "${name}: uninstall refuses" "$rc"
  if stub_has_destructive_calls "$cdir/stub"; then bad "${name}: destructive calls"; else ok "${name}: no destructive call"; fi
  expect_eq "${name}: state unchanged" "$before" "$(fixture_hash "$cdir/home")"
done
# marker stateless but missing stateless config file
cdir="$WORK/c2_stateless_missing_config"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" stateless stateless stateless 1
rm -f "$cdir/home/podman-rspamd/config/rspamd/local.d/dynconf.conf"
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data
before="$(fixture_hash "$cdir/home")"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/uninstall.sh" --purge 2>&1)"; rc=$?
expect_nonzero "stateless marker missing dynconf: uninstall refuses" "$rc"
if stub_has_destructive_calls "$cdir/stub"; then bad "stateless missing config: destructive calls"; else ok "stateless missing config: no destructive call"; fi
expect_eq "stateless missing config: state unchanged" "$before" "$(fixture_hash "$cdir/home")"

# legitimate R04.1 legacy absence (no marker, legacy config/Quadlets, both volumes):
# accepted explicitly as deployment; backup records R05.1 format with profile=deployment.
cdir="$WORK/c2_legacy_r041"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" x deployment legacy 0
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$cdir/backup" 2>&1)"; rc=$?
expect_rc "legacy R04.1 absence: backup succeeds" 0 "$rc"
expect_contains "legacy R04.1 absence: detected and documented" "Legacy R04.1 install without INSTALL_PROFILE detected" "$out"
expect_contains "legacy backup: profile=deployment" "profile=deployment" "$(cat "$cdir/backup/BACKUP_INFO.txt")"
expect_contains "legacy backup: backup_format=R05_1" "backup_format=R05_1" "$(cat "$cdir/backup/BACKUP_INFO.txt")"
if grep -q 'BACKUP_INFO.txt' "$cdir/backup/MANIFEST.sha256"; then ok "legacy backup: BACKUP_INFO covered by manifest"; else bad "legacy backup: BACKUP_INFO not covered"; fi
if [[ ! -e "$cdir/home/podman-rspamd/INSTALL_PROFILE" ]]; then ok "legacy backup: live state marker not created/modified"; else bad "legacy backup: live state marker modified"; fi
if tar -tzf "$cdir/backup/state-config-secrets.tar.gz" | grep -qx 'INSTALL_PROFILE'; then ok "legacy backup archive carries resolved marker"; else bad "legacy backup archive missing marker"; fi

# --------------------------------------------------------------------------
# C2: install profile switch with active stack refused; rollback on failure
# --------------------------------------------------------------------------
# Use a temp project copy with ensure-image.sh replaced by a no-op (image
# verification is unchanged/homologated and tested separately by real suites).
pdir="$WORK/project_stub"; cp -a "$PROJECT_DIR" "$pdir"
printf '#!/usr/bin/env bash\nexit 0\n' > "$pdir/scripts/ensure-image.sh"
chmod +x "$pdir/scripts/ensure-image.sh"

# active stack switch refused before any modification
cdir="$WORK/c2_switch_active"; make_home "$cdir/home"
make_stub "$cdir/stub" '{"containers":{"podman-rspamd-rspamd":{"id":"cid-active","status":"running","mounts":"bind=/etc/rspamd/local.d ","tmpfs":{"/var/lib/rspamd":"size=67108864,mode=0750,uid=11333,gid=11333"}}},"volumes":{"podman-rspamd-redis-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{},"networks":{}}'
make_fixture "$cdir/home" stateless stateless stateless 1
before="$(fixture_hash "$cdir/home")"
out="$(run_script "$cdir/home" "$cdir/stub" env PODMAN_RSPAMD_PROFILE=deployment bash "$pdir/scripts/install.sh" 2>&1)"; rc=$?
expect_nonzero "profile switch with active stack: install refuses" "$rc"
expect_contains "profile switch active: guidance to stop/uninstall" "requires the stack stopped and its containers removed" "$out"
expect_eq "profile switch active: state unchanged" "$before" "$(fixture_hash "$cdir/home")"
if grep -Eq '^podman (rm|secret rm|volume rm|network rm)|^(systemctl|.* daemon-reload|.* stop|.* start)' "$cdir/stub/calls.log"; then bad "profile switch active: mutating call occurred"; else ok "profile switch active: no mutating call"; fi

# install failure during switch -> rollback restores marker/config/Quadlets,
# volumes untouched, no partial marker change; Podman secrets created by the
# failed run are rolled back.
cdir="$WORK/c2_install_failure_rollback"; make_home "$cdir/home"
make_stub "$cdir/stub" '{"containers":{},"volumes":{"podman-rspamd-rspamd-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{},"networks":{}}'
make_fixture "$cdir/home" stateless stateless stateless 1
before="$(fixture_hash "$cdir/home")"
out="$(run_script "$cdir/home" "$cdir/stub" env STUB_SYSTEMD_CAT_FAIL=1 PODMAN_RSPAMD_PROFILE=deployment bash "$pdir/scripts/install.sh" 2>&1)"; rc=$?
expect_nonzero "install failure rollback: install exits non-zero" "$rc"
expect_eq "install failure rollback: marker still stateless" "stateless" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
expect_eq "install failure rollback: state/config/Quadlets restored byte-identically" "$before" "$(fixture_hash "$cdir/home")"
expect_eq "install failure rollback: volume untouched" "podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
expect_eq "install failure rollback: no Podman secret left" "" "$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1])).get("secrets",{}))))' "$cdir/stub/podman_state.json")"

# profile switch with stack removed (stopped) succeeds and preserves legacy volume
cdir="$WORK/c2_switch_ok"; make_home "$cdir/home"
make_stub "$cdir/stub" '{"containers":{},"volumes":{"podman-rspamd-rspamd-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}},"podman-rspamd-redis-data":{"created":"t","labels":{"io.github.thiagopedro.podman-rspamd.project":"podman-rspamd"}}},"secrets":{},"networks":{}}'
make_fixture "$cdir/home" stateless stateless stateless 1
out="$(run_script "$cdir/home" "$cdir/stub" env PODMAN_RSPAMD_PROFILE=deployment bash "$pdir/scripts/install.sh" 2>&1)"; rc=$?
expect_rc "profile switch stopped/removed: deployment install succeeds" 0 "$rc"
expect_eq "profile switch ok: marker deployment" "deployment" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
expect_eq "profile switch ok: legacy volume preserved" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
if [[ ! -e "$cdir/home/podman-rspamd/config/rspamd/local.d/dynconf.conf" ]]; then ok "profile switch ok: stateless-only config removed"; else bad "profile switch ok: stateless config leftover"; fi
if grep -q 'tmpfs' "$cdir/home/.config/containers/systemd/podman-rspamd-rspamd.container"; then bad "profile switch ok: stateless tmpfs quadlet remains"; else ok "profile switch ok: legacy quadlet installed"; fi
# idempotent second install without env reuses deployment marker
out="$(run_script "$cdir/home" "$cdir/stub" bash "$pdir/scripts/install.sh" 2>&1)"; rc=$?
expect_rc "deployment idempotent update: exit 0" 0 "$rc"
expect_eq "deployment idempotent update: marker deployment" "deployment" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"

# legacy R04.1 no-marker install update -> writes deployment marker, preserves secrets
cdir="$WORK/c2_legacy_install"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" x deployment legacy 0
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
secrets_before="$(sha256sum "$cdir/home/podman-rspamd/secrets/"* | sha256sum | awk '{print $1}')"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$pdir/scripts/install.sh" 2>&1)"; rc=$?
expect_rc "legacy R04.1 install update: exit 0" 0 "$rc"
expect_contains "legacy R04.1 install update: detected" "Legacy R04.1 installation without INSTALL_PROFILE detected" "$out"
expect_eq "legacy R04.1 install update: marker deployment written" "deployment" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
expect_eq "legacy install update: secrets preserved" "$secrets_before" "$(sha256sum "$cdir/home/podman-rspamd/secrets/"* | sha256sum | awk '{print $1}')"
expect_eq "legacy install update: volumes untouched" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"

# --------------------------------------------------------------------------
# C3: new backup/restore format
# --------------------------------------------------------------------------
# stateless backup/restore with pre-existing legacy volume preserved
cdir="$WORK/c3_stateless"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" stateless stateless stateless 1
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$cdir/backup" 2>&1)"; rc=$?
expect_rc "new stateless backup: exit 0" 0 "$rc"
info="$(cat "$cdir/backup/BACKUP_INFO.txt")"
expect_contains "new stateless backup: format R05_1" "backup_format=R05_1" "$info"
expect_contains "new stateless backup: profile=stateless" "profile=stateless" "$info"
expect_contains "new stateless backup: volumes=redis only" "volumes=podman-rspamd-redis-data" "$info"
if grep -q 'BACKUP_INFO.txt' "$cdir/backup/MANIFEST.sha256" && grep -q 'state-config-secrets.tar.gz' "$cdir/backup/MANIFEST.sha256" && grep -q 'podman-rspamd-redis-data.tar' "$cdir/backup/MANIFEST.sha256"; then ok "new stateless backup: manifest covers metadata/state/redis"; else bad "new stateless backup: manifest incomplete"; fi
if [[ ! -e "$cdir/backup/podman-rspamd-rspamd-data.tar" ]]; then ok "new stateless backup: legacy volume not archived"; else bad "new stateless backup: legacy volume archived"; fi
if tar -tzf "$cdir/backup/state-config-secrets.tar.gz" | grep -qx 'INSTALL_PROFILE'; then ok "new stateless backup: marker inside state archive"; else bad "new stateless backup: marker missing from archive"; fi
backend=$(python3 "$PROJECT_DIR/scripts/backup_manifest.py" --from "$cdir/backup"); brc=$?
expect_rc "new stateless backup: strict validator accepts" 0 "$brc"
expect_contains "new stateless backup: validator reports format" "format=R05_1" "$backend"
# clean env for restore: remove state + Redis volume, keep legacy volume untouched
rm -rf "$cdir/home/podman-rspamd" "$cdir/home/.config/containers/systemd"
stub_set_volumes "$cdir/stub" podman-rspamd-rspamd-data
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/restore.sh" --from "$cdir/backup" 2>&1)"; rc=$?
expect_rc "new stateless restore: exit 0" 0 "$rc"
expect_eq "new stateless restore: marker restored" "stateless" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
expect_eq "new stateless restore: redis restored, legacy preserved" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
[[ -s "$cdir/home/podman-rspamd/secrets/controller-password" && -f "$cdir/home/podman-rspamd/config/rspamd/local.d/dynconf.conf" ]] \
  && ok "new stateless restore: config/secrets restored" || bad "new stateless restore: config/secrets missing"

# deployment and lab new backups/restores
for prof in deployment lab; do
  cdir="$WORK/c3_${prof}"; make_home "$cdir/home"; make_stub "$cdir/stub"
  make_fixture "$cdir/home" "$prof" "$prof" legacy 1
  stub_set_volumes "$cdir/stub" podman-rspamd-redis-data podman-rspamd-rspamd-data
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$cdir/backup" 2>&1)"; rc=$?
  expect_rc "${prof} backup: exit 0" 0 "$rc"
  expect_contains "${prof} backup: profile=${prof}" "profile=${prof}" "$(cat "$cdir/backup/BACKUP_INFO.txt")"
  expect_contains "${prof} backup: both volumes" "volumes=podman-rspamd-rspamd-data podman-rspamd-redis-data" "$(cat "$cdir/backup/BACKUP_INFO.txt")"
  rm -rf "$cdir/home/podman-rspamd" "$cdir/home/.config/containers/systemd"
  stub_set_volumes "$cdir/stub"
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/restore.sh" --from "$cdir/backup" 2>&1)"; rc=$?
  expect_rc "${prof} restore: exit 0" 0 "$rc"
  expect_eq "${prof} restore: marker ${prof}" "$prof" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
  expect_eq "${prof} restore: both volumes recreated" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
done

# Legacy R04.1 backup fixture (explicit compatibility)
cdir="$WORK/c3_legacy_fixture"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" x deployment legacy 0
mkdir -p "$cdir/legacy" "$cdir/stage"
cp -a "$cdir/home/podman-rspamd/config" "$cdir/home/podman-rspamd/secrets" "$cdir/stage/"
tar -C "$cdir/stage" -czf "$cdir/legacy/state-config-secrets.tar.gz" config secrets
for vol in podman-rspamd-rspamd-data podman-rspamd-redis-data; do
  python3 - "$cdir/legacy/${vol}.tar" "$vol" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], "w") as tf:
    p = sys.argv[1] + ".marker"
    with open(p, "w") as fh:
        fh.write("legacy\n")
    tf.add(p, arcname="legacy-marker.txt")
PY
  rm -f -- "$cdir/legacy/${vol}.tar.marker"
done
{
  printf 'backup_utc=2026-12-28T00:00:00Z\n'
  printf 'project_version=4.3.5-r04\n'
  printf 'project_revision=R04\n'
  printf 'volumes=podman-rspamd-rspamd-data podman-rspamd-redis-data\n'
  printf 'note=legacy R04.1 fixture\n'
} > "$cdir/legacy/BACKUP_INFO.txt"
( cd "$cdir/legacy" && sha256sum podman-rspamd-rspamd-data.tar podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
meta="$(python3 "$PROJECT_DIR/scripts/backup_manifest.py" --from "$cdir/legacy")"; rc=$?
expect_rc "legacy R04.1 fixture: validator accepts" 0 "$rc"
expect_contains "legacy R04.1 fixture: format R04.1" "format=R04.1" "$meta"
expect_contains "legacy R04.1 fixture: profile deployment" "profile=deployment" "$meta"
rm -rf "$cdir/home/podman-rspamd" "$cdir/home/.config/containers/systemd"
stub_set_volumes "$cdir/stub"
out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/restore.sh" --from "$cdir/legacy" 2>&1)"; rc=$?
expect_rc "legacy R04.1 restore: exit 0" 0 "$rc"
expect_contains "legacy R04.1 restore: explicit compatibility logged" "Legacy R04.1 backup format detected" "$out"
expect_eq "legacy R04.1 restore: deployment marker written" "deployment" "$(cat "$cdir/home/podman-rspamd/INSTALL_PROFILE")"
expect_eq "legacy R04.1 restore: both volumes restored" "podman-rspamd-redis-data podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"

# --------------------------------------------------------------------------
# C3 negative cases: validation fails BEFORE state/volume creation
# --------------------------------------------------------------------------
make_clean_restore_env() {
  local cdir="$1"; make_home "$cdir/home"; make_stub "$cdir/stub"
}
assert_restore_refused_clean() {
  local name="$1" backup="$2" expect_pattern="${3:-}"
  local cdir="$WORK/restoreenv_${name}"
  make_clean_restore_env "$cdir"
  stub_set_volumes "$cdir/stub" podman-rspamd-rspamd-data  # legacy volume must stay untouched
  local before_log="$cdir/stub/calls.log"
  local out rc
  out="$(run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/restore.sh" --from "$backup" 2>&1)"; rc=$?
  expect_nonzero "negative ${name}: restore refuses" "$rc"
  if [[ -n "$expect_pattern" ]]; then expect_contains "negative ${name}: reason" "$expect_pattern" "$out"; fi
  if [[ -e "$cdir/home/podman-rspamd" ]]; then bad "negative ${name}: state directory created"; else ok "negative ${name}: no state created"; fi
  expect_eq "negative ${name}: volumes unchanged (legacy only)" "podman-rspamd-rspamd-data" "$(stub_load_volumes "$cdir/stub")"
  if grep -Eq '^podman (volume (create|import|rm)|secret rm|network rm)' "$before_log"; then bad "negative ${name}: mutating podman call"; else ok "negative ${name}: no state/volume mutation"; fi
}

# Use a fresh valid stateless backup as base for mutations.
base="$WORK/c3_base_backup"
cdir="$WORK/c3_base_src"; make_home "$cdir/home"; make_stub "$cdir/stub"
make_fixture "$cdir/home" stateless stateless stateless 1
stub_set_volumes "$cdir/stub" podman-rspamd-redis-data
run_script "$cdir/home" "$cdir/stub" bash "$PROJECT_DIR/scripts/backup.sh" --output "$base" >/dev/null 2>&1

# 1) old R05 style backup: BACKUP_INFO still has profile/format lines but manifest
#    does not cover it (recompute manifest without BACKUP_INFO).
b="$WORK/neg_old_r05"; cp -a "$base" "$b"
( cd "$b" && sha256sum podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "old_r05_backup_not_legacy" "$b" "incomplete R05 backup"
# legacy BACKUP_INFO with profile added is also not legacy.
b="$WORK/neg_old_r05_profile"; cp -a "$WORK/c3_legacy_fixture/legacy" "$b"
printf 'profile=deployment\n' >> "$b/BACKUP_INFO.txt"
assert_restore_refused_clean "legacy_profile_added_refused" "$b" "incomplete R05 backup"

# 2) corrupted metadata (profile changed, manifest recomputed)
b="$WORK/neg_meta_profile"; cp -a "$base" "$b"
sed -i 's/^profile=stateless$/profile=deployment/' "$b/BACKUP_INFO.txt"
( cd "$b" && sha256sum BACKUP_INFO.txt podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "metadata_profile_mismatch" "$b" "do not match profile"

# 3) corrupted marker inside state archive (manifest recomputed)
b="$WORK/neg_meta_marker"; cp -a "$base" "$b"
ext="$WORK/neg_marker_extract"; rm -rf "$ext"; mkdir -p "$ext"
tar -C "$ext" -xzf "$b/state-config-secrets.tar.gz"
printf 'deployment\n' > "$ext/INSTALL_PROFILE"
tar -C "$ext" -czf "$b/state-config-secrets.tar.gz" config secrets INSTALL_PROFILE
( cd "$b" && sha256sum BACKUP_INFO.txt podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "marker_profile_mismatch" "$b" "differs from BACKUP_INFO profile"

# 4) checksum corruption
b="$WORK/neg_checksum"; cp -a "$base" "$b"
printf 'tamper' >> "$b/BACKUP_INFO.txt"
assert_restore_refused_clean "checksum_mismatch" "$b" "SHA-256 mismatch"

# 5) file omitted from manifest (volume tar unlisted = extra file)
b="$WORK/neg_omitted_volume"; cp -a "$base" "$b"
( cd "$b" && sha256sum BACKUP_INFO.txt state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "file_omitted_from_manifest" "$b" "differs from MANIFEST"

# 6) required file missing (manifest lists absent volume tar)
b="$WORK/neg_missing_volume"; cp -a "$base" "$b"
rm -f "$b/podman-rspamd-redis-data.tar"
assert_restore_refused_clean "required_volume_missing" "$b" "differs from MANIFEST"

# 7) unexpected extra volume in manifest + directory
b="$WORK/neg_extra_volume"; cp -a "$base" "$b"
python3 - "$b/podman-rspamd-rspamd-data.tar" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], "w") as tf:
    p = sys.argv[1] + ".m"
    with open(p, "w") as fh: fh.write("unexpected\n")
    tf.add(p, arcname="unexpected.txt")
PY
rm -f -- "$b/podman-rspamd-rspamd-data.tar.m"
( cd "$b" && sha256sum BACKUP_INFO.txt podman-rspamd-redis-data.tar podman-rspamd-rspamd-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "unexpected_volume_in_backup" "$b" "not exact"

# 8) invalid manifest (malformed line / duplicate entry)
b="$WORK/neg_manifest_syntax"; cp -a "$base" "$b"
printf 'not-a-valid-manifest-line\n' >> "$b/MANIFEST.sha256"
assert_restore_refused_clean "invalid_manifest_syntax" "$b" "invalid entry syntax"
b="$WORK/neg_manifest_duplicate"; cp -a "$base" "$b"
head -1 "$b/MANIFEST.sha256" >> "$b/MANIFEST.sha256"
assert_restore_refused_clean "invalid_manifest_duplicate" "$b" "duplicate entry"

# 9) unsupported profile value in metadata
b="$WORK/neg_bad_profile"; cp -a "$base" "$b"
sed -i 's/^profile=stateless$/profile=other/' "$b/BACKUP_INFO.txt"
( cd "$b" && sha256sum BACKUP_INFO.txt podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "unsupported_profile" "$b" "unsupported profile"

# 10) state archive with stateless-only config in deployment backup
b="$WORK/neg_profile_config_diverge"; cp -a "$base" "$b"
sed -i 's/^profile=stateless$/profile=deployment/' "$b/BACKUP_INFO.txt"
sed -i 's/^volumes=.*/volumes=podman-rspamd-rspamd-data podman-rspamd-redis-data/' "$b/BACKUP_INFO.txt"
python3 - "$b/podman-rspamd-rspamd-data.tar" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], "w") as tf:
    p = sys.argv[1] + ".m"
    with open(p, "w") as fh: fh.write("x\n")
    tf.add(p, arcname="x.txt")
PY
rm -f -- "$b/podman-rspamd-rspamd-data.tar.m"
( cd "$b" && sha256sum BACKUP_INFO.txt podman-rspamd-rspamd-data.tar podman-rspamd-redis-data.tar state-config-secrets.tar.gz > MANIFEST.sha256 )
assert_restore_refused_clean "profile_config_diverge" "$b" "differs from BACKUP_INFO profile"

echo
echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
