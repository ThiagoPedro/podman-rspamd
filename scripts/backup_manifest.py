#!/usr/bin/env python3
"""Strict validation of a podman-rspamd backup directory.

Called by scripts/restore.sh BEFORE any state directory or Podman volume is
created. Validates:
  - MANIFEST.sha256 syntax, exact file coverage (no missing/extra entries),
    no duplicate names, and SHA-256 of every listed file;
  - BACKUP_INFO.txt metadata (strict key/value, duplicate/unknown keys refused);
  - R05.1 format (BACKUP_INFO covered by the manifest, explicit profile,
    volume inventory matching the profile, profile marker inside the state
    archive) OR the explicit R04.1 legacy format (BACKUP_INFO not covered by
    the manifest, no profile metadata, both legacy volume tars, no marker and
    no stateless-only configuration). Incomplete R05 backups are rejected;
  - state archive members (safe paths, regular files/directories only,
    allowed layout, required secret files non-empty, profile/config match);
  - volume archives are readable tar files and contain no absolute/.. paths.

Prints only machine-readable metadata on success:
  format=R05_1|R04.1
  legacy=0|1
  profile=deployment|lab|stateless
SHA-256 here detects accidental corruption/inconsistent metadata when the
manifest itself is trusted; it is NOT a signature or authenticity guarantee
against deliberate tampering with both backup and manifest.
"""
from __future__ import annotations

import argparse
import hashlib
import re
import sys
import tarfile
from pathlib import Path, PurePosixPath

PROFILES = ("deployment", "lab", "stateless")
STATELESS_ONLY = ("dynconf.conf", "history_redis.conf", "worker-hs_helper.inc")
STATE_TAR = "state-config-secrets.tar.gz"
MANIFEST = "MANIFEST.sha256"
BACKUP_INFO = "BACKUP_INFO.txt"
LEGACY_VOLUMES = ("podman-rspamd-rspamd-data", "podman-rspamd-redis-data")
EXPECTED_VOLUMES = {
    "deployment": LEGACY_VOLUMES,
    "lab": LEGACY_VOLUMES,
    "stateless": ("podman-rspamd-redis-data",),
}
NEW_KEYS = {
    "backup_format", "backup_utc", "project_version", "project_revision",
    "profile", "volumes", "profile_marker", "state_archive", "note",
}
LEGACY_KEYS = {"backup_utc", "project_version", "project_revision", "volumes", "note"}
MANIFEST_LINE = re.compile(r"^([0-9a-f]{64})  ([A-Za-z0-9._-]+)$")


class InvalidBackup(Exception):
    pass


def fail(msg: str) -> None:
    raise InvalidBackup(msg)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_kv(path: Path, allowed: set[str], label: str) -> dict[str, str]:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} is missing or not a regular file")
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        fail(f"{label} could not be read as UTF-8: {exc}")
    out: dict[str, str] = {}
    for line_no, line in enumerate(text.splitlines(), 1):
        if not line:
            continue
        if "=" not in line:
            fail(f"{label}:{line_no}: malformed line (missing '=')")
        key, value = line.split("=", 1)
        if not key or key in out:
            fail(f"{label}:{line_no}: empty or duplicate key '{key}'")
        if key not in allowed:
            fail(f"{label}:{line_no}: unexpected metadata key '{key}'")
        out[key] = value
    return out


def parse_manifest(path: Path) -> dict[str, str]:
    if path.is_symlink() or not path.is_file():
        fail("MANIFEST.sha256 is missing or not a regular file")
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        fail(f"MANIFEST.sha256 could not be read as UTF-8: {exc}")
    entries: dict[str, str] = {}
    for line_no, line in enumerate(text.splitlines(), 1):
        if line == "":
            fail(f"MANIFEST.sha256:{line_no}: blank line")
        m = MANIFEST_LINE.match(line)
        if not m:
            fail(f"MANIFEST.sha256:{line_no}: invalid entry syntax")
        digest, name = m.group(1), m.group(2)
        if name in entries:
            fail(f"MANIFEST.sha256:{line_no}: duplicate entry '{name}'")
        if name in (MANIFEST, BACKUP_INFO) and name == MANIFEST:
            fail("MANIFEST.sha256 must not list itself")
        entries[name] = digest
    if not entries:
        fail("MANIFEST.sha256 is empty")
    if STATE_TAR not in entries:
        fail(f"MANIFEST.sha256 does not cover {STATE_TAR}")
    return entries


def normalize_member(name: str) -> str:
    if not name or name.startswith("/") or "\\" in name:
        fail(f"unsafe archive member name: {name!r}")
    while name.startswith("./"):
        name = name[2:]
    if not name:
        fail("unsafe empty archive member name")
    parts = PurePosixPath(name).parts
    if any(part in ("", ".", "..") for part in parts):
        fail(f"unsafe archive member path: {name!r}")
    return name


def inspect_state_archive(path: Path, profile: str, legacy: bool) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{STATE_TAR} is missing or not a regular file")
    try:
        tf = tarfile.open(path, "r:gz")
    except (tarfile.TarError, OSError) as exc:
        fail(f"{STATE_TAR} is not a readable gzip tar archive: {exc}")
    marker_value = None
    has_local_d = False
    has_secrets = False
    secret_sizes: dict[str, int] = {}
    stateless_present = set()
    seen = set()
    try:
        for member in tf:
            name = normalize_member(member.name)
            if name in seen:
                fail(f"{STATE_TAR}: duplicate member {name!r}")
            seen.add(name)
            if not (member.isfile() or member.isdir()):
                fail(f"{STATE_TAR}: unsupported member type for {name!r}")
            top = name.split("/", 1)[0]
            if top not in ("config", "secrets", "INSTALL_PROFILE"):
                fail(f"{STATE_TAR}: unexpected top-level entry {name!r}")
            if name == "INSTALL_PROFILE":
                if not member.isfile():
                    fail(f"{STATE_TAR}: INSTALL_PROFILE must be a regular file")
                if member.size > 64:
                    fail(f"{STATE_TAR}: INSTALL_PROFILE is unexpectedly large")
                data = tf.extractfile(member).read().decode("utf-8", errors="strict")
                marker_value = data
            elif name == "config/rspamd/local.d":
                has_local_d = member.isdir()
            elif name.startswith("config/rspamd/local.d/") and member.isfile():
                base = name.rsplit("/", 1)[1]
                if base in STATELESS_ONLY:
                    stateless_present.add(base)
            elif name == "secrets":
                has_secrets = member.isdir()
            elif name in ("secrets/redis-password", "secrets/controller-password") and member.isfile():
                secret_sizes[name] = member.size
    except (tarfile.TarError, OSError, UnicodeDecodeError) as exc:
        fail(f"{STATE_TAR} could not be inspected: {exc}")
    finally:
        tf.close()

    if not has_local_d:
        fail(f"{STATE_TAR}: missing config/rspamd/local.d directory")
    if not has_secrets:
        fail(f"{STATE_TAR}: missing secrets directory")
    for secret in ("secrets/redis-password", "secrets/controller-password"):
        if secret_sizes.get(secret, 0) <= 0:
            fail(f"{STATE_TAR}: missing or empty credential file {secret}")
    if legacy:
        if marker_value is not None:
            fail(f"{STATE_TAR}: legacy R04.1 backup unexpectedly contains INSTALL_PROFILE")
        if stateless_present:
            fail(f"{STATE_TAR}: legacy R04.1 backup contains stateless-only config: {sorted(stateless_present)}")
    else:
        if marker_value is None:
            fail(f"{STATE_TAR}: new backup format requires INSTALL_PROFILE inside the state archive")
        try:
            marker_profile = marker_value.removesuffix("\n")
            if marker_profile.endswith("\n"):
                fail(f"{STATE_TAR}: INSTALL_PROFILE has extra trailing newlines")
        except Exception as exc:  # noqa: BLE001
            fail(f"{STATE_TAR}: invalid INSTALL_PROFILE content: {exc}")
        if marker_profile != profile:
            fail(f"{STATE_TAR}: INSTALL_PROFILE '{marker_profile}' differs from BACKUP_INFO profile '{profile}'")
        if profile == "stateless":
            missing = [f for f in STATELESS_ONLY if f not in stateless_present]
            if missing:
                fail(f"{STATE_TAR}: stateless backup is missing stateless config files: {missing}")
        elif stateless_present:
            fail(f"{STATE_TAR}: profile '{profile}' backup contains stateless-only config: {sorted(stateless_present)}")


def inspect_volume_tar(path: Path, name: str) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{name} is missing or not a regular file")
    try:
        tf = tarfile.open(path, "r:*")
    except (tarfile.TarError, OSError) as exc:
        fail(f"{name} is not a readable tar archive: {exc}")
    try:
        for member in tf:
            normalize_member(member.name)
    except (tarfile.TarError, OSError) as exc:
        fail(f"{name} could not be inspected: {exc}")
    finally:
        tf.close()


def validate(backup_dir: Path) -> tuple[str, str, bool]:
    if not backup_dir.is_dir():
        fail(f"Backup directory not found: {backup_dir}")
    actual: set[str] = set()
    for entry in backup_dir.iterdir():
        if entry.is_symlink() or not entry.is_file():
            fail(f"Unexpected non-regular entry in backup directory: {entry.name}")
        actual.add(entry.name)
    if MANIFEST not in actual:
        fail("MANIFEST.sha256 is missing")
    entries = parse_manifest(backup_dir / MANIFEST)
    if STATE_TAR not in entries:
        fail(f"MANIFEST.sha256 does not cover {STATE_TAR}")
    # For the new format (BACKUP_INFO covered by the manifest), exact coverage
    # is enforced before reading metadata. If BACKUP_INFO is not in the
    # manifest, it is allowed as an unlisted legacy-era metadata file so the
    # format can be classified below (old R05 incomplete vs R04.1 legacy).
    if BACKUP_INFO in entries:
        expected_actual = set(entries) | {MANIFEST}
    else:
        expected_actual = set(entries) | {MANIFEST, BACKUP_INFO}
    if actual != expected_actual:
        extra = sorted(actual - expected_actual)
        missing = sorted(expected_actual - actual)
        fail(f"Backup file set differs from MANIFEST.sha256 (missing={missing}, extra={extra})")
    for name, digest in entries.items():
        path = backup_dir / name
        if sha256_file(path) != digest:
            fail(f"SHA-256 mismatch for {name}")

    info_path = backup_dir / BACKUP_INFO
    if BACKUP_INFO in entries:
        # New R05.1 format: BACKUP_INFO must be covered and self-consistent.
        info = parse_kv(info_path, NEW_KEYS, BACKUP_INFO)
        if info.get("backup_format") != "R05_1":
            fail(f"BACKUP_INFO backup_format must be R05_1 when covered by the manifest (got '{info.get('backup_format', '')}')")
        required = NEW_KEYS - {"note"}
        missing_keys = sorted(required - set(info))
        if missing_keys:
            fail(f"BACKUP_INFO is missing required keys: {missing_keys}")
        profile = info["profile"]
        if profile not in PROFILES:
            fail(f"BACKUP_INFO declares unsupported profile '{profile}'")
        if info["profile_marker"] != "INSTALL_PROFILE":
            fail("BACKUP_INFO profile_marker must be INSTALL_PROFILE")
        if info["state_archive"] != STATE_TAR:
            fail("BACKUP_INFO state_archive must be state-config-secrets.tar.gz")
        declared_volumes = tuple(info["volumes"].split(" ")) if info["volumes"] else ()
        expected_volumes = EXPECTED_VOLUMES[profile]
        if declared_volumes != expected_volumes:
            fail(f"BACKUP_INFO volumes {declared_volumes} do not match profile '{profile}' expected {expected_volumes}")
        expected_entries = {BACKUP_INFO, STATE_TAR} | {f"{v}.tar" for v in expected_volumes}
        if set(entries) != expected_entries:
            extra = sorted(set(entries) - expected_entries)
            missing = sorted(expected_entries - set(entries))
            fail(f"MANIFEST.sha256 coverage for profile '{profile}' is not exact (missing={missing}, extra={extra})")
        inspect_state_archive(backup_dir / STATE_TAR, profile, legacy=False)
        for v in expected_volumes:
            inspect_volume_tar(backup_dir / f"{v}.tar", f"{v}.tar")
        return "R05_1", profile, False

    # BACKUP_INFO not covered by manifest: only the explicit R04.1 legacy
    # format is accepted, never an incomplete R05 backup.
    if BACKUP_INFO not in actual:
        fail("BACKUP_INFO.txt is missing; cannot determine a supported backup format")
    # First detect an old R05 backup explicitly (profile= present) so the error
    # is clear and it is never confused with R04.1.
    try:
        raw_lines = info_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        fail(f"BACKUP_INFO.txt could not be read: {exc}")
    if any(line.startswith("profile=") or line.startswith("backup_format=") for line in raw_lines):
        fail("BACKUP_INFO.txt declares profile/format metadata but is NOT covered by MANIFEST.sha256 (incomplete R05 backup). Refusing as non-legacy; recreate a verified backup with R05.1 or recover using the matching R05 tooling after manual verification.")
    expected_entries = {STATE_TAR, *(f"{v}.tar" for v in LEGACY_VOLUMES)}
    if set(entries) != expected_entries:
        extra = sorted(set(entries) - expected_entries)
        missing = sorted(expected_entries - set(entries))
        fail(f"Legacy R04.1 manifest coverage is not exact (missing={missing}, extra={extra})")
    expected_actual = set(entries) | {MANIFEST, BACKUP_INFO}
    if actual != expected_actual:
        extra = sorted(actual - expected_actual)
        missing = sorted(expected_actual - actual)
        fail(f"Legacy R04.1 backup file set is unexpected (missing={missing}, extra={extra})")
    info = parse_kv(info_path, LEGACY_KEYS, BACKUP_INFO)
    missing_keys = sorted(LEGACY_KEYS - set(info))
    if missing_keys:
        fail(f"Legacy R04.1 BACKUP_INFO.txt is missing required keys: {missing_keys}")
    if info["volumes"] != " ".join(LEGACY_VOLUMES):
        fail(f"Legacy R04.1 BACKUP_INFO.txt volumes unexpected: '{info['volumes']}'")
    inspect_state_archive(backup_dir / STATE_TAR, "deployment", legacy=True)
    for v in LEGACY_VOLUMES:
        inspect_volume_tar(backup_dir / f"{v}.tar", f"{v}.tar")
    return "R04.1", "deployment", True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--from", dest="backup", required=True, help="backup directory")
    args = parser.parse_args()
    try:
        fmt, profile, legacy = validate(Path(args.backup))
    except InvalidBackup as exc:
        print(f"ERROR: invalid backup: {exc}", file=sys.stderr)
        return 1
    print(f"format={fmt}")
    print(f"legacy={1 if legacy else 0}")
    print(f"profile={profile}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
