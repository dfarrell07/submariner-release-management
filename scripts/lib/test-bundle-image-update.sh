#!/usr/bin/env bash
# Tests for bundle-image-update.sh.
# Run: ./scripts/lib/test-bundle-image-update.sh
#
# Sources the real script (main is guarded by BASH_SOURCE != $0, so sourcing runs
# no update). Covers the pure branch-misroute guard assert_expected_branch, which
# is the cross-step safety net keeping the SHA-bump commit off a stray fix branch.
# shellcheck disable=SC2034  # globals are read by the sourced scripts
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../bundle-image-update.sh"

PASS=0 FAIL=0
# Assert assert_expected_branch(branch, 0.25, 0-25) returns the expected rc.
assert_branch() {  # <desc> <branch> <want-rc>
  local rc=0
  assert_expected_branch "$2" "0.25" "0-25" || rc=$?
  if [ "$rc" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (branch '$2' got rc $rc, want $3)"; FAIL=$((FAIL + 1)); fi
}

echo "=== assert_expected_branch Tests ==="

# Intended branches for the version → accepted (rc 0)
assert_branch "release branch accepted"      "release-0.25"                    0
assert_branch "konflux bundle bot branch accepted" "konflux-submariner-bundle-0-25" 0

# Stray / wrong branches → refused (rc 1) — these are the misroute cases
assert_branch "cveFixes fix branch refused"  "fix-0.25-cves-20260819"          1
assert_branch "tekton fix branch refused"    "fix-tekton-tasks-0.25"           1
assert_branch "rpm-lockfile branch refused"  "update-rpm-lockfiles-0.25"       1
assert_branch "detached HEAD refused"        "HEAD"                            1
assert_branch "wrong-version release refused" "release-0.24"                   1
assert_branch "wrong-version bot branch refused" "konflux-submariner-bundle-0-24" 1
assert_branch "empty branch refused"         ""                                1
# Substring-of-a-good-name must not sneak through (exact match only)
assert_branch "release prefix substring refused" "release-0.250"              1

echo ""
echo "=== Upstream Tag Gate Call Site ==="

# A missing tag stops the real main before the step is marked or anything runs.
# require_upstream_tag itself is covered by test-upstream-tags.sh.
TAG_RC=0
TAG_SPY=$(
  _git_ls_remote() { :; }
  # shellcheck disable=SC2034  # read by the sourced main
  TRACKER_LIB=/nonexistent
  check_prerequisites() { :; }
  parse_arguments() { TARGET_VERSION=0.25.0; }
  find_release_tracker() { echo ACM-1; }
  update_step() { echo update_step; }
  find_snapshot() { echo find_snapshot; }
  check_freshness() { :; }; extract_shas() { :; }; print_summary() { :; }
  check_origin_already_updated() { return 0; }
  main 2>/dev/null
) || TAG_RC=$?
if [ "$TAG_RC" = 1 ] && [ -z "$TAG_SPY" ]; then echo "  ✓ missing tag stops before any work"; PASS=$((PASS + 1))
else echo "  ✗ missing tag stops before any work (rc $TAG_RC, ran: $TAG_SPY)"; FAIL=$((FAIL + 1)); fi

echo ""
echo "=== find_snapshot Stale-Snapshot Warning Tests ==="

# Set up globals required by find_snapshot (sourced from bundle-image-update.sh).
# shellcheck disable=SC2034  # consumed by find_snapshot in the sourced script
SNAPSHOT_ARG=""
# shellcheck disable=SC2034  # consumed by find_snapshot in the sourced script
VERSION_DASH="0-25"
# shellcheck disable=SC2034  # consumed by find_snapshot in the sourced script
VERSION_DOT="0.25.0"
TARGET_VERSION="0.25.0"

# Snap built BEFORE the tag → warning must fire.
# Snap time: 2026-01-01T00:00:00Z  Tag time: 2026-01-01T01:30:00Z (~90 min later)
_snap_name="submariner-0-25-abc123"
_snap_ts="2026-01-01T00:00:00+00:00"
_tag_ts="2026-01-01T01:30:00+00:00"

oc() {
  local args="$*"
  if [[ "$args" == *"-o name"* ]]; then
    echo "snapshot.appstudio.redhat.com/$_snap_name"
  elif [[ "$args" == *"AppStudioTestSucceeded"* ]]; then
    echo "True"
  elif [[ "$args" == *"creationTimestamp"* ]]; then
    echo "$_snap_ts"
  fi
}
# _get_tag_creation_time makes TWO gh api calls:
#   1. "repos/.../git/refs/tags/vX.Y.Z" → JSON with .object.type / .object.url
#   2. The resolved URL (--jq extracts the date) → returns the timestamp string.
# Mock dispatches on whether "git/refs/tags" appears in the arguments.
gh() {
  if [[ "$*" == *"git/refs/tags"* ]]; then
    printf '{"object":{"type":"commit","url":"https://fake-api/commits/abc"}}\n'
  else
    echo "$_tag_ts"
  fi
}

stale_warn=$(find_snapshot 2>&1 >/dev/null) || true
if printf '%s' "$stale_warn" | grep -qF "WARNING: snapshot predates release tag"; then
  echo "  ✓ stale-snapshot: warning fires when snap predates tag"; PASS=$((PASS + 1))
else
  echo "  ✗ stale-snapshot: warning fires when snap predates tag (got: '$stale_warn')"; FAIL=$((FAIL + 1))
fi
if printf '%s' "$stale_warn" | grep -qF "v$TARGET_VERSION"; then
  echo "  ✓ stale-snapshot: warning names the release tag"; PASS=$((PASS + 1))
else
  echo "  ✗ stale-snapshot: warning names the release tag (got: '$stale_warn')"; FAIL=$((FAIL + 1))
fi

# Snap built AFTER the tag → no warning.
_snap_ts="2026-01-01T03:00:00+00:00"  # newer than tag
stale_warn2=$(find_snapshot 2>&1 >/dev/null) || true
if printf '%s' "$stale_warn2" | grep -qF "WARNING: snapshot predates release tag"; then
  echo "  ✗ stale-snapshot: no warning when snap is newer than tag (got: '$stale_warn2')"; FAIL=$((FAIL + 1))
else
  echo "  ✓ stale-snapshot: no warning when snap is newer than tag"; PASS=$((PASS + 1))
fi

# gh unavailable (not authenticated / not installed) → no warning, no crash.
_snap_ts="2026-01-01T00:00:00+00:00"
gh() { return 1; }  # simulates gh auth failure or absent
stale_warn3=$(find_snapshot 2>&1 >/dev/null) || true
if printf '%s' "$stale_warn3" | grep -qF "WARNING: snapshot predates release tag"; then
  echo "  ✗ stale-snapshot: no warning when gh unavailable (got: '$stale_warn3')"; FAIL=$((FAIL + 1))
else
  echo "  ✓ stale-snapshot: no warning when gh unavailable (warn-only guard)"; PASS=$((PASS + 1))
fi

# Restore stubs
unset -f oc gh

echo ""
echo "=== check_component_versions Tests ==="

assert_gate() {  # <desc> <dockerfile version> <want-rc> [allow] [oc rc]
  local rc=0
  (
    # shellcheck disable=SC2034  # consumed by check_component_versions
    SNAPSHOT=snap TARGET_VERSION=v0.25.0 ALLOW_UNVERIFIED_COMPONENT_VERSIONS="${4:-}" GATE_OC_RC="${5:-0}"
    oc() {
      [ "$GATE_OC_RC" = 0 ] || return "$GATE_OC_RC"
      local repo file name
      for repo in $COMPONENT_VERSION_REPOS; do
        for file in ${COMPONENT_DOCKERFILES[$repo]}; do
          name="${file##*Dockerfile.}"
          jq -n --arg name "${name%.konflux}-0-25" '{name: $name, source: {git: {revision: "abc"}}}'
        done
      done | jq -s '{spec: {components: .}}'
    }
    gh() { printf 'RUN go build -ldflags "-X main.version=%s"\nLABEL version="v0.25.0"\n' "$GATE_DOCKERFILE_VERSION"; }
    GATE_DOCKERFILE_VERSION="$2" check_component_versions
  ) >/dev/null 2>&1 || rc=$?
  if [ "$rc" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got rc $rc, want $3)"; FAIL=$((FAIL + 1)); fi
}
assert_gate "matching images pass" v0.25.0 0
assert_gate "stale compiled version stops the update" v0.24.2 1
assert_gate "override does not excuse a known mismatch" v0.24.2 1 true
assert_gate "unreadable snapshot stops the update" v0.25.0 1 "" 1
assert_gate "explicit override continues when unreadable" v0.25.0 0 true 1

# Reruns must not skip the check by taking the already-updated exit.
main_body=$(awk '/^main\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$SCRIPT_DIR/bundle-image-update.sh")
gate_line=$(grep -n 'check_component_versions' <<< "$main_body" | head -1 | cut -d: -f1)
idem_line=$(grep -n 'if check_origin_already_updated' <<< "$main_body" | cut -d: -f1)
if [ -n "$gate_line" ] && [ "$gate_line" -lt "$idem_line" ]; then echo "  ✓ gate runs before idempotent exit"; PASS=$((PASS + 1))
else echo "  ✗ gate must run before idempotent exit"; FAIL=$((FAIL + 1)); fi

echo ""
echo "=== Bundle Source Snapshot Lifecycle ==="

# Exercise the real bundle main, manual override, rebuild gate and staleness
# rule together. Only external work is stubbed; tracker writes become the next
# read, so an empty start-of-run write really does erase the previous record.
_bundle_main=$(declare -f main)
_AUTORELEASE_TESTING=true
source "$SCRIPT_DIR/autorelease.sh"
source "$SCRIPT_DIR/create-component-release.sh"
eval "$_bundle_main"

assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
TRACKER_LIB=/nonexistent
VERSION=0.25.0
RELEASE_TYPE=stage
_BUNDLE_RECORD='{}' _BUNDLE_WRITES=() _SELECTED=snap-source _ALREADY_UPDATED=false
_FAIL_SOURCE_WRITE=false _FAIL_READ=false
check_prerequisites() { :; }
parse_arguments() { TARGET_VERSION=0.25.0; }
require_upstream_tag() { :; }
find_release_tracker() { echo TEST-1; }
get_step() {
  [ "$_FAIL_READ" = false ] || return 1
  [ "$2" != bundleShas ] || printf '%s' "$_BUNDLE_RECORD"
}
update_step() {
  # Match update_step's best-effort default: a caller must request --strict to
  # observe a failed write of the source needed by the freshness gate.
  if [ "$_FAIL_SOURCE_WRITE" = true ] && jq -e '.sourceSnapshot' <<< "$4" >/dev/null; then
    [ "${6:-}" != --strict ]
    return $?
  fi
  _BUNDLE_RECORD=$(jq -cn --arg status "$3" --argjson data "$4" \
    '{status:$status,timestamp:"2026-11-01T00:00:00Z",data:$data}')
  _BUNDLE_WRITES+=("$_BUNDLE_RECORD")
}
find_snapshot() { SNAPSHOT="$_SELECTED"; }
extract_shas() { :; }
check_component_versions() { :; }
check_origin_already_updated() { "$_ALREADY_UPDATED"; }
update_config() { :; }
generate_bundle() { :; }
update_dockerfile_labels() { :; }
verify_shas() { :; }
commit_changes() { :; }
print_summary() { :; }
oc() {
  case "$3" in
    snap-source|snap-unrelated) echo 'quay.io/bundle@sha256:aaaa' ;;
    snap-rebuilt) echo 'quay.io/bundle@sha256:bbbb' ;;
    *) return 1 ;;
  esac
}

main
assert_eq "PR run stays in_progress" "$(jq -r '.status' <<< "$_BUNDLE_RECORD")" in_progress
assert_eq "PR run records source snapshot" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
assert_eq "PR run records version" "$(jq -r '.data.version' <<< "$_BUNDLE_RECORD")" 0.25.0
assert_eq "PR source is not recorded as shipping snapshot" "$(jq -r '.data.snapshot // empty' <<< "$_BUNDLE_RECORD")" ""
_pr_record="$_BUNDLE_RECORD"

_SELECTED=snap-rebuilt _ALREADY_UPDATED=true _BUNDLE_WRITES=()
main
assert_eq "rerun start preserves source" "$(jq -r '.data.sourceSnapshot' <<< "${_BUNDLE_WRITES[0]}")" snap-source
assert_eq "rerun completes" "$(jq -r '.status' <<< "$_BUNDLE_RECORD")" complete
assert_eq "rerun completion preserves source" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
assert_eq "rerun records rebuilt shipping snapshot" "$(jq -r '.data.snapshot' <<< "$_BUNDLE_RECORD")" snap-rebuilt
SNAPSHOT_NAME=snap-rebuilt
_gate_rc=0
_gate_out=$(assert_bundle_rebuilt 2>&1) || _gate_rc=$?
assert_eq "PR → rerun → rebuilt gate passes" "$_gate_rc" 0
assert_eq "PR → rerun → rebuild is verified, not skipped" "$(grep -c '✓ Bundle freshness:' <<< "$_gate_out")" 1
_stage_record='{"status":"complete","timestamp":"2026-11-01T00:00:00Z","data":{"snapshot":"snap-rebuilt"}}'
assert_eq "released shipping snapshot remains fresh" "$(check_freshness 0.25.0 componentStage TEST-1 "$_stage_record")" fresh
_old_stage_record=${_stage_record//snap-rebuilt/snap-source}
assert_eq "older componentStage still becomes stale" "$(check_freshness 0.25.0 componentStage TEST-1 "$_old_stage_record" 2>/dev/null)" stale

# --complete directly after the PR must retain the baseline even though there
# is no shipping snapshot yet; rerunning after --complete must also retain it.
_BUNDLE_RECORD="$_pr_record"
handle_step_override 0.25.0 bundleShas complete TEST-1 2>/dev/null
assert_eq "PR → --complete keeps source" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
assert_eq "--complete does not invent a shipping snapshot" "$(jq -r '.data.snapshot // empty' <<< "$_BUNDLE_RECORD")" ""
_gate_rc=0
_gate_out=$(assert_bundle_rebuilt 2>&1) || _gate_rc=$?
assert_eq "PR → --complete → rebuilt gate passes" "$_gate_rc" 0
assert_eq "PR → --complete → rebuild is verified" "$(grep -c '✓ Bundle freshness:' <<< "$_gate_out")" 1
assert_eq "--complete leaves componentStage fresh" "$(check_freshness 0.25.0 componentStage TEST-1 "$_stage_record")" fresh
SNAPSHOT_NAME=snap-unrelated
_gate_rc=0
(assert_bundle_rebuilt) >/dev/null 2>&1 || _gate_rc=$?
assert_eq "--complete still blocks a bundle without a rebuild" "$_gate_rc" 1
main
assert_eq "rerun after --complete retains source" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
handle_step_override 0.25.0 bundleShas in_progress TEST-1 2>/dev/null
main
assert_eq "--refresh deliberately clears source through rerun" "$(jq -r '.data.sourceSnapshot // empty' <<< "$_BUNDLE_RECORD")" ""

# A failed required provenance write must not report a successful SHA update.
_BUNDLE_RECORD='{}' _ALREADY_UPDATED=false _FAIL_SOURCE_WRITE=true
_write_rc=0
main >/dev/null 2>&1 || _write_rc=$?
assert_eq "failed source write stops the PR run" "$_write_rc" 1
_FAIL_SOURCE_WRITE=false _FAIL_READ=true _BUNDLE_RECORD="$_pr_record"
_write_rc=0
main >/dev/null 2>&1 || _write_rc=$?
assert_eq "failed tracker read cannot erase the source" "$_write_rc" 1
assert_eq "failed read leaves tracker unchanged" "$_BUNDLE_RECORD" "$_pr_record"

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
