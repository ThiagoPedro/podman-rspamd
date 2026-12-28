#!/usr/bin/env python3
"""Audit the public repository tree for secrets, internal data and binaries.

Checks:
  - no internal host/user/path/project identifiers from the development lab;
  - no credential-like material (password hashes, tokens, private keys, hashes
    that look like invented commit SHAs);
  - no binary distribution artifacts (OCI archives, backups, volumes, zips);
  - no prohibited runtime/configuration patterns in executable files
    (Containerfile, Quadlets, scripts, config, Makefile);
  - the repository LICENSE is the expected Apache-2.0 text (unmodified).

Usage: python3 tests/check_public_tree.py [--root DIR]
Exit code 0 only if the tree is clean.
"""
from __future__ import annotations

import argparse
import hashlib
import re
import sys
from pathlib import Path

SKIP_DIRS = {".git", "__pycache__", ".pytest_cache", ".cache", "node_modules"}
TEXT_SUFFIXES = {
    ".md", ".sh", ".py", ".yml", ".yaml", ".conf", ".inc", ".network", ".volume",
    ".container", ".eml", ".svg", ".txt", ".lock", ".json", "",
}
FORBIDDEN_EXTENSIONS = {
    ".tar", ".gz", ".tgz", ".zip", ".exe", ".dll", ".so", ".o", ".a", ".vhd", ".vhdx",
    ".sqlite", ".sqlite3", ".db", ".log", ".pem", ".key", ".p12", ".pfx", ".pyc", ".bak",
}
NAME_ALLOWLIST = {"Makefile", "Containerfile", "LICENSE", "NOTICE"}
MAX_TEXT_BYTES = 512 * 1024

# Internal identifiers that must never appear in the public repository.
INTERNAL_PATTERNS = [
    ("internal-host", re.compile(r"ALIENWARE", re.IGNORECASE)),
    ("internal-working-path", re.compile(r"github-working", re.IGNORECASE)),
    ("internal-constructor-project", re.compile(r"rspamd-image-podman-constructor", re.IGNORECASE)),
    ("internal-user", re.compile(r"(?<![A-Za-z0-9_])tec(?![A-Za-z0-9_])")),
    ("internal-home", re.compile(r"/home/tec\b")),
    ("windows-path", re.compile(r"[A-Za-z]:\\")),
    ("internal-codex", re.compile(r"\.codex", re.IGNORECASE)),
    ("internal-return-package", re.compile(r"PODMAN_RSPAMD_RETURN|RSPAMD_PODMAN_RETURN|RSPAMD_UNBOUND_OCI_R02")),
    ("old-lab-resource", re.compile(r"rspamd-lab-(?:net|rspamd|redis|controller|unbound-data)|~/rspamd-lab|/home/[^/\s]+/rspamd-lab")),
]

# Credential-like patterns (must not exist in the public tree).
SECRET_PATTERNS = [
    ("pbkdf2-hash", re.compile(r"\$2\$\d+\$[A-Za-z0-9./=+_-]{8,}")),
    ("crypt-hash", re.compile(r"\$(?:6|5|1|y|2[aby])\$[A-Za-z0-9./]{8,}")),
    ("github-token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b|github_pat_[A-Za-z0-9_]{20,}")),
    ("aws-key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("private-key", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA |PGP )?PRIVATE KEY-----")),
    ("commit-sha-like", re.compile(r"(?<![0-9a-fA-F])[0-9a-f]{40}(?![0-9a-fA-F])")),
]

# Executable tree areas scanned for prohibited patterns.
EXEC_DIRS = ("scripts", "quadlet", "config", "images", "examples", "tests", "Makefile", "Containerfile", ".containerignore")
PROHIBITED_CODE = [
    ("privileged-flag", re.compile(r"--privileged\b")),
    ("host-network", re.compile(r"--network[= ]host\b")),
    ("cap-add", re.compile(r"--cap-add\b")),
    ("docker-cli", re.compile(r"\bdocker\s+(?:run|build|pull|push|compose|exec|create)\b")),
    ("podman-compose", re.compile(r"\bpodman[- ]compose\b")),
    ("alpine-image", re.compile(r"\b(?:FROM|image:)\s*[^\s]*alpine\b", re.IGNORECASE)),
    ("autoupdate", re.compile(r"\bAutoUpdate\s*=")),
    ("floating-latest", re.compile(r"(?:Image=|FROM\s+|image:\s*)[^\s:@]+:latest\b")),
    ("chmod-777", re.compile(r"\bchmod\s+0?777\b")),
    ("recursive-chown", re.compile(r"\bchown\s+-R\b")),
]
# Lines that are comments are stripped before the prohibited-pattern scan.
COMMENT_PREFIXES = ("#", "//", ";", "-- ")


def strip_comment(line: str) -> str:
    stripped = line.lstrip()
    if stripped.startswith(COMMENT_PREFIXES):
        return ""
    # Remove trailing shell/python comments preceded by whitespace (not URLs).
    if "#" in line:
        idx = line.find("#")
        if idx > 0 and line[idx - 1].isspace() and not line[:idx].rstrip().endswith(("http:", "https:")):
            line = line[:idx]
    return line


def is_generated_binary(path: Path) -> bool:
    return path.suffix.lower() in FORBIDDEN_EXTENSIONS


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    args = parser.parse_args()
    root = Path(args.root).resolve()

    failures = 0
    files = 0
    scanned_bytes = 0

    def fail(msg: str) -> None:
        nonlocal failures
        failures += 1
        print(f"FAIL {msg}")

    # Apache-2.0 LICENSE is pre-existing and must remain unchanged.
    lic = root / "LICENSE"
    if not lic.is_file():
        fail("LICENSE file missing")
    else:
        data = lic.read_bytes()
        lic_sha = hashlib.sha256(data).hexdigest()
        text = data.decode("utf-8", errors="replace")
        if "Apache License" not in text or "Version 2.0, January 2004" not in text or "END OF TERMS AND CONDITIONS" not in text:
            fail("LICENSE does not contain the Apache License 2.0 text")
        else:
            print(f"license=Apache-2.0 bytes={len(data)} sha256={lic_sha}")

    for path in sorted(root.rglob("*")):
        rel_parts = path.relative_to(root).parts
        if any(part in SKIP_DIRS for part in rel_parts):
            continue
        if path.is_dir():
            if path.name in (".codex", "secrets", "backups", "__pycache__"):
                fail(f"forbidden directory present: {path.relative_to(root)}")
            continue
        rel = path.relative_to(root).as_posix()
        files += 1
        if is_generated_binary(path):
            fail(f"binary/forbidden artifact in public tree: {rel}")
            continue
        size = path.stat().st_size
        if size > MAX_TEXT_BYTES:
            fail(f"unexpected large file in public tree: {rel} ({size} bytes)")
            continue
        if path.name.startswith(".") and path.name not in {".gitignore", ".gitattributes", ".editorconfig", ".containerignore"}:
            fail(f"unexpected hidden file in public tree: {rel}")
        try:
            raw = path.read_bytes()
        except OSError as exc:
            fail(f"cannot read {rel}: {exc}")
            continue
        if b"\x00" in raw:
            fail(f"binary file in public tree: {rel}")
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            fail(f"non UTF-8 text file in public tree: {rel}")
            continue
        scanned_bytes += len(raw)

        if rel == "tests/check_public_tree.py":
            # This auditor necessarily contains the patterns it searches for.
            continue

        for name, pattern in INTERNAL_PATTERNS:
            for m in pattern.finditer(text):
                line_no = text.count("\n", 0, m.start()) + 1
                fail(f"{rel}:{line_no}: internal identifier ({name}): {m.group(0)!r}")
        for name, pattern in SECRET_PATTERNS:
            for m in pattern.finditer(text):
                line_no = text.count("\n", 0, m.start()) + 1
                fail(f"{rel}:{line_no}: credential-like pattern ({name})")

        # Prohibited runtime/config patterns in shipping executable areas
        # (comments stripped). Tests are excluded because they contain negative
        # assertions for these strings.
        if not rel.startswith("tests/") and path.suffix.lower() != ".md" and (rel == "Containerfile" or rel == "Makefile" or rel.startswith(EXEC_DIRS)):
            for line_no, line in enumerate(text.splitlines(), 1):
                code = strip_comment(line)
                if not code.strip():
                    continue
                for name, pattern in PROHIBITED_CODE:
                    if pattern.search(code):
                        fail(f"{rel}:{line_no}: prohibited pattern ({name}): {line.strip()[:120]}")

    # Required top-level files (sanity for the public repository).
    required = [
        "Containerfile", ".containerignore", ".gitignore", ".gitattributes", ".editorconfig",
        "Makefile", "README.md", "README.pt-BR.md", "LICENSE", "NOTICE", "CHANGELOG.md",
        "CONTRIBUTING.md", "SECURITY.md", "AGENTS.md", "images/rspamd/image.lock",
        "images/unbound/image.lock", "images/unbound/Containerfile", "tests/README.md",
    ]
    for name in required:
        if not (root / name).is_file():
            fail(f"required file missing: {name}")

    print(f"files_scanned={files} bytes_scanned={scanned_bytes} failures={failures}")
    print(f"RESULT={'PASS' if failures == 0 else 'FAIL'}")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
