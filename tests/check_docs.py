#!/usr/bin/env python3
"""Validate links in the public Markdown documentation.

Checks every inline link/image in Markdown files (outside fenced code blocks):
  - relative links resolve to an existing file in the repository;
  - relative Markdown links with #anchors point to an existing heading;
  - external http(s) links are well-formed, and with --online are fetched to
    confirm they answer (HTTP < 400, or 403 for sites that block bots).

Usage: python3 tests/check_docs.py [--root DIR] [--online]
Exit code 0 only if every checked link passes.
"""
from __future__ import annotations

import argparse
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import unquote, urlsplit

LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
INLINE_CODE_RE = re.compile(r"`[^`]*`")
FENCE_RE = re.compile(r"^\s*(```|~~~)")


def github_slug(text: str) -> str:
    text = text.strip().lower()
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"[^\w\- ]", "", text, flags=re.UNICODE)
    return text.replace(" ", "-")


def markdown_files(root: Path) -> list[Path]:
    files = []
    for path in sorted(root.rglob("*.md")):
        rel = path.relative_to(root)
        if any(part in (".git", "__pycache__", "node_modules", ".cache") for part in rel.parts):
            continue
        files.append(path)
    return files


def strip_fences(text: str) -> str:
    out = []
    in_fence = False
    for line in text.splitlines():
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if not in_fence:
            out.append(line)
    return "\n".join(out)


def collect_anchors(path: Path) -> set[str]:
    anchors = set()
    for line in strip_fences(path.read_text(encoding="utf-8", errors="replace")).splitlines():
        m = HEADING_RE.match(line)
        if m:
            anchors.add(github_slug(m.group(2)))
    return anchors


def check_external(url: str, timeout: float = 20.0) -> tuple[bool, str]:
    last = ""
    for attempt in range(3):
        req = urllib.request.Request(
            url,
            method="GET",
            headers={"User-Agent": "podman-rspamd-link-check/1.0 (+documentation validation)"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status < 400, f"HTTP {resp.status}"
        except urllib.error.HTTPError as exc:
            # Some sites reject automated clients but are reachable in a browser.
            if exc.code == 403:
                return True, "HTTP 403 (bot-protected; reachable)"
            last = f"HTTP {exc.code}"
            if exc.code in (429, 500, 502, 503, 504):
                time.sleep(2 * (attempt + 1))
                continue
            return False, last
        except Exception as exc:  # noqa: BLE001
            last = f"{type(exc).__name__}: {exc}"
            time.sleep(2 * (attempt + 1))
    return False, last


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--online", action="store_true", help="also fetch external http(s) links")
    args = parser.parse_args()
    root = Path(args.root).resolve()

    files = markdown_files(root)
    anchor_cache: dict[Path, set[str]] = {}
    failures = 0
    internal_ok = 0
    external_ok = 0
    external_skipped = 0
    external_checked: dict[str, tuple[bool, str]] = {}
    total_links = 0

    for md in files:
        rel_md = md.relative_to(root).as_posix()
        text = strip_fences(md.read_text(encoding="utf-8", errors="replace"))
        for line_no, line in enumerate(text.splitlines(), 1):
            clean = INLINE_CODE_RE.sub("", line)
            for m in LINK_RE.finditer(clean):
                target = m.group(1).strip()
                if not target or target.startswith("#") and len(target) == 1:
                    continue
                total_links += 1
                parts = urlsplit(target)
                scheme = parts.scheme.lower()
                if scheme in ("http", "https"):
                    if not args.online:
                        external_skipped += 1
                        continue
                    if target not in external_checked:
                        external_checked[target] = check_external(target)
                    ok, detail = external_checked[target]
                    if ok:
                        external_ok += 1
                    else:
                        failures += 1
                        print(f"FAIL {rel_md}:{line_no}: external link {target} -> {detail}")
                    continue
                if scheme in ("mailto",):
                    continue
                if scheme:
                    failures += 1
                    print(f"FAIL {rel_md}:{line_no}: unsupported link scheme in {target!r}")
                    continue
                # Relative or root-relative link.
                path_part = unquote(parts.path)
                fragment = unquote(parts.fragment)
                if path_part.startswith("/"):
                    resolved = (root / path_part.lstrip("/")).resolve()
                elif path_part:
                    resolved = (md.parent / path_part).resolve()
                else:
                    resolved = md
                try:
                    resolved.relative_to(root)
                except ValueError:
                    failures += 1
                    print(f"FAIL {rel_md}:{line_no}: link escapes repository root: {target}")
                    continue
                if not resolved.exists():
                    failures += 1
                    print(f"FAIL {rel_md}:{line_no}: missing target: {target} (resolved {resolved})")
                    continue
                if fragment and resolved.suffix.lower() == ".md":
                    anchors = anchor_cache.get(resolved)
                    if anchors is None:
                        anchors = collect_anchors(resolved)
                        anchor_cache[resolved] = anchors
                    if fragment not in anchors:
                        failures += 1
                        print(f"FAIL {rel_md}:{line_no}: missing anchor #{fragment} in {resolved.relative_to(root)}")
                        continue
                internal_ok += 1

    print(f"markdown_files={len(files)} links_total={total_links} internal_ok={internal_ok}")
    print(f"external_ok={external_ok} external_not_checked={external_skipped} external_unique={len(external_checked)} failures={failures}")
    print(f"RESULT={'PASS' if failures == 0 else 'FAIL'}")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
