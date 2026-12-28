#!/usr/bin/env bash
# Static validation of the public repository tree (no Podman daemon needed):
#   - bash -n on every shell script
#   - Python syntax compilation (in memory, no bytecode written)
#   - Containerfile policy (single pinned FROM, metadata-only derivative)
#   - documentation links (internal; external checked with --online separately)
#   - public-tree audit for secrets, internal identifiers and binaries
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd -P)"
cd "$PROJECT_DIR" || exit 2

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'OK   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }

echo "== 1. Shell syntax (bash -n)"
for f in $(find scripts tests examples -type f -name '*.sh' | sort); do
  if bash -n "$f" 2>"${TMPDIR:-/tmp}/podman-rspamd-bashn.err"; then
    ok "bash -n ${f}"
  else
    bad "bash -n ${f}: $(head -2 "${TMPDIR:-/tmp}/podman-rspamd-bashn.err" | tr '\n' ' ')"
  fi
done

echo "== 2. Python syntax (compile in memory)"
for f in $(find scripts tests config examples -type f -name '*.py' | sort); do
  if python3 - "$f" <<'PY'
import sys
path = sys.argv[1]
with open(path, "rb") as fh:
    source = fh.read()
compile(source, path, "exec")
PY
  then
    ok "python compile ${f}"
  else
    bad "python compile ${f}"
  fi
done

echo "== 3. Containerfile policy"
containerfile_ok=1
from_lines="$(grep -E '^[[:space:]]*FROM[[:space:]]' Containerfile || true)"
from_count="$(grep -cE '^[[:space:]]*FROM[[:space:]]' Containerfile || true)"
[[ "$from_count" -eq 1 ]] || { bad "Containerfile must have exactly one FROM (found ${from_count})"; containerfile_ok=0; }
if grep -Eq '^[[:space:]]*FROM[[:space:]]+docker\.io/rspamd/rspamd@sha256:[0-9a-f]{64}[[:space:]]*$' Containerfile; then
  ok "Containerfile FROM is the digest-pinned official Rspamd image"
elif grep -Eq '^[[:space:]]*ARG[[:space:]]+RSPAMD_BASE=docker\.io/rspamd/rspamd@sha256:[0-9a-f]{64}[[:space:]]*$' Containerfile \
  && grep -Eq '^[[:space:]]*FROM[[:space:]]+\$\{RSPAMD_BASE\}[[:space:]]*$' Containerfile; then
  ok "Containerfile FROM references ARG RSPAMD_BASE pinned to the official Rspamd digest"
else
  bad "Containerfile FROM/ARG RSPAMD_BASE must pin docker.io/rspamd/rspamd@sha256:<64 hex> (got FROM: ${from_lines})"; containerfile_ok=0
fi
if grep -Eq '^[[:space:]]*(RUN|COPY|ADD)[[:space:]]' Containerfile; then
  bad "Containerfile must stay metadata-only (unexpected RUN/COPY/ADD)"
else
  ok "Containerfile is metadata-only (no RUN/COPY/ADD; runtime layers unchanged)"
fi
for label in org.opencontainers.image.title org.opencontainers.image.description org.opencontainers.image.version org.opencontainers.image.revision org.opencontainers.image.source org.opencontainers.image.licenses; do
  if grep -q "$label" Containerfile; then ok "Containerfile declares ${label}"; else bad "Containerfile missing label ${label}"; fi
done
if grep -q 'docker.io/library/redis\|localhost/rspamd-lab-unbound' Containerfile; then
  bad "Containerfile must not embed Redis or Unbound"
else
  ok "Containerfile does not embed Redis or Unbound"
fi
[[ "$containerfile_ok" -eq 1 ]] || true

echo "== 4. Documentation links (internal)"
docs_out="$(python3 tests/check_docs.py --root "$PROJECT_DIR" 2>&1)"; docs_rc=$?
printf '%s\n' "$docs_out" | tail -8 | sed 's/^/  docs: /'
if [[ "$docs_rc" -eq 0 ]]; then ok "internal documentation links and anchors resolve"; else bad "documentation link check failed"; fi

echo "== 5. Public tree audit (secrets, internal identifiers, binaries, policies)"
audit_out="$(python3 tests/check_public_tree.py --root "$PROJECT_DIR" 2>&1)"; audit_rc=$?
printf '%s\n' "$audit_out" | tail -25 | sed 's/^/  audit: /'
if [[ "$audit_rc" -eq 0 ]]; then ok "public tree audit clean (no secrets/internal data/binaries)"; else bad "public tree audit failed"; fi

echo "== SUMMARY"
printf 'checks_passed=%s checks_failed=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
