#!/usr/bin/env bash
# Tests for prod-bundle.sh.
# Run: ./scripts/lib/test-prod-bundle.sh
#
# bundle_shipped_verdict and index_lists_bundle are pure, so no registry/network
# is needed. prod_bundle_shipped is thin skopeo glue left to integration use;
# prod_index_has_bundle's probe budget and failure reporting are checked with a
# stubbed oc and timeout, never the real registry.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/prod-bundle.sh"

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}

echo "=== bundle_shipped_verdict Tests ==="

# New-scheme .0 at release time: no exact vX.Y.0 tag, floating vX.Y still on .0.
assert_eq "new .0 at release time -> shipped" \
  "$(bundle_shipped_verdict 0.24.0 true "" v0.24.0)" "shipped"

# New-scheme .0 after its first patch shipped: floating moved to .1 (the known
# limitation) -> not-shipped, the safe false-negative direction.
assert_eq "new .0 after .1 shipped -> not-shipped" \
  "$(bundle_shipped_verdict 0.24.0 true "" v0.24.1)" "not-shipped"

# Patch release: exact tag exists and floating also resolves to it.
assert_eq "patch release -> shipped" \
  "$(bundle_shipped_verdict 0.24.1 true v0.24.1 v0.24.1)" "shipped"

# Old-scheme .0 (<=0.22): exact vX.Y.0 tag exists.
assert_eq "old-scheme .0 -> shipped" \
  "$(bundle_shipped_verdict 0.22.0 true v0.22.0 v0.22.0)" "shipped"

# Exact match wins even if the floating tag has already moved past it.
assert_eq "exact match, floating moved on -> shipped" \
  "$(bundle_shipped_verdict 0.24.1 true v0.24.1 v0.24.2)" "shipped"

# Genuinely-never-shipped version, registry reachable -> not-shipped.
assert_eq "never shipped, reachable -> not-shipped" \
  "$(bundle_shipped_verdict 0.24.9 true "" v0.24.1)" "not-shipped"

# Registry unreachable (no probe resolved): must NOT claim not-shipped.
assert_eq "unreachable registry -> unreachable" \
  "$(bundle_shipped_verdict 0.24.0 false "" "")" "unreachable"

# Unreachable takes precedence only when there is no positive match; a resolved
# matching tag with reachable=false shouldn't occur, but if labels match we
# still honor the match.
assert_eq "match present despite reachable=false -> shipped" \
  "$(bundle_shipped_verdict 0.24.0 false v0.24.0 "")" "shipped"

echo ""
echo "=== index_lists_bundle Tests ==="

# Build a throwaway bundles dir mirroring what `oc image extract` drops.
IDX_DIR="$(mktemp -d)"
trap 'rm -rf "$IDX_DIR"' EXIT
touch "$IDX_DIR/bundle-v0.24.0.json" "$IDX_DIR/bundle-v0.24.1.json"

# Exact version present as .json -> yes.
assert_eq "index lists exact .json -> yes" \
  "$(index_lists_bundle "$IDX_DIR" 0.24.1)" "yes"

# A .yaml entry (older catalog format) is equally valid.
touch "$IDX_DIR/bundle-v0.23.5.yaml"
assert_eq "index lists exact .yaml -> yes" \
  "$(index_lists_bundle "$IDX_DIR" 0.23.5)" "yes"

# Version not in the index (this OCP didn't carry it) -> no.
assert_eq "version absent from index -> no" \
  "$(index_lists_bundle "$IDX_DIR" 0.24.2)" "no"

# No prefix/substring false positives: 0.24.1 present must not match 0.24.10.
assert_eq "no substring false-positive -> no" \
  "$(index_lists_bundle "$IDX_DIR" 0.24.10)" "no"

# Empty/never-extracted dir -> no (never a false shipped claim).
assert_eq "empty dir -> no" \
  "$(index_lists_bundle "$(mktemp -d)" 0.24.1)" "no"

echo ""
echo "=== prod_index_has_bundle probe budget Tests (stubbed oc/timeout) ==="

# Stub `oc` on PATH and `timeout` as a function (inherited by the $(...)
# subshell) so the probe's budget and failure reporting are checked offline.
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$IDX_DIR" "$STUB_DIR"' EXIT
printf '%s\n' '#!/bin/bash' \
  'echo "error: unable to read image: unauthorized: authentication required" >&2' \
  'exit 1' > "$STUB_DIR/oc"
chmod +x "$STUB_DIR/oc"
BUDGET_LOG="$STUB_DIR/budget"
timeout() {
  [ "$1" = -k ] && shift 2
  echo "$1" > "$BUDGET_LOG"
  [ "${STUB_TIMEOUT_EXPIRES:-}" = yes ] && return 124
  shift
  "$@"
}
probe() { PATH="$STUB_DIR:$PATH" prod_index_has_bundle 4.16 0.24.3 2>"$STUB_DIR/err"; }

# Default budget sits well clear of the ~2 min a cold multi-arch index pull takes.
unset PROD_INDEX_EXTRACT_TIMEOUT
probe >/dev/null
assert_eq "default probe budget -> 600s" "$(cat "$BUDGET_LOG")" "600"

# The budget is overridable for slow links.
assert_eq "override budget -> unreachable verdict unchanged" \
  "$(PROD_INDEX_EXTRACT_TIMEOUT=900 probe)" "unreachable"
assert_eq "override budget -> passed to timeout" "$(cat "$BUDGET_LOG")" "900"

# A malformed override must not silently become an "unreachable" registry.
rm -f "$BUDGET_LOG"
assert_eq "bad budget -> unreachable" \
  "$(PROD_INDEX_EXTRACT_TIMEOUT=10m probe)" "unreachable"
assert_eq "bad budget -> probe not run" "$([ -e "$BUDGET_LOG" ] && echo ran || echo skipped)" "skipped"
assert_eq "bad budget -> names the variable" \
  "$(grep -c 'PROD_INDEX_EXTRACT_TIMEOUT' "$STUB_DIR/err")" "1"

# Expired budget: say it timed out (and how to raise it), not auth/network.
assert_eq "timeout -> unreachable" \
  "$(STUB_TIMEOUT_EXPIRES=yes probe)" "unreachable"
assert_eq "timeout -> reported as a timeout" \
  "$(grep -c 'OCP 4.16 .*timed out after 600s.*PROD_INDEX_EXTRACT_TIMEOUT' "$STUB_DIR/err")" "1"

# oc failure: surface oc's own error instead of guessing a cause.
probe >/dev/null
assert_eq "oc failure -> oc's error surfaced" \
  "$(grep -c 'OCP 4.16 .*exit 1.*unauthorized: authentication required' "$STUB_DIR/err")" "1"
assert_eq "oc failure -> not called a timeout" \
  "$(grep -c 'timed out' "$STUB_DIR/err" || true)" "0"
unset -f timeout

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "All $PASS tests passed"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  exit 0
else
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "$FAIL of $((PASS + FAIL)) tests FAILED"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  exit 1
fi
