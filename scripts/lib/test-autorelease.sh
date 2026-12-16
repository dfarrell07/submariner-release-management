#!/usr/bin/env bash
# Tests for autorelease DAG walk logic (sources the REAL find_next_step)
# Run: ./scripts/lib/test-autorelease.sh
# shellcheck disable=SC2034  # step_statuses is read by find_next_step as a global
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
_git_local_vars=$(git rev-parse --local-env-vars)
for _v in $_git_local_vars; do unset "$_v"; done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source jira-tracker.sh for constants + step_applies_to_release
unset _JIRA_TRACKER_SOURCED
source "$SCRIPT_DIR/jira-tracker.sh" 2>/dev/null || true

# Stub external calls
query_jira() { echo "[]"; }
acli() { :; }
# shellcheck disable=SC2034
calculate_acm_version() { ACM_VERSION="ACM 2.17.0"; }

# Source the real find_next_step (guarded by _AUTORELEASE_TESTING)
export _AUTORELEASE_TESTING=true
source "$SCRIPT_DIR/../autorelease.sh"

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
assert_contains() {
  # assert_contains LABEL haystack needle
  if grep -qF -- "$3" <<< "$2"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (expected '$3' in: '$2')"; FAIL=$((FAIL + 1)); fi
}

echo "=== Version Resolution Tests ==="

# Save original stubs
_orig_query_jira=$(declare -f query_jira)
_orig_latest_downstream=$(declare -f _latest_downstream_version 2>/dev/null || echo "")
_orig_latest_upstream=$(declare -f _latest_upstream_release 2>/dev/null || echo "")
_orig_tracker_is_open=$(declare -f tracker_is_open 2>/dev/null || echo "")

# Default stub: tracker is open (non-Resolved) so Strategy 1 returns it.
tracker_is_open() { return 0; }

# 1: Tracker with multiple patches → picks latest (open tracker)
query_jira() {
  echo '[
    {"fields":{"summary":"Release Submariner 0.24.0"}},
    {"fields":{"summary":"Release Submariner 0.24.2"}},
    {"fields":{"summary":"Release Submariner 0.24.1"}},
    {"fields":{"summary":"Release Submariner 0.25.0"}},
    {"fields":{"summary":"Release Submariner 0.24.3","status":{"name":"Closed","statusCategory":{"key":"done"}},"resolution":{"name":"Done"}}},
    {"fields":{"summary":"Release Submariner 0.24.4","status":{"name":"Closed","statusCategory":{"key":"done"}},"resolution":{"name":"Obsolete"}}}
  ]' | jq 'map(.fields.status //= {name:"In Progress", statusCategory:{key:"indeterminate"}})'
}
_latest_downstream_version() { :; }
_latest_upstream_release() { :; }
resolved=$(_resolve_version "0.24")
assert_eq "tracker: picks latest open patch before newer terminal trackers" "${resolved%%:*}" "0.24.2"
assert_eq "tracker: source is tracker" "${resolved#*:}" "tracker"

# Renamed clones may retain the tracker labels. Only an exact canonical title
# may select a release, including when a copied title ends with a newline.
query_jira() {
  printf '%s' '[
    {"fields":{"summary":"Release Submariner 0.24.1"}},
    {"fields":{"summary":"Release Submariner 0.24.99 backup copy"}},
    {"fields":{"summary":"Release Submariner 0.24.98\n"}},
    {"fields":{"summary":"Release Submariner 0.24.97-rc1"}},
    {"fields":{"summary":"Copy of Release Submariner 0.24.96"}},
    {"fields":{"summary":"Release Submariner 0.25.99"}}
  ]' | jq 'map(.fields.status = {name:"In Progress", statusCategory:{key:"indeterminate"}})'
}
assert_eq "tracker: renamed clones cannot select a newer patch" "$(_resolve_version "0.24")" "0.24.1:tracker"
query_jira() { printf '%s' '[{"fields":{"summary":"Release Submariner 0.24.99 backup copy","status":{"statusCategory":{"key":"indeterminate"}}}}]'; }
assert_eq "tracker: only a renamed clone falls back to default" "$(_resolve_version "0.24")" "0.24.0:default"

# Completed trackers must never be selected, including Closed/Obsolete attempts.
_ldv_1b=$(declare -f _latest_downstream_version)
_lus_1b=$(declare -f _latest_upstream_release)
_qj_1b=$(declare -f query_jira)
query_jira() {
  echo '[
    {"fields":{"summary":"Release Submariner 0.24.97","status":{"name":"Closed","statusCategory":{"key":"done"}},"resolution":{"name":"Obsolete"}}},
    {"fields":{"summary":"Release Submariner 0.24.98","status":{"name":"Closed","statusCategory":{"key":"done"}},"resolution":{"name":"Done"}}},
    {"fields":{"summary":"Release Submariner 0.24.99","status":{"name":"Resolved","statusCategory":{"key":"done"}}}}
  ]'
}
_latest_downstream_version() { echo "0.24.2:complete"; }
_latest_upstream_release() { echo "0.24.2"; }
resolved=$(_resolve_version "0.24")
assert_eq "resolved tracker: falls through to next patch" "${resolved%%:*}" "0.24.3"
assert_eq "resolved tracker: source is released" "${resolved#*:}" "released"
# An unshipped upstream tag must not bring an abandoned attempt back via fallback.
query_jira() { echo '[{"fields":{"summary":"Release Submariner 0.24.3","status":{"name":"Closed","statusCategory":{"key":"done"}},"resolution":{"name":"Obsolete"}}}]'; }
_latest_downstream_version() { echo '0.24.2:complete'; }
_latest_upstream_release() { echo '0.24.3'; }
resolved=$(_resolve_version 0.24 2>/dev/null) && rc=0 || rc=$?
assert_eq "abandoned upstream fallback: refuses version selection" "$rc" "1"
assert_eq "abandoned upstream fallback: no inferred version" "$resolved" ""
_latest_downstream_version() { echo '0.24.3:in-progress'; }
resolved=$(_resolve_version 0.24 2>/dev/null) && rc=0 || rc=$?
assert_eq "abandoned stage fallback: refuses version selection" "$rc" "1"
assert_eq "abandoned stage fallback: no inferred version" "$resolved" ""
_state_check_marker=$(mktemp)
resolved=$(
  jq() {
    if [[ "$*" == *'--arg title '* ]]; then
      echo failed > "$_state_check_marker"
      return 2
    fi
    command jq "$@"
  }
  _resolve_version 0.24 2>/dev/null
) && rc=0 || rc=$?
assert_eq "tracker state check: injected processing failure" "$(cat "$_state_check_marker")" failed
assert_eq "tracker state check: failure refuses selection" "$rc" "1"
assert_eq "tracker state check: failure emits no inferred version" "$resolved" ""
rm -f "$_state_check_marker"
eval "$_qj_1b"
eval "$_ldv_1b"; eval "$_lus_1b"

# 2: Tracker doesn't cross Y-streams → default
resolved=$(_resolve_version "0.26")
assert_eq "tracker: no cross-stream match" "${resolved#*:}" "default"

# 3: Downstream in-progress
query_jira() { echo "[]"; }
_latest_downstream_version() { echo "0.24.1:in-progress"; }
_latest_upstream_release() { :; }
resolved=$(_resolve_version "0.24")
assert_eq "downstream in-progress" "${resolved%%:*}" "0.24.1"
assert_eq "in-progress source" "${resolved#*:}" "in-progress"

# 4: Both equal → next patch
query_jira() { echo "[]"; }
_latest_downstream_version() { echo "0.24.0:complete"; }
_latest_upstream_release() { echo "0.24.0"; }
resolved=$(_resolve_version "0.24")
assert_eq "both equal: next patch" "${resolved%%:*}" "0.24.1"
assert_eq "both equal: source" "${resolved#*:}" "released"

# 5: Upstream ahead
query_jira() { echo "[]"; }
_latest_downstream_version() { echo "0.24.0:complete"; }
_latest_upstream_release() { echo "0.24.1"; }
resolved=$(_resolve_version "0.24")
assert_eq "upstream ahead" "${resolved%%:*}" "0.24.1"
assert_eq "upstream ahead: source" "${resolved#*:}" "upstream"

# 6: Downstream only (gh unavailable)
query_jira() { echo "[]"; }
_latest_downstream_version() { echo "0.24.0:complete"; }
_latest_upstream_release() { :; }
resolved=$(_resolve_version "0.24")
assert_eq "downstream only: next patch" "${resolved%%:*}" "0.24.1"
assert_eq "downstream only: source" "${resolved#*:}" "released"

# 7: Upstream only (no downstream YAMLs)
query_jira() { echo "[]"; }
_latest_downstream_version() { :; }
_latest_upstream_release() { echo "0.24.0"; }
resolved=$(_resolve_version "0.24")
assert_eq "upstream only" "${resolved%%:*}" "0.24.0"
assert_eq "upstream only: source" "${resolved#*:}" "upstream"

# 8: Downstream ahead of upstream
query_jira() { echo "[]"; }
_latest_downstream_version() { echo "0.24.1:complete"; }
_latest_upstream_release() { echo "0.24.0"; }
resolved=$(_resolve_version "0.24")
assert_eq "downstream ahead: next patch" "${resolved%%:*}" "0.24.2"
assert_eq "downstream ahead: source" "${resolved#*:}" "released"

# 9: Both empty → default
query_jira() { echo "[]"; }
_latest_downstream_version() { :; }
_latest_upstream_release() { :; }
resolved=$(_resolve_version "0.99")
assert_eq "fallback: defaults to .0" "${resolved%%:*}" "0.99.0"
assert_eq "fallback: source is default" "${resolved#*:}" "default"

# An unreadable tracker list must not select a different release via fallback.
query_jira() { return 1; }
_latest_downstream_version() { echo "0.24.1:in-progress"; }
_latest_upstream_release() { :; }
resolved=$(_resolve_version "0.24" 2>/dev/null) && rc=0 || rc=$?
assert_eq "jira outage: refuses version selection" "$rc" "1"
assert_eq "jira outage: no inferred version" "$resolved" ""
for bad_tracker in '' null '{}' 'not-json' '[{}]' $'[]\n[]' \
  '[{"fields":{"summary":"","status":{"statusCategory":{"key":"indeterminate"}}}}]' \
  '[{"fields":{"summary":"Release Submariner 0.24.9","status":{"name":"In Progress"}}}]'; do
  query_jira() { printf '%s' "$bad_tracker"; }
  resolved=$(_resolve_version "0.24" 2>/dev/null) && rc=0 || rc=$?
  assert_eq "invalid tracker response: refuses version selection ($bad_tracker)" "$rc" "1"
  assert_eq "invalid tracker response: no inferred version ($bad_tracker)" "$resolved" ""
done

# Restore original stubs
eval "$_orig_query_jira"
if [ -n "$_orig_latest_downstream" ]; then
  eval "$_orig_latest_downstream"
else
  _latest_downstream_version() { :; }
fi
if [ -n "$_orig_latest_upstream" ]; then
  eval "$_orig_latest_upstream"
else
  _latest_upstream_release() { :; }
fi
if [ -n "$_orig_tracker_is_open" ]; then
  eval "$_orig_tracker_is_open"
else
  tracker_is_open() { return 0; }
fi

echo ""
echo "=== _latest_downstream_version Tests (real function, fixture tree) ==="

# The version-resolution tests above stub _latest_downstream_version, so its real
# parsing (sed filename decode, sort -V, and the grep -qxF exact-line stage-in-prod
# check) is otherwise never exercised. Drive the real function against a fixture
# release tree by overriding the global $GIT_ROOT it reads, then restore it.
_ldv_orig_git_root="$GIT_ROOT"
_ldv_fixture=$(mktemp -d)

_ldv_reset() {  # $1 = major.minor (e.g. 0.24)
  rm -rf "${_ldv_fixture:?}/releases"
  mkdir -p "$_ldv_fixture/releases/$1/stage" "$_ldv_fixture/releases/$1/prod"
}
GIT_ROOT="$_ldv_fixture"

# stage-only, no prod counterpart → in-progress
_ldv_reset "0.24"
touch "$_ldv_fixture/releases/0.24/stage/submariner-0-24-1-stage-20260101-01.yaml"
assert_eq "ldv: stage-only → in-progress" "$(_latest_downstream_version 0.24)" "0.24.1:in-progress"

# latest stage has a matching prod → complete
_ldv_reset "0.24"
touch "$_ldv_fixture/releases/0.24/stage/submariner-0-24-1-stage-20260101-01.yaml"
touch "$_ldv_fixture/releases/0.24/prod/submariner-0-24-1-prod-20260102-01.yaml"
assert_eq "ldv: stage==prod → complete" "$(_latest_downstream_version 0.24)" "0.24.1:complete"

# stage 0.24.1 with only 0.24.10 in prod → in-progress (grep -x, not substring match)
_ldv_reset "0.24"
touch "$_ldv_fixture/releases/0.24/stage/submariner-0-24-1-stage-20260101-01.yaml"
touch "$_ldv_fixture/releases/0.24/prod/submariner-0-24-10-prod-20260102-01.yaml"
assert_eq "ldv: grep -x avoids 0.24.1 ⊂ 0.24.10" "$(_latest_downstream_version 0.24)" "0.24.1:in-progress"

# multiple stage patches → latest by version sort (0.24.10 > 0.24.2, not lexical)
_ldv_reset "0.24"
touch "$_ldv_fixture/releases/0.24/stage/submariner-0-24-2-stage-20260101-01.yaml"
touch "$_ldv_fixture/releases/0.24/stage/submariner-0-24-10-stage-20260103-01.yaml"
assert_eq "ldv: sort -V picks 0.24.10 not 0.24.2" "$(_latest_downstream_version 0.24)" "0.24.10:in-progress"

# empty tree → empty output
_ldv_reset "0.24"
assert_eq "ldv: empty tree → empty" "$(_latest_downstream_version 0.24)" ""

GIT_ROOT="$_ldv_orig_git_root"
rm -rf "$_ldv_fixture"

echo ""
echo "=== _latest_upstream_release Tests (real function, mocked gh) ==="

# The version-resolution tests above stub _latest_upstream_release, so its real
# parsing (sort -V patch selection + the X.Y.Z regex guard that rejects malformed
# tags) is otherwise never exercised. Drive the real function against a mocked
# `gh` (whose output stands in for the already --jq-filtered tag_names), then
# remove the mock. A regression to lexical sort or a dropped regex guard would
# silently resolve the conductor onto the wrong patch — these tests catch that.
#
# `_latest_upstream_release` calls `timeout 30 gh api ...`. `timeout` is an
# external binary and cannot see shell function mocks for `gh`. Override it here
# to strip the duration and pass through to the mocked `gh` shell function.
timeout() { shift; "$@"; }

# multiple patches → latest by version sort (0.24.10 > 0.24.2, not lexical)
gh() { printf 'v0.24.0\nv0.24.10\nv0.24.2\n'; }
assert_eq "lur: sort -V picks 0.24.10 not 0.24.2" "$(_latest_upstream_release 0.24)" "0.24.10"

# malformed tag output → X.Y.Z regex guard rejects it → empty result
gh() { printf 'garbage\n'; }
assert_eq "lur: non-X.Y.Z rejected → empty" "$(_latest_upstream_release 0.24)" ""

# gh unavailable (non-zero) → `|| return 0` yields empty (feeds strategy-3 fallback)
gh() { return 1; }
assert_eq "lur: gh failure → empty" "$(_latest_upstream_release 0.24)" ""

unset -f gh timeout

echo ""
echo "=== DAG Walk Tests (real find_next_step) ==="

# 2: Build readiness partial → versionLabels next
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "z-stream partial: versionLabels" "$NEXT_STEP" "versionLabels"

# 3: All upstream deps done → upstreamRelease
step_statuses[versionLabels]=complete
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "z-stream: upstreamRelease ready" "$NEXT_STEP" "upstreamRelease"

# 4: componentStage runs before releaseNotes (notes modify existing YAML)
step_statuses[upstreamRelease]=complete
step_statuses[bundleShas]=complete
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "componentStage before releaseNotes" "$NEXT_STEP" "componentStage"

# 5: After componentStage → releaseNotes (depends on componentStage)
step_statuses[componentStage]=complete
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "releaseNotes after componentStage" "$NEXT_STEP" "releaseNotes"

# 6: Y-stream starts with createBranches
declare -A step_statuses=()
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: createBranches first" "$NEXT_STEP" "createBranches"

# 7: Y-stream runs versionLabels before upstreamRelease: setup can copy the
# previous release's versions (0.25.0 images reported v0.24.2).
step_statuses=([createBranches]=complete [configureDownstream]=complete [tektonComponents]=complete [tektonBundle]=complete [cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete)
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: versionLabels before upstreamRelease" "$NEXT_STEP" "versionLabels"
assert_eq "y-stream: versionLabels runs its script" "$NEXT_REASON" "run"
step_statuses[versionLabels]=complete
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: upstreamRelease after versionLabels" "$NEXT_STEP" "upstreamRelease"

# 7a: Y-stream versionLabels waits for component setup, which creates the Dockerfiles.
step_statuses=([createBranches]=complete [configureDownstream]=complete [rpmLockfiles]=complete)
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: component setup before versionLabels" "$NEXT_STEP" "tektonComponents"
step_statuses[tektonComponents]=complete
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: bundle setup before versionLabels" "$NEXT_STEP" "tektonBundle"
step_statuses[tektonBundle]=complete
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: versionLabels after branch setup" "$NEXT_STEP" "versionLabels"

# 7b: Y-stream upstreamRelease blocked when tektonComponents incomplete (new dep)
step_statuses=([createBranches]=complete [configureDownstream]=complete [tektonBundle]=complete [cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
find_next_step "0.99.0" "y-stream" "FAKE-123" 2>/dev/null
assert_eq "y-stream: upstreamRelease blocked (tektonComponents incomplete)" "$NEXT_STEP" "tektonComponents"

# 8: All done
for step in "${STEP_ORDER[@]}"; do step_statuses[$step]=complete; done
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "all done" "$NEXT_STEP" ""
assert_eq "all done reason" "$NEXT_REASON" "all_done"

# 9: NEXT_REASON is correct for gate steps
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "gate step: upstreamRelease" "$NEXT_STEP" "upstreamRelease"
assert_eq "gate reason" "$NEXT_REASON" "gate"

# 10: NEXT_REASON is correct for hint steps. rpmLockfiles → versionLabels →
# tektonTasks → cveFixes are all script-backed (run); ecFixes is the first hint step.
declare -A step_statuses=()
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "hint step: rpmLockfiles (first, has script)" "$NEXT_STEP" "rpmLockfiles"
assert_eq "first step reason is run (has script)" "$NEXT_REASON" "run"
# Mark script-backed steps complete to reach the first hint step
step_statuses=([rpmLockfiles]=complete [versionLabels]=complete [tektonTasks]=complete [cveFixes]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "first run after cveFixes: ecFixes" "$NEXT_STEP" "ecFixes"
assert_eq "run reason (ecFixes now has script)" "$NEXT_REASON" "run"

# 11: NEXT_REASON="run" for steps with scripts
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "run step: versionLabels (has script)" "$NEXT_STEP" "versionLabels"
assert_eq "run reason" "$NEXT_REASON" "run"

# 12: componentProd three-way join — blocked until all 3 deps satisfied
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [releaseNotes]=complete [fbcCatalogUpdate]=complete [fbcStageReleases]=complete [qeValidation]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "componentProd ready (all 3 deps met)" "$NEXT_STEP" "componentProd"
assert_eq "componentProd reason" "$NEXT_REASON" "run"

# 13: componentProd blocked when releaseNotes incomplete
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [fbcCatalogUpdate]=complete [fbcStageReleases]=complete [qeValidation]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "componentProd blocked (releaseNotes missing)" "$NEXT_STEP" "releaseNotes"

# 14: fbcCatalogUpdate after releaseNotes (both depend on componentStage)
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [releaseNotes]=complete)
find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
assert_eq "fbcCatalogUpdate after releaseNotes" "$NEXT_STEP" "fbcCatalogUpdate"

echo ""
echo "=== handle_step_override Tests ==="

# Save original update_step and install mock
_orig_update_step=$(declare -f update_step)
_orig_get_step_override=$(declare -f get_step)
get_step() { :; }
_UPDATE_STEP_CALLS=()
_FAIL_OVERRIDE_WRITE=false
update_step() {
  _UPDATE_STEP_CALLS+=("$1|$2|$3|$4|$5")
  # Simulate a write failure that is hidden in best-effort mode.
  [ "$_FAIL_OVERRIDE_WRITE" != true ] || [ "${6:-}" != --strict ]
}

# 15: Valid step key accepted
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "cveFixes" "complete" "FAKE-123" 2>/dev/null
assert_eq "valid step accepted (exit 0)" "$?" "0"
assert_eq "update_step called once" "${#_UPDATE_STEP_CALLS[@]}" "1"
assert_eq "update_step args" "${_UPDATE_STEP_CALLS[0]}" "0.99.1|cveFixes|complete|{}|FAKE-123"

# 16: Invalid step key rejected
_UPDATE_STEP_CALLS=()
override_exit=0
handle_step_override "0.99.1" "bogusStep" "complete" "FAKE-123" 2>/dev/null || override_exit=$?
assert_eq "invalid step rejected (exit 1)" "$override_exit" "1"
assert_eq "update_step not called" "${#_UPDATE_STEP_CALLS[@]}" "0"

# 17: Refresh action passes in_progress to update_step
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "bundleShas" "in_progress" "FAKE-123" 2>/dev/null
assert_eq "refresh action accepted" "$?" "0"
assert_eq "update_step refresh args" "${_UPDATE_STEP_CALLS[0]}" "0.99.1|bundleShas|in_progress|{}|FAKE-123"

_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "rpmLockfiles" "in_progress" "FAKE-123" 2>/dev/null
assert_eq "rpmLockfiles refresh records a fresh check request" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|rpmLockfiles|in_progress|{"refresh":true}|FAKE-123'

# 18: Empty step key rejected
_UPDATE_STEP_CALLS=()
override_exit=0
handle_step_override "0.99.1" "" "complete" "FAKE-123" 2>/dev/null || override_exit=$?
assert_eq "empty step rejected (exit 1)" "$override_exit" "1"
assert_eq "update_step not called (empty)" "${#_UPDATE_STEP_CALLS[@]}" "0"

# 18b: Snapshot-rule step completed by hand records the bundleShas snapshot
_orig_snapshot_step_data=$(declare -f snapshot_step_data)
snapshot_step_data() { echo '{"snapshot":"submariner-0-99-abc"}'; }
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "qeValidation" "complete" "FAKE-123" 2>/dev/null
assert_eq "qeValidation --complete records snapshot" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|qeValidation|complete|{"snapshot":"submariner-0-99-abc"}|FAKE-123'

# 18c: No bundleShas snapshot known → falls back to {}
snapshot_step_data() { echo '{}'; }
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "qeValidation" "complete" "FAKE-123" 2>/dev/null
assert_eq "qeValidation --complete empty snapshot → {}" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|qeValidation|complete|{}|FAKE-123'

# 18d: in_progress never stamps a snapshot, even for a snapshot-rule step
snapshot_step_data() { echo '{"snapshot":"should-not-be-used"}'; }
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "qeValidation" "in_progress" "FAKE-123" 2>/dev/null
assert_eq "qeValidation in_progress → {} (guard is action=complete)" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|qeValidation|in_progress|{}|FAKE-123'

# 18e: a time-rule step (cveFixes = "3d") completed by hand must NOT stamp a snapshot,
# even when one is available — the guard's second condition is STALENESS_RULES[step]==snapshot.
snapshot_step_data() { echo '{"snapshot":"should-not-be-used"}'; }
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "cveFixes" "complete" "FAKE-123" 2>/dev/null
assert_eq "cveFixes (time rule) --complete → {} (not snapshot-stamped)" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|cveFixes|complete|{}|FAKE-123'

# Checkout mtimes cannot identify the latest attempt: use only the requested
# full version and type, then order its dated, sequence-numbered filenames.
_override_orig_git_root="$GIT_ROOT"
_override_fixture=$(mktemp -d)
GIT_ROOT="$_override_fixture"
snapshot_step_data() { echo '{"snapshot":"bundle-shas-snapshot"}'; }
for _override_type in stage prod; do
  _override_step="componentStage"
  [ "$_override_type" != prod ] || _override_step="componentProd"
  _override_dir="$GIT_ROOT/releases/0.99/$_override_type"
  mkdir -p "$_override_dir"
  for _override_name in \
    "submariner-0-99-1-$_override_type-20260101-01" \
    "submariner-0-99-1-$_override_type-20260102-01" \
    "submariner-0-99-1-$_override_type-20260102-02" \
    "submariner-0-99-0-$_override_type-20260103-01" \
    "submariner-0-99-10-$_override_type-20260103-01" \
    "submariner-0-99-1-wrong-type-20260103-01"; do
    printf 'metadata:\n  name: %s\nspec:\n  snapshot: "%s-snapshot"\n' "$_override_name" "$_override_name" > "$_override_dir/$_override_name.yaml"
    touch -t 202601010000 "$_override_dir/$_override_name.yaml"
  done
  # Even the requested version's earlier attempt has a newer mtime.
  touch -t 202601020000 "$_override_dir/submariner-0-99-1-$_override_type-20260102-01.yaml"
  touch -t 202601030000 "$_override_dir/submariner-0-99-0-$_override_type-20260103-01.yaml"
  _UPDATE_STEP_CALLS=()
  handle_step_override "0.99.1" "$_override_step" "complete" "FAKE-123" 2>/dev/null
  _override_expected="submariner-0-99-1-$_override_type-20260102-02"
  assert_eq "$_override_step --complete records requested version's latest attempt" "${_UPDATE_STEP_CALLS[0]}" \
    "0.99.1|$_override_step|complete|{\"releaseName\":\"$_override_expected\",\"snapshot\":\"$_override_expected-snapshot\",\"type\":\"$_override_type\"}|FAKE-123"

  # A matching release in an archive is outside the release directory.
  _override_nested="submariner-0-99-3-$_override_type-20260103-01"
  mkdir -p "$_override_dir/archive"
  printf 'metadata: {name: %s}\nspec: {snapshot: archived}\n' "$_override_nested" > "$_override_dir/archive/$_override_nested.yaml"
  _UPDATE_STEP_CALLS=()
  override_exit=0
  handle_step_override "0.99.3" "$_override_step" "complete" "FAKE-123" 2>"$_override_fixture/stderr" || override_exit=$?
  assert_eq "$_override_step --complete ignores nested release YAML" "$override_exit" "1"
  assert_eq "$_override_step nested release YAML skips update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"
  assert_contains "$_override_step reports no matching top-level release" "$(cat "$_override_fixture/stderr")" "No release YAML matches"

  for _override_invalid in missing-name mismatched-name empty-snapshot missing-snapshot; do
    _override_yaml="$_override_dir/$_override_expected.yaml"
    case "$_override_invalid" in
      missing-name) printf 'spec: {snapshot: test}\n' ;;
      mismatched-name) printf 'metadata: {name: other}\nspec: {snapshot: test}\n' ;;
      empty-snapshot) printf 'metadata: {name: %s}\nspec: {snapshot: ""}\n' "$_override_expected" ;;
      missing-snapshot) printf 'metadata: {name: %s}\n' "$_override_expected" ;;
    esac > "$_override_yaml"
    _UPDATE_STEP_CALLS=()
    override_exit=0
    handle_step_override "0.99.1" "$_override_step" "complete" "FAKE-123" 2>"$_override_fixture/stderr" || override_exit=$?
    assert_eq "$_override_step rejects $_override_invalid" "$override_exit" "1"
    assert_eq "$_override_step $_override_invalid skips update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"
    assert_contains "$_override_step $_override_invalid names the invalid file" "$(cat "$_override_fixture/stderr")" "$_override_yaml"
  done

  # A different patch's YAML cannot stand in for the requested release.
  _UPDATE_STEP_CALLS=()
  override_exit=0
  handle_step_override "0.99.2" "$_override_step" "complete" "FAKE-123" 2>"$_override_fixture/stderr" || override_exit=$?
  assert_eq "$_override_step --complete without matching YAML exits 1" "$override_exit" "1"
  assert_eq "$_override_step --complete without matching YAML skips update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"
  _override_error=$(cat "$_override_fixture/stderr")
  assert_contains "$_override_step missing YAML error names expected path" "$_override_error" \
    "$_override_dir/submariner-0-99-2-$_override_type-*.yaml"
  assert_contains "$_override_step missing YAML error gives recovery steps" "$_override_error" \
    "update your checkout or generate the release"
  assert_contains "$_override_step missing YAML error covers apply and wait" "$_override_error" \
    "apply it and wait for Released=True before retrying --complete $_override_step"
done
GIT_ROOT="$_override_orig_git_root"
rm -rf "$_override_fixture"
eval "$_orig_snapshot_step_data"

# Fix 5: --refresh cascade tests
# 18f: --refresh on a step calls update_step exactly once (no cascade;
# cascade was removed in 56351b6 to avoid Jira noise and dangerous resets).
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "bundleShas" "in_progress" "FAKE-123" 2>/dev/null
assert_eq "no-cascade: bundleShas refresh is exactly 1 call" \
  "${#_UPDATE_STEP_CALLS[@]}" "1"
assert_eq "no-cascade: bundleShas refresh records correct args" \
  "${_UPDATE_STEP_CALLS[0]}" "0.99.1|bundleShas|in_progress|{}|FAKE-123"

# 18g: --complete also calls update_step exactly once.
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "bundleShas" "complete" "FAKE-123" 2>/dev/null
assert_eq "no-cascade: --complete is exactly 1 call" \
  "${#_UPDATE_STEP_CALLS[@]}" "1"

# bundleShas completion preserves the rebuild baseline without changing the
# shipping snapshot used by snapshot_step_data and the staleness rules.
_completion_log=$(mktemp)
for _override_data in \
  '{"sourceSnapshot":"snap-source","version":"0.99.1"}' \
  '{"sourceSnapshot":"snap-source","snapshot":"snap-shipping","version":"0.99.1"}' \
  '{"sourceSnapshot":null,"snapshot":"snap-shipping","version":"0.99.1"}' \
  '{"snapshot":"snap-legacy"}' '{}'; do
  get_step() { jq -cn --argjson data "$_override_data" '{data:$data}'; }
  _UPDATE_STEP_CALLS=()
  handle_step_override "0.99.1" "bundleShas" "complete" "FAKE-123" 2>"$_completion_log"
  if jq -e '.snapshot' <<< "$_override_data" >/dev/null; then
    assert_eq "known shipping snapshot needs no stale-results warning" \
      "$(grep -cF 'will not be flagged stale' "$_completion_log" || true)" 0
  else
    assert_contains "missing shipping snapshot warns about earlier results" "$(cat "$_completion_log")" \
      "earlier stage and QE results will not be flagged stale"
    assert_contains "missing shipping snapshot explains how to record it" "$(cat "$_completion_log")" \
      "bundle SHA update after the rebuild"
  fi
  _override_result=$(cut -d '|' -f4 <<< "${_UPDATE_STEP_CALLS[0]}")
  assert_eq "bundleShas --complete explicitly records the source key ($_override_data)" \
    "$(jq 'has("sourceSnapshot")' <<< "$_override_result")" true
  assert_eq "bundleShas --complete keeps source or records none ($_override_data)" \
    "$(jq -c '.sourceSnapshot' <<< "$_override_result")" \
    "$(jq -c '.sourceSnapshot // null' <<< "$_override_data")"
  assert_eq "bundleShas --complete keeps shipping snapshot ($_override_data)" \
    "$(jq -r '.snapshot // empty' <<< "$_override_result")" \
    "$(jq -r '.snapshot // empty' <<< "$_override_data")"
  _UPDATE_STEP_CALLS=()
  handle_step_override "0.99.1" "bundleShas" "in_progress" "FAKE-123" 2>/dev/null
  assert_eq "bundleShas --refresh clears source ($_override_data)" \
    "${_UPDATE_STEP_CALLS[0]}" '0.99.1|bundleShas|in_progress|{}|FAKE-123'
done
rm -f "$_completion_log"

# get_step runs in a command substitution, so record reads in a file.
_override_reads=$(mktemp)
get_step() {
  local first_read=false
  [ -s "$_override_reads" ] || first_read=true
  echo "$2" >> "$_override_reads"
  [ "$first_read" = false ] || return 1
  echo '{"data":{"snapshot":"snap-shipping","sourceSnapshot":"snap-source"}}'
}
_UPDATE_STEP_CALLS=()
if handle_step_override "0.99.1" "bundleShas" "complete" "FAKE-123" 2>/dev/null; then
  assert_eq "bundleShas --complete preserves shipping snapshot after a failed read" \
    "${_UPDATE_STEP_CALLS[0]:-}" \
    '0.99.1|bundleShas|complete|{"snapshot":"snap-shipping","sourceSnapshot":"snap-source"}|FAKE-123'
else
  assert_eq "bundleShas --complete skips the write on a failed read" "${#_UPDATE_STEP_CALLS[@]}" "0"
  assert_eq "bundleShas --complete stops after one failed read" "$(cat "$_override_reads")" "bundleShas"
fi
rm -f "$_override_reads"
eval "$_orig_get_step_override"

# 18h: --refresh on a leaf step also produces exactly 1 call.
_UPDATE_STEP_CALLS=()
handle_step_override "0.99.1" "fbcProdUrls" "in_progress" "FAKE-123" 2>/dev/null
assert_eq "no-cascade: fbcProdUrls (leaf) is exactly 1 call" \
  "${#_UPDATE_STEP_CALLS[@]}" "1"

get_step() { echo '{}'; }
_FAIL_OVERRIDE_WRITE=true
for _override_action in complete in_progress; do
  override_exit=0
  _override_output=$(handle_step_override "0.99.1" "bundleShas" "$_override_action" "FAKE-123" 2>&1) || override_exit=$?
  assert_eq "bundleShas $_override_action fails on Jira write error" "$override_exit" 1
  assert_contains "bundleShas $_override_action reports the write failure" "$_override_output" "Could not record bundleShas as $_override_action in Jira"
  assert_eq "bundleShas $_override_action does not report success on write failure" \
    "$(grep -cF "Step 'bundleShas' marked as" <<< "$_override_output" || true)" 0
done
eval "$_orig_get_step_override"

# Restore original update_step
eval "$_orig_update_step"

echo ""
echo "=== Step Verifier Tests ==="

# 19: STEP_VERIFIER map has entries for createBranches and upstreamRelease
assert_eq "createBranches has verifier" "${STEP_VERIFIER[createBranches]}" "verify_createBranches"
assert_eq "upstreamRelease has verifier" "${STEP_VERIFIER[upstreamRelease]}" "verify_upstreamRelease"

# 20: Steps with/without verifiers
assert_eq "ecFixes has verifier" "${STEP_VERIFIER[ecFixes]}" "verify_ecFixes"
assert_eq "fbcProdUrls has verifier" "${STEP_VERIFIER[fbcProdUrls]}" "verify_fbcProdUrls"
assert_eq "cveFixes has verifier" "${STEP_VERIFIER[cveFixes]}" "verify_cveFixes"
assert_eq "qeValidation has no verifier" "${STEP_VERIFIER[qeValidation]:-}" ""
assert_eq "componentStage has no verifier" "${STEP_VERIFIER[componentStage]:-}" ""

echo ""
echo "=== Verifier Evidence Tests ==="

# Verifiers must emit the evidence they checked on stdout so the conductor can
# record it as STEP_DATA (feeding snapshot-staleness rules + tracker legibility).

# Stub gh: verify_ecFixes probes fix-tekton-tasks PRs in 6 repos via gh. Left real, each call
# does ~9s of live network lookups and the result depends on GitHub state. Empty list = no PRs.
gh() { echo '[[]]'; }

# 21: verify_ecFixes emits {snapshot,version} for the latest EC-passing snapshot
_orig_oc=$(declare -f oc 2>/dev/null || echo "")
_OC_SNAPSHOTS=''
complete_ec_fixture() {
  jq '.items |= map(.spec.application //= "submariner-0-99" |
    .metadata.labels["pac.test.appstudio.openshift.io/original-prname"] //= "component-on-push" |
    .status.conditions = [
    {type:"AppStudioIntegrationStatus",status:"True",reason:"Finished"},
    {type:"AppStudioTestSucceeded",status:"True",reason:"Passed"}] |
    .metadata.annotations["test.appstudio.openshift.io/status"] |=
      (fromjson | map(.completionTime = "2026-10-12T12:00:00Z") | tojson))'
}
oc() { case "$1" in whoami) return 0 ;; get) printf '%s' "$_OC_SNAPSHOTS" | complete_ec_fixture ;; *) return 0 ;; esac; }
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-abc123","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes verified (exit 0)" "$ec_exit" "0"
assert_eq "verify_ecFixes emits snapshot+version" "$ec_out" \
  '{"snapshot":"submariner-0-99-abc123","version":"0.99.1","prs":null}'

# EC repairs can exist in only one repo, on a retry branch, while the other
# repos have no PR. Old passing snapshots must not bypass that pending repair.
_ec_pages='[[{"state":"open","head":{"ref":"fix-tekton-tasks-0.99-v2"},"base":{"ref":"release-0.99"},"html_url":"https://example.com/repair/2"}]]'
gh() {
  case "$*" in
    *submariner-io/submariner-operator/pulls*) printf '%s' "$_ec_pages" ;;
    *) echo '[[]]' ;;
  esac
}
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "EC guard: single-repo suffixed repair blocks old snapshot" "$ec_exit" "3"
assert_contains "EC guard: pending URL retained" "$ec_out" "https://example.com/repair/2"
_ec_pages='[[],[{"state":"open","head":{"ref":"fix-tekton-tasks-0.99"},"base":{"ref":"release-0.99"},"html_url":"https://example.com/repair/3"}]]'
ec_exit=0; ec_out=$(_verify_ec_open_prs "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "EC guard: reads later PR pages" "$ec_exit" "3"
for _ec_branch in fix-tekton-tasks-0.99.1 fix-tekton-tasks-0.99.2 fix-tekton-tasks-0.99.1-extra; do
  _ec_pages=$(jq -cn --arg branch "$_ec_branch" '[[{state:"open",head:{ref:$branch},base:{ref:"release-0.99"},html_url:"https://example.com/repair/patch"}]]')
  ec_exit=0; ec_out=$(_verify_ec_open_prs "0.99.1" 2>/dev/null) || ec_exit=$?
  _ec_want=0
  [ "$_ec_branch" != fix-tekton-tasks-0.99.1 ] || _ec_want=3
  assert_eq "EC guard: requested patch matching ($_ec_branch)" "$ec_exit" "$_ec_want"
done
_ec_pages='[[{"state":"open","head":{"ref":"fix-tekton-tasks-0.99-v2-extra"},"base":{"ref":"release-0.99"},"html_url":"https://example.com/unrelated"},{"state":"open","head":{"ref":"fix-tekton-tasks-0.99"},"base":{"ref":"release-0.98"},"html_url":"https://example.com/wrong-base"}]]'
ec_exit=0; ec_out=$(_verify_ec_open_prs "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "EC guard: ignores unrelated suffix and base" "$ec_exit" "0"
assert_eq "EC guard: no pending output for unrelated work" "$ec_out" ""
for _ec_pages in '{}' '[{}]' '[[{"state":"open"}]]' 'not-json'; do
  ec_exit=0; ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
  assert_eq "EC guard: malformed response fails closed ($_ec_pages)" "$ec_exit" "2"
  assert_eq "EC guard: malformed response emits no completion evidence" "$ec_out" ""
done
gh() { return 1; }
ec_exit=0; ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "EC guard: query failure fails closed" "$ec_exit" "2"
assert_eq "EC guard: query failure emits no completion evidence" "$ec_out" ""
# Assert FBC uses its real main branch rather than the component release branch.
gh() {
  case "$*" in
    *stolostron/submariner-operator-fbc/pulls?state=open\&base=main\&*)
      echo '[[{"state":"open","head":{"ref":"fix-tekton-tasks-0.99-v10"},"base":{"ref":"main"},"html_url":"https://example.com/fbc/10"}]]' ;;
    *) echo '[[]]' ;;
  esac
}
ec_exit=0; ec_out=$(_verify_ec_open_prs "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "EC guard: FBC main retry branch blocks" "$ec_exit" "3"
gh() { echo '[[]]'; }

# 22a: fallback path must reject PR builds. The only EC-passing snapshot is a
# pull_request build (not a real main-branch build), so verify must decline —
# exit 1, no output. Guards the event-type filter in the fallback selector.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-prbuild","labels":{"pac.test.appstudio.openshift.io/event-type":"pull_request"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes rejects PR-event snapshot as unavailable (exit 2)" "$ec_exit" "2"
assert_eq "verify_ecFixes PR-event → no output" "$ec_out" ""

# 22a2: with both a PR build and an older push build EC-passing, the push one
# must be selected (PR builds are filtered out, not merely deprioritized).
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-push-old","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}},{"metadata":{"name":"submariner-0-99-pr-new","labels":{"pac.test.appstudio.openshift.io/event-type":"pull_request"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes picks push over newer PR build (exit 0)" "$ec_exit" "0"
assert_eq "verify_ecFixes selects the push snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-push-old","version":"0.99.1","prs":null}'

# 22a3/22a4: the accepted main-branch event set is push OR incoming OR
# retest-all-comment. Cover the two non-push types so dropping either clause
# from the selector fails a test (push + pull_request already covered above).
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-incoming","labels":{"pac.test.appstudio.openshift.io/event-type":"incoming"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes accepts incoming-event snapshot (exit 0)" "$ec_exit" "0"
assert_eq "verify_ecFixes selects the incoming snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-incoming","version":"0.99.1","prs":null}'

_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-retest","labels":{"pac.test.appstudio.openshift.io/event-type":"retest-all-comment"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes accepts retest-all-comment snapshot (exit 0)" "$ec_exit" "0"
assert_eq "verify_ecFixes selects the retest snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-retest","version":"0.99.1","prs":null}'

# 22b-e: with a tracker, verify_ecFixes checks EC on the *bundleShas* snapshot
# (reconcilable rule) instead of the latest EC-passing one.
_orig_get_step_ec=$(declare -f get_step)
# 22b: bundleShas snapshot present + EC passed → records that exact snapshot
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-BBB","annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
get_step() { echo '{"status":"complete","data":{"snapshot":"submariner-0-99-BBB"}}'; }
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes (tracker) verifies bundleShas snapshot" "$ec_exit" "0"
assert_eq "verify_ecFixes (tracker) records bundleShas snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-BBB","version":"0.99.1","prs":null}'

# 22d: bundleShas snapshot absent from the snapshot list → return 1 (can't verify).
# The list DOES contain a valid fallback snapshot (push + EC-passing), so a
# regression that ignored the tracker ($2) would wrongly succeed via the fallback
# path — this asserts exit 1 AND empty output to catch that.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-abc123","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
get_step() { echo '{"status":"complete","data":{"snapshot":"submariner-0-99-MISSING"}}'; }
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes (tracker) missing bundleShas snapshot → exit 2" "$ec_exit" "2"
assert_eq "verify_ecFixes (tracker) missing snapshot → no output" "$ec_out" ""

# 22e: tracker set but bundleShas has no snapshot yet → falls back to latest EC-passing
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-abc123","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
get_step() { echo '{"status":"complete","data":{}}'; }
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes (tracker, no bundleShas snapshot) falls back" "$ec_exit" "0"
assert_eq "verify_ecFixes fallback records latest EC-passing" "$ec_out" \
  '{"snapshot":"submariner-0-99-abc123","version":"0.99.1","prs":null}'

# 22f: FAILED bundleShas read (get_step non-zero) must NOT fall back to the
# latest snapshot — that would verify/record EC against the wrong build. A valid
# fallback snapshot is present, so a regression that ignored the read failure
# would wrongly succeed via fallback; this asserts exit 1 AND no output.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-abc123","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestPassed\"}]"}}}]}'
get_step() { return 1; }
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "verify_ecFixes (tracker) failed bundleShas read → exit 2" "$ec_exit" "2"
assert_eq "verify_ecFixes (tracker) failed read → no output (no wrong-snapshot fallback)" "$ec_out" ""
get_step() { echo invalid; }
ec_exit=0; ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "malformed candidate data is a precondition failure" "$ec_exit" 2
_OC_SNAPSHOTS='{"items":null}'
oc() { case "$1" in get) printf '%s' "$_OC_SNAPSHOTS" ;; *) return 0 ;; esac; }
get_step() { echo '{}'; }
ec_exit=0; ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "malformed snapshot list is a precondition failure" "$ec_exit" 2
# Restore a completed retained-marker fixture for the shared EC reader tests.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-BBB","annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"BuildPLRInProgress\"}]"}}}]}'

_OC_SNAPSHOTS=$(printf '%s' "$_OC_SNAPSHOTS" | complete_ec_fixture | jq 'del(.items[0].status)')
ec_exit=0; ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "unfinished EC evidence cannot dispatch a repair" "$ec_exit" 2
oc() { case "$1" in whoami) return 0 ;; get) printf '%s' "$_OC_SNAPSHOTS" | complete_ec_fixture ;; *) return 0 ;; esac; }

eval "$_orig_get_step_ec"

# 22g: EC failed (fallback) → stderr names the snapshot and status; stdout empty.
# Confirms that when the conductor stops at ecFixes the operator can read the
# diagnostic without querying oc manually.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-abc123","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestFailed\"}]"}}}]}'
ec_exit=0 _ec_err_tmp=$(mktemp)
ec_out=$(verify_ecFixes "0.99.1" 2>"$_ec_err_tmp") || ec_exit=$?
ec_diag=$(cat "$_ec_err_tmp"); rm -f "$_ec_err_tmp"
assert_eq "22g: fallback EC-failed stdout still empty" "$ec_out" ""
assert_eq "22g: fallback EC-failed exit 1" "$ec_exit" "1"
assert_contains "22g: fallback EC-failed stderr names snapshot" "$ec_diag" "submariner-0-99-abc123"
assert_contains "22g: fallback EC-failed stderr shows status" "$ec_diag" "TestFailed"

# 22h: EC failed on bundleShas snapshot → stderr names that snapshot + status.
get_step() { echo '{"status":"complete","data":{"snapshot":"submariner-0-99-BBB"}}'; }
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-BBB","annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"TestFailed\"}]"}}}]}'
ec_exit=0 _ec_err_tmp=$(mktemp)
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>"$_ec_err_tmp") || ec_exit=$?
ec_diag=$(cat "$_ec_err_tmp"); rm -f "$_ec_err_tmp"
assert_eq "22h: target EC-failed stdout still empty" "$ec_out" ""
assert_eq "22h: target EC-failed exit 1" "$ec_exit" "1"
assert_contains "22h: target EC-failed stderr names snapshot" "$ec_diag" "submariner-0-99-BBB"
assert_contains "22h: target EC-failed stderr shows status" "$ec_diag" "TestFailed"

# 22i: no qualifying snapshot → stderr says so; stdout empty.
_OC_SNAPSHOTS='{"items":[]}'
ec_exit=0 _ec_err_tmp=$(mktemp)
ec_out=$(verify_ecFixes "0.99.1" 2>"$_ec_err_tmp") || ec_exit=$?
ec_diag=$(cat "$_ec_err_tmp"); rm -f "$_ec_err_tmp"
assert_eq "22i: no snapshot stdout empty" "$ec_out" ""
assert_eq "22i: no snapshot exit 2" "$ec_exit" "2"
assert_contains "22i: no snapshot stderr mentions prefix" "$ec_diag" "submariner-0-99-"

# 22k: BuildPLRInProgress is a normal Konflux status (the pipeline run record
# lags the annotation) and must be treated as passing, not a failure. Fallback
# path: latest push snapshot with EC=BuildPLRInProgress → exit 0, records it.
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-inprog","labels":{"pac.test.appstudio.openshift.io/event-type":"push"},"annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"BuildPLRInProgress\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" 2>/dev/null) || ec_exit=$?
assert_eq "22k: fallback BuildPLRInProgress treated as pass (exit 0)" "$ec_exit" "0"
assert_eq "22k: fallback BuildPLRInProgress records snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-inprog","version":"0.99.1","prs":null}'

# 22l: same rule on the tracker/bundleShas path → BuildPLRInProgress passes.
get_step() { echo '{"status":"complete","data":{"snapshot":"submariner-0-99-BBB"}}'; }
_OC_SNAPSHOTS='{"items":[{"metadata":{"name":"submariner-0-99-BBB","annotations":{"test.appstudio.openshift.io/status":"[{\"scenario\":\"submariner-enterprise-contract\",\"status\":\"BuildPLRInProgress\"}]"}}}]}'
ec_exit=0
ec_out=$(verify_ecFixes "0.99.1" "FAKE-123" 2>/dev/null) || ec_exit=$?
assert_eq "22l: tracker BuildPLRInProgress treated as pass (exit 0)" "$ec_exit" "0"
assert_eq "22l: tracker BuildPLRInProgress records bundleShas snapshot" "$ec_out" \
  '{"snapshot":"submariner-0-99-BBB","version":"0.99.1","prs":null}'

eval "$_orig_get_step_ec"

ready_ec=$(printf '%s' "$_OC_SNAPSHOTS" | complete_ec_fixture | jq '.items[0]')
assert_eq "completed retained EC marker accepted" "$(printf '%s' "$ready_ec" | _ec_status_from_snap)" BuildPLRInProgress
for mutation in 'del(.status)' '.status.conditions[0].reason="InProgress"' '.status.conditions[1].status="False"' '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | map(del(.completionTime)) | tojson)'; do
  assert_eq "unfinished EC rejected: $mutation" "$(jq "$mutation" <<< "$ready_ec" | _ec_status_from_snap)" not-finished
done
assert_eq "completed EC warning accepted" "$(jq '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | map(.status="TestWarning") | tojson)' <<< "$ready_ec" | _ec_status_from_snap)" TestWarning

# Fix 2b: verify_ecFixes precondition cases → exit 2 (not exit 1)
# 22j: oc not installed → exit 2 with diagnostic; stdout empty
_orig_command=$(declare -f command 2>/dev/null || echo "")
command() { if [ "$1" = "-v" ] && [ "$2" = "oc" ]; then return 1; fi; builtin command "$@"; }
ec_exit=0 _ec_err_tmp=$(mktemp)
ec_out=$(verify_ecFixes "0.99.1" 2>"$_ec_err_tmp") || ec_exit=$?
ec_diag=$(cat "$_ec_err_tmp"); rm -f "$_ec_err_tmp"
assert_eq "verify_ecFixes oc not installed → exit 2" "$ec_exit" "2"
assert_eq "verify_ecFixes oc not installed → stdout empty" "$ec_out" ""
assert_contains "verify_ecFixes oc not installed → stderr mentions oc" "$ec_diag" "oc not installed"
[ -n "$_orig_command" ] && eval "$_orig_command" || unset -f command

# 22k: oc installed but not logged in → exit 2 with login hint; stdout empty
oc() { case "$1" in whoami) return 1 ;; get) echo "$_OC_SNAPSHOTS" ;; *) return 0 ;; esac; }
ec_exit=0 _ec_err_tmp=$(mktemp)
ec_out=$(verify_ecFixes "0.99.1" 2>"$_ec_err_tmp") || ec_exit=$?
ec_diag=$(cat "$_ec_err_tmp"); rm -f "$_ec_err_tmp"
assert_eq "verify_ecFixes not logged in → exit 2" "$ec_exit" "2"
assert_eq "verify_ecFixes not logged in → stdout empty" "$ec_out" ""
assert_contains "verify_ecFixes not logged in → stderr mentions login" "$ec_diag" "Not logged in"

[ -n "$_orig_oc" ] && eval "$_orig_oc" || unset -f oc

# 23/24: verify_createBranches / verify_upstreamRelease emit git evidence
# Mock _git_ls_remote (the thin wrapper in lib/upstream-tags.sh) rather than git itself
# so that the timeout 30 prefix in the real function does not bypass the mock.
_orig_git_ls_remote=$(declare -f _git_ls_remote 2>/dev/null || echo "")
_MOCK_LSREMOTE=''
_MOCK_GIT_RC=0
_git_ls_remote() { echo "$_MOCK_LSREMOTE"; return "$_MOCK_GIT_RC"; }

_MOCK_LSREMOTE=$'cafe123\trefs/heads/release-0.99'
cb_exit=0
cb_out=$(verify_createBranches "0.99.1" 2>/dev/null) || cb_exit=$?
assert_eq "verify_createBranches verified (exit 0)" "$cb_exit" "0"
assert_eq "verify_createBranches emits branch+sha" "$cb_out" \
  '{"branch":"release-0.99","operatorSha":"cafe123"}'

# Branch absent → return 1 with NO stdout (failure contract; mirrors upstreamRelease below).
_MOCK_LSREMOTE=''
cb_exit=0
cb_out=$(verify_createBranches "0.99.1" 2>/dev/null) || cb_exit=$?
assert_eq "verify_createBranches branch absent (exit 1)" "$cb_exit" "1"
assert_eq "verify_createBranches no output when absent" "$cb_out" ""

# Fix 2a: ls-remote failure → exit 2 (precondition, not step failure)
_MOCK_GIT_RC=128
_MOCK_LSREMOTE=''
cb_exit=0 _cb_err_tmp=$(mktemp)
cb_out=$(verify_createBranches "0.99.1" 2>"$_cb_err_tmp") || cb_exit=$?
cb_diag=$(cat "$_cb_err_tmp"); rm -f "$_cb_err_tmp"
assert_eq "verify_createBranches ls-remote fails → exit 2" "$cb_exit" "2"
assert_eq "verify_createBranches ls-remote fails → stdout empty" "$cb_out" ""
assert_contains "verify_createBranches ls-remote fails → stderr mentions exit code" "$cb_diag" "ls-remote failed"
_MOCK_GIT_RC=0

_MOCK_LSREMOTE=$'deadbeef\trefs/tags/v0.99.1'
ur_exit=0
ur_out=$(verify_upstreamRelease "0.99.1" 2>/dev/null) || ur_exit=$?
assert_eq "verify_upstreamRelease verified (exit 0)" "$ur_exit" "0"
assert_eq "verify_upstreamRelease emits tag+sha" "$ur_out" \
  '{"tag":"v0.99.1","operatorSha":"deadbeef"}'

_MOCK_LSREMOTE=''
ur_exit=0
ur_out=$(verify_upstreamRelease "0.99.1" 2>/dev/null) || ur_exit=$?
assert_eq "verify_upstreamRelease not tagged (exit 1)" "$ur_exit" "1"
assert_eq "verify_upstreamRelease no output when absent" "$ur_out" ""

# Fix 2a: ls-remote failure → exit 2 (precondition, not step failure)
_MOCK_GIT_RC=128
ur_exit=0 _ur_err_tmp=$(mktemp)
ur_out=$(verify_upstreamRelease "0.99.1" 2>"$_ur_err_tmp") || ur_exit=$?
ur_diag=$(cat "$_ur_err_tmp"); rm -f "$_ur_err_tmp"
assert_eq "verify_upstreamRelease ls-remote fails → exit 2" "$ur_exit" "2"
assert_eq "verify_upstreamRelease ls-remote fails → stdout empty" "$ur_out" ""
assert_contains "verify_upstreamRelease ls-remote fails → stderr mentions exit code" "$ur_diag" "ls-remote failed"
_MOCK_GIT_RC=0

[ -n "$_orig_git_ls_remote" ] && eval "$_orig_git_ls_remote" || unset -f _git_ls_remote

# Production URL completion requires one exact bundle entry and immutable image
# in canonical upstream main, read at the freshly resolved commit.
_orig_fbc_gh=$(declare -f gh 2>/dev/null || echo "")
printf -v _fbc_digest '%064d' 1
_fbc_image="registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:$_fbc_digest"
printf -v _fbc_revision '%040d' 2
_fbc_expected=$(jq -cn --arg image "$_fbc_image" --arg revision "$_fbc_revision" \
  '{bundleImage:$image,version:"0.99.1",templateRevision:$revision}')
_fbc_template=$(jq -n --arg image "$_fbc_image" \
  '{entries:[{schema:"olm.bundle",name:"submariner.v0.99.1",image:$image}]}')
_fbc_ref_rc=0 _fbc_template_rc=0
gh() {
  case "$*" in
    'api repos/stolostron/submariner-operator-fbc/commits/main --jq .sha')
      [ "$_fbc_ref_rc" -eq 0 ] || return "$_fbc_ref_rc"
      printf '%s\n' "$_fbc_revision" ;;
    "api -H Accept: application/vnd.github.raw+json repos/stolostron/submariner-operator-fbc/contents/catalog-template.yaml?ref=$_fbc_revision")
      [ "$_fbc_template_rc" -eq 0 ] || return "$_fbc_template_rc"
      printf '%s\n' "$_fbc_template" ;;
    *) return 99 ;;
  esac
}
_fbcprod_case() {
  local edit="$1" out rc=0
  case "$edit" in
    malformed) _fbc_template='entries: [' ;;
    empty) _fbc_template='' ;;
    multiple-documents) _fbc_template=$'entries: []\n---\nentries: []\n' ;;
    *) _fbc_template=$(jq -n --arg image "$_fbc_image" \
      '{entries:[{schema:"olm.bundle",name:"submariner.v0.99.1",image:$image}]}' |
      jq "$edit") ;;
  esac
  out=$(verify_fbcProdUrls 0.99.1 2>/dev/null) || rc=$?
  printf '%s|%s' "$rc" "$out"
}
for edit in '.' '.entries = [{schema:"olm.channel",name:"stable-0.99",entries:[{name:"submariner.v0.99.1"}]}, (.entries[0] | .name="submariner.v0.99.1-0.123.p")] + .entries'; do
  assert_eq "production URL: exact GA bundle past decoys" "$(_fbcprod_case "$edit")" "0|$_fbc_expected"
done
for edit in \
  '.entries[0].name="submariner.v0x99y1"' \
  '.entries[0].image="example.invalid/registry.redhat.io/bundle:unpublished"' \
  '.entries[0].image |= sub("registry.redhat.io";"registry.redhat.io.example.invalid")' \
  '.entries[0].image |= sub("registry.redhat.io";"quay.io")' \
  '.entries[0].image |= sub("submariner-operator-bundle";"another-bundle")' \
  '.entries[0].image="registry.redhat.io/rhacm2/submariner-operator-bundle:latest"' \
  '.entries[0].image="registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:abc"' \
  '.entries += .entries' \
  '.entries += [.entries[0] | .image="quay.io/temp/bundle:latest"]' \
  '.entries[0].schema="olm.channel"' '.entries=[]'; do
  assert_eq "production URL rejects $edit" "$(_fbcprod_case "$edit")" '1|'
done
for edit in malformed empty multiple-documents '{}' '.entries=["invalid"]'; do
  assert_eq "production URL: unreadable evidence $edit" "$(_fbcprod_case "$edit")" '2|'
done

for failure in ref-query bad-revision template-query; do
  fp_result=$(
    case "$failure" in
      ref-query) _fbc_ref_rc=1 ;;
      bad-revision) _fbc_revision=not-a-commit ;;
      template-query) _fbc_template_rc=1 ;;
    esac
    fp_exit=0
    fp_out=$(verify_fbcProdUrls 0.99.1 2>/dev/null) || fp_exit=$?
    printf '%s|%s' "$fp_exit" "$fp_out"
  )
  assert_eq "production URL: failed upstream evidence stays unknown ($failure)" "$fp_result" '2|'
done

# Local conversions cannot certify completion, and even a dirty/stale local
# checkout cannot hide a published upstream conversion. Neither check edits it.
_fbc_local_case() {
  local state="$1" fbc_dir before after out rc
  fbc_dir=$(mktemp -d)
  git -C "$fbc_dir" init -q
  git -C "$fbc_dir" config user.name 'Autorelease Test'
  git -C "$fbc_dir" config user.email 'autorelease-test@example.invalid'
  git -C "$fbc_dir" config commit.gpgsign false
  printf 'original\n' > "$fbc_dir/work"
  if [ "$state" != untracked ]; then
    printf 'entries: []\n' > "$fbc_dir/catalog-template.yaml"
  fi
  git -C "$fbc_dir" add .
  git -C "$fbc_dir" commit -qm initial
  if [ "$state" != stale ]; then
    printf '%s\n' "$_fbc_template" > "$fbc_dir/catalog-template.yaml"
  fi
  if [ "$state" = unpushed ]; then
    git -C "$fbc_dir" add catalog-template.yaml
    git -C "$fbc_dir" commit -qm 'Unpublished conversion'
  fi
  printf 'staged\n' > "$fbc_dir/work"
  git -C "$fbc_dir" add work
  printf 'unstaged\n' >> "$fbc_dir/work"
  printf 'preserve\n' > "$fbc_dir/untracked"
  before=$(git -C "$fbc_dir" status --porcelain --untracked-files=all;
    git -C "$fbc_dir" rev-parse HEAD;
    git -C "$fbc_dir" diff --cached;
    sha256sum "$fbc_dir"/{catalog-template.yaml,work,untracked})

  local _fbc_template='entries: []'
  rc=0
  out=$(FBC_REPO="$fbc_dir" verify_fbcProdUrls 0.99.1 2>/dev/null) || rc=$?
  assert_eq "production URL: upstream stage stays pending with $state local work" "$rc|$out" '1|'
  _fbc_template=$(printf 'entries:\n- image: %s\n  schema: olm.bundle\n  name: submariner.v0.99.1\n' "$_fbc_image")
  rc=0
  out=$(FBC_REPO="$fbc_dir" verify_fbcProdUrls 0.99.1 2>/dev/null) || rc=$?
  assert_eq "production URL: upstream conversion passes with $state local work" "$rc|$out" "0|$_fbc_expected"
  after=$(git -C "$fbc_dir" status --porcelain --untracked-files=all;
    git -C "$fbc_dir" rev-parse HEAD;
    git -C "$fbc_dir" diff --cached;
    sha256sum "$fbc_dir"/{catalog-template.yaml,work,untracked})
  assert_eq "production URL: $state local work is preserved" "$after" "$before"
  rm -rf "$fbc_dir"
}
for local_state in untracked dirty unpushed stale; do
  _fbc_local_case "$local_state"
done
# Published conversion verification does not require a local checkout.
fp_exit=0
fp_out=$(FBC_REPO="/nonexistent/fbc-repo-$$" verify_fbcProdUrls 0.99.1 2>/dev/null) || fp_exit=$?
assert_eq 'production URL: upstream evidence needs no local checkout' "$fp_exit|$fp_out" "0|$_fbc_expected"
[ -n "$_orig_fbc_gh" ] && eval "$_orig_fbc_gh" || unset -f gh

echo ""
echo "=== snapshot_step_data Tests ==="

# snapshot_step_data pulls bundleShas's snapshot so downstream snapshot-rule steps
# have a comparable value; falls back to {} when unavailable.
_orig_get_step=$(declare -f get_step)
get_step() { echo '{"_t":"STEP_DATA","step":"bundleShas","status":"complete","data":{"snapshot":"submariner-0-99-xyz","version":"0.99.1"}}'; }
assert_eq "snapshot_step_data extracts bundleShas snapshot" \
  "$(snapshot_step_data 0.99.1 FAKE-123)" '{"snapshot":"submariner-0-99-xyz"}'
get_step() { echo ''; }
assert_eq "snapshot_step_data no bundleShas step → {}" \
  "$(snapshot_step_data 0.99.1 FAKE-123)" '{}'
get_step() { echo '{"_t":"STEP_DATA","step":"bundleShas","status":"complete","data":{}}'; }
assert_eq "snapshot_step_data bundleShas without snapshot → {}" \
  "$(snapshot_step_data 0.99.1 FAKE-123)" '{}'
# Failed tracker read (get_step non-zero) → still {} so the step completes, but
# warns to stderr instead of silently disabling staleness tracking.
get_step() { return 1; }
_ssd_out=$(snapshot_step_data 0.99.1 FAKE-123 2>/dev/null)
assert_eq "snapshot_step_data failed read → {} (step still completes)" "$_ssd_out" '{}'
_ssd_warn=$(snapshot_step_data 0.99.1 FAKE-123 2>&1 >/dev/null)
case "$_ssd_warn" in *degraded*) _ssd_warned=yes;; *) _ssd_warned=no;; esac
assert_eq "snapshot_step_data failed read warns to stderr" "$_ssd_warned" "yes"
eval "$_orig_get_step"

echo ""
echo "=== Release-YAML Step Classification Tests ==="

# 20b: release-YAML steps drive the "After apply/watch" trailer
assert_eq "componentStage is release-YAML" "${RELEASE_YAML_STEPS[componentStage]:-}" "1"
assert_eq "componentProd is release-YAML" "${RELEASE_YAML_STEPS[componentProd]:-}" "1"
assert_eq "fbcStageReleases is release-YAML" "${RELEASE_YAML_STEPS[fbcStageReleases]:-}" "1"
assert_eq "fbcProdReleases is release-YAML" "${RELEASE_YAML_STEPS[fbcProdReleases]:-}" "1"
# PR-based / non-YAML steps keep the "After PRs merge" trailer
assert_eq "bundleShas is not release-YAML" "${RELEASE_YAML_STEPS[bundleShas]:-}" ""
assert_eq "fbcCatalogUpdate is not release-YAML" "${RELEASE_YAML_STEPS[fbcCatalogUpdate]:-}" ""
assert_eq "releaseNotes is not release-YAML" "${RELEASE_YAML_STEPS[releaseNotes]:-}" ""

# classify_log_growth: maps per-step push-log growth to the flag name the main
# loop must set — the core b8d7e01 fix. It is the single source of truth for the
# dispatch (the conductor just does `printf -v "$flag" 1`), so asserting it here
# means a revert/mis-map of the classifier fails loudly.
assert_eq "classify: release-YAML step + growth → ran_release_yaml_step" \
  "$(classify_log_growth componentStage 0 10)" "ran_release_yaml_step"
assert_eq "classify: bundleShas + growth → ran_direct_push_step" \
  "$(classify_log_growth bundleShas 0 10)" "ran_direct_push_step"
assert_eq "classify: no growth → empty" \
  "$(classify_log_growth componentStage 10 10)" ""
assert_eq "classify: fbcProdReleases + growth → ran_release_yaml_step" \
  "$(classify_log_growth fbcProdReleases 5 99)" "ran_release_yaml_step"
assert_eq "classify: fbcCatalogUpdate + growth → ran_direct_push_step" \
  "$(classify_log_growth fbcCatalogUpdate 0 10)" "ran_direct_push_step"

# Drive the REAL dispatch mechanism the conductor uses (classify_log_growth
# echoes the flag name; printf -v sets it). A mixed run must end with all
# applicable flags set. The surrounding `[ -n ] && printf -v` guard is
# load-bearing under set -euo pipefail (printf -v "" exits 2 and aborts the
# conductor), so reaching the asserts at all proves it held.
# Steps are "name:before:after" tuples to allow per-step log sizes.
# bundleShas is now DIRECT_PUSH_STEPS (not PR), so use rpmLockfiles for PR arm.
ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
for _spec in "rpmLockfiles:0:10" "tektonTasks:10:10" "componentStage:10:20" "fbcCatalogUpdate:20:30"; do
  _step=${_spec%%:*}; _rest=${_spec#*:}; _before=${_rest%%:*}; _after=${_rest##*:}
  _growth_flag=$(classify_log_growth "$_step" "$_before" "$_after")
  [ -n "$_growth_flag" ] && printf -v "$_growth_flag" '%s' 1
done
assert_eq "dispatch: mixed run sets ran_pr_step" "$ran_pr_step" "1"
assert_eq "dispatch: mixed run sets ran_release_yaml_step" "$ran_release_yaml_step" "1"
assert_eq "dispatch: mixed run sets ran_direct_push_step" "$ran_direct_push_step" "1"

# print_pending_trailer: multiple block types can occur in one run, so multiple
# lines may print. 4-arg form adds direct-push trailer.
assert_eq "trailer: PR only" \
  "$(print_pending_trailer "1" "" "0.99.1")" \
  "After PRs merge, wait for Konflux to rebuild (~15-30 min), then re-run: /autorelease 0.99.1"
assert_eq "trailer: release-YAML only" \
  "$(print_pending_trailer "" "1" "0.99.1")" \
  "After apply/watch succeeds, re-run: /autorelease 0.99.1"
assert_eq "trailer: mixed (both) prints both lines" \
  "$(print_pending_trailer "1" "1" "0.99.1")" \
  "$(printf 'After PRs merge, wait for Konflux to rebuild (~15-30 min), then re-run: /autorelease 0.99.1\nAfter apply/watch succeeds, re-run: /autorelease 0.99.1')"
assert_eq "trailer: neither → generic fallback" \
  "$(print_pending_trailer "" "" "0.99.1")" \
  "After the actions above complete, re-run: /autorelease 0.99.1"
assert_eq "trailer: direct-push only" \
  "$(print_pending_trailer "" "" "0.99.1" "1")" \
  "After push + rebuild completes (~15-30 min), re-run: /autorelease 0.99.1"
assert_eq "trailer: direct-push + PR → both lines" \
  "$(print_pending_trailer "1" "" "0.99.1" "1")" \
  "$(printf 'After PRs merge, wait for Konflux to rebuild (~15-30 min), then re-run: /autorelease 0.99.1\nAfter push + rebuild completes (~15-30 min), re-run: /autorelease 0.99.1')"

# print_review_stop: a review step defers to the Pending Actions trailer whenever
# the run queued push/apply work (non-empty log) — including when an *earlier*
# chained auto step, not this review step, grew the log — and says "re-run now"
# only when nothing is pending. Keyed on log emptiness, matching the EXIT trailer
# so the two guidance lines never contradict each other.
_rev_log=$(mktemp)
assert_eq "review stop: empty push log → re-run now" \
  "$(print_review_stop "$_rev_log" "0.99.1")" \
  "  Review the output above, then re-run: /autorelease 0.99.1"
printf '\n  cd x\n  git push origin release-0.99\n' > "$_rev_log"
assert_eq "review stop: non-empty push log → defer to Pending Actions" \
  "$(print_review_stop "$_rev_log" "0.99.1")" \
  "  Review the output above, then complete the Pending Actions below."
rm -f "$_rev_log"

# print_propagation_note: names a failing step's immediate dependency (from
# STEP_DEPENDENCIES) so a raw "❌ failed" points at the likely propagation gap
# instead of a phantom bug. A single dep names one title; multiple deps list all;
# a dependency-less step prints nothing (its failure is never a propagation wait).
# (assert_contains is defined later, so exact-match with assert_eq here.)
assert_eq "propagation note: single dep names its title" \
  "$(print_propagation_note componentStage)" \
  "$(printf '%s\n%s' \
    "  If blocked on an earlier step, make sure the changes from" \
    "  Update bundle SHAs are pushed, merged, and rebuilt, then re-run.")"
assert_eq "propagation note: multi-dep lists all titles" \
  "$(print_propagation_note componentProd)" \
  "$(printf '%s\n%s' \
    "  If blocked on an earlier step, make sure the changes from" \
    "  QE testing, Component stage release, Release notes are pushed, merged, and rebuilt, then re-run.")"
assert_eq "propagation note: dependency-less step prints nothing" \
  "$(print_propagation_note rpmLockfiles)" ""

echo ""
echo "=== handle_close Tests ==="

# handle_close delegates to close_release_tracker (version + reason), exit 0
_orig_close=$(declare -f close_release_tracker)
_CLOSE_CALLS=()
close_release_tracker() { _CLOSE_CALLS+=("$1|$2"); return 0; }
close_exit=0
handle_close "0.99.1" "FAKE-123" 2>/dev/null || close_exit=$?
assert_eq "close: handle_close exit 0" "$close_exit" "0"
assert_eq "close: handle_close passes version" "${_CLOSE_CALLS[0]%%|*}" "0.99.1"
assert_eq "close: handle_close passes completion reason" "${_CLOSE_CALLS[0]#*|}" "Release 0.99.1 complete"
eval "$_orig_close"

echo ""
echo "=== _ec_status_from_snap Tests ==="

# Pure helper: extracts EC scenario status from a snapshot JSON object via stdin.

_mock_snap_json() {
  # $1=status — build a minimal snapshot JSON with one EC scenario result
  local status="$1"
  jq -cn --arg s "$status" '{
    metadata: {annotations: {"test.appstudio.openshift.io/status":
      ([{scenario:"enterprise-contract-0-21",status:$s}] | tojson)}}}'
}

assert_eq "_ec_status_from_snap: unfinished TestPassed rejected" \
  "$(printf '%s' "$(_mock_snap_json TestPassed)" | _ec_status_from_snap)" \
  "not-finished"

assert_eq "_ec_status_from_snap: TestFailed" \
  "$(printf '%s' "$(_mock_snap_json TestFailed)" | _ec_status_from_snap)" \
  "TestFailed"

assert_eq "_ec_status_from_snap: unfinished BuildPLRInProgress rejected" \
  "$(printf '%s' "$(_mock_snap_json BuildPLRInProgress)" | _ec_status_from_snap)" \
  "not-finished"

assert_eq "_ec_status_from_snap: missing annotation → no-ec-result" \
  "$(printf '%s' '{"metadata":{"annotations":{}}}' | _ec_status_from_snap)" \
  "no-ec-result"

assert_eq "_ec_status_from_snap: no EC scenario → no-ec-result" \
  "$(printf '%s' "$(_mock_snap_json TestPassed | jq '.metadata.annotations["test.appstudio.openshift.io/status"] = ([{scenario:"other-test",status:"TestPassed"}] | tojson)')" \
  | _ec_status_from_snap)" \
  "no-ec-result"

echo ""
echo "=== try_auto_verify Tests (gate/hint chaining decision) ==="

# The gate|hint dispatch arm delegates its auto-verify-and-chain decision to
# try_auto_verify (extracted so it is reachable outside the _AUTORELEASE_TESTING
# guard). These drive that helper directly with stubbed verifiers + update_step.
_orig_update_step3=$(declare -f update_step)
VERSION="0.99.1"
TRACKER="FAKE-123"

# Verifiers run inside a command substitution (a subshell), so they record
# invocation via a temp file rather than a variable (which wouldn't propagate).
_VCALL_FILE=$(mktemp)
_fake_verify_ok()    { echo x >>"$_VCALL_FILE"; echo '{"evidence":"x"}'; return 0; }
_fake_verify_empty() { echo x >>"$_VCALL_FILE"; return 0; }   # exit 0, no stdout
_fake_verify_fail()  { echo x >>"$_VCALL_FILE"; return 1; }
update_step() { _UPDATE_STEP_CALLS+=("$1|$2|$3|$4|$5"); }

# A: step with no verifier → don't chain, no write
declare -A verified_steps=()
_UPDATE_STEP_CALLS=()
tav_exit=0; try_auto_verify "componentStage" || tav_exit=$?
assert_eq "try_auto_verify: no verifier → exit 1" "$tav_exit" "1"
assert_eq "try_auto_verify: no verifier → no update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"

# B: verifier passes with evidence → chain, record STEP_DATA, mark quiet+tried
STEP_VERIFIER["faketest_ok"]="_fake_verify_ok"
declare -A verified_steps=()
_UPDATE_STEP_CALLS=(); : >"$_VCALL_FILE"; _AUTORELEASE_QUIET=""
tav_exit=0; try_auto_verify "faketest_ok" || tav_exit=$?
assert_eq "verifier passes → exit 0 (chain)" "$tav_exit" "0"
assert_eq "verifier passes → verifier invoked" "$(wc -l <"$_VCALL_FILE")" "1"
assert_eq "verifier passes → update_step complete+evidence" "${_UPDATE_STEP_CALLS[0]}" \
  '0.99.1|faketest_ok|complete|{"evidence":"x"}|FAKE-123'
assert_eq "verifier passes → marks verified_steps" "${verified_steps[faketest_ok]:-}" "1"
assert_eq "verifier passes → sets quiet" "$_AUTORELEASE_QUIET" "true"

# C: verifier passes but emits nothing → data defaults to {}
STEP_VERIFIER["faketest_empty"]="_fake_verify_empty"
declare -A verified_steps=()
_UPDATE_STEP_CALLS=()
tav_exit=0; try_auto_verify "faketest_empty" || tav_exit=$?
assert_eq "verifier empty stdout → exit 0" "$tav_exit" "0"
assert_eq "verifier empty stdout → data {}" "${_UPDATE_STEP_CALLS[0]}" \
  "0.99.1|faketest_empty|complete|{}|FAKE-123"

# A verified source step must not advance when required Jira writes fail.
_tav_writer=$(declare -f update_step)
update_step() { return 1; }
verified_steps=(); _AUTORELEASE_QUIET=""
tav_exit=0; try_auto_verify faketest_ok || tav_exit=$?
assert_eq "completion write failure stops advancement" "$tav_exit" 2
assert_eq "completion write failure does not silence next run" "$_AUTORELEASE_QUIET" ""
eval "$_tav_writer"

_tav_comment=$(declare -f _add_comment)
_tav_description=$(declare -f update_subtask_description)
_fake_verify_merged() { echo 'Merged https://example.com/repair/1'; }
STEP_VERIFIER[faketest_merged]=_fake_verify_merged
for _tav_failure in comment description; do
  _add_comment() { [ "$_tav_failure" != comment ]; }
  update_subtask_description() { [ "$_tav_failure" != description ]; }
  verified_steps=(); _UPDATE_STEP_CALLS=()
  tav_exit=0; try_auto_verify faketest_merged || tav_exit=$?
  assert_eq "merged evidence $_tav_failure failure stops advancement" "$tav_exit" 2
  assert_eq "merged evidence $_tav_failure failure leaves step incomplete" "${#_UPDATE_STEP_CALLS[@]}" 0
done
eval "$_tav_comment"
eval "$_tav_description"
unset 'STEP_VERIFIER[faketest_merged]'

# D: already tried this run → don't re-verify (the anti-infinite-loop guard)
STEP_VERIFIER["faketest_guard"]="_fake_verify_ok"
declare -A verified_steps=([faketest_guard]=1)
_UPDATE_STEP_CALLS=(); : >"$_VCALL_FILE"
tav_exit=0; try_auto_verify "faketest_guard" || tav_exit=$?
assert_eq "already-tried guard → exit 1" "$tav_exit" "1"
assert_eq "already-tried guard → verifier NOT re-invoked" "$(wc -l <"$_VCALL_FILE")" "0"
assert_eq "already-tried guard → no update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"

# E: verifier fails → don't chain, but mark tried so the walk can't loop forever
STEP_VERIFIER["faketest_fail"]="_fake_verify_fail"
declare -A verified_steps=()
_UPDATE_STEP_CALLS=(); : >"$_VCALL_FILE"
tav_exit=0; try_auto_verify "faketest_fail" || tav_exit=$?
assert_eq "verifier fails → exit 1 (stop)" "$tav_exit" "1"
assert_eq "verifier fails → verifier was invoked" "$(wc -l <"$_VCALL_FILE")" "1"
assert_eq "verifier fails → still marked tried" "${verified_steps[faketest_fail]:-}" "1"
assert_eq "verifier fails → no update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"

# F: verifier exits 2 (precondition failure) → try_auto_verify returns 2,
#    step NOT marked complete, update_step NOT called, verified_steps still set
#    (guard still activates to prevent re-checking same step twice per run).
_fake_verify_precond() { echo x >>"$_VCALL_FILE"; echo "  precond error" >&2; return 2; }
STEP_VERIFIER["faketest_precond"]="_fake_verify_precond"
declare -A verified_steps=()
_UPDATE_STEP_CALLS=(); : >"$_VCALL_FILE"; _AUTORELEASE_QUIET=""
tav_exit=0; try_auto_verify "faketest_precond" || tav_exit=$?
assert_eq "verifier exit-2 → try_auto_verify returns 2" "$tav_exit" "2"
assert_eq "verifier exit-2 → verifier was invoked" "$(wc -l <"$_VCALL_FILE")" "1"
assert_eq "verifier exit-2 → step marked tried (anti-loop guard)" "${verified_steps[faketest_precond]:-}" "1"
assert_eq "verifier exit-2 → update_step NOT called" "${#_UPDATE_STEP_CALLS[@]}" "0"
assert_eq "verifier exit-2 → quiet NOT set" "$_AUTORELEASE_QUIET" ""

# G: already-tried guard fires even for exit-2 verifiers (no double-check)
declare -A verified_steps=([faketest_precond]=1)
_UPDATE_STEP_CALLS=(); : >"$_VCALL_FILE"
tav_exit=0; try_auto_verify "faketest_precond" || tav_exit=$?
assert_eq "exit-2 already-tried → exit 1 (guard, not 2)" "$tav_exit" "1"
assert_eq "exit-2 already-tried → verifier NOT re-invoked" "$(wc -l <"$_VCALL_FILE")" "0"
assert_eq "exit-2 already-tried → no update_step" "${#_UPDATE_STEP_CALLS[@]}" "0"

# A linked worktree has a .git FILE; cache location must use Git's real path.
_cache_fixture=$(mktemp -d)
git init -q "$_cache_fixture/repo"
git -C "$_cache_fixture/repo" -c user.name=Test -c user.email=test@example.com \
  commit -q --allow-empty -m initial
git -C "$_cache_fixture/repo" worktree add -q --detach "$_cache_fixture/worktree"
_cache_original_root="$GIT_ROOT"
_cache_original_version="$VERSION"
_cache_comment_fn=$(declare -f _add_comment)
_cache_description_fn=$(declare -f update_subtask_description)
GIT_ROOT="$_cache_fixture/worktree"
_CACHE_COMMENTS=0
_CACHE_COMMENT_FAILURE=0
_CACHE_DESCRIPTIONS=0
_add_comment() { _CACHE_COMMENTS=$((_CACHE_COMMENTS + 1)); return "$_CACHE_COMMENT_FAILURE"; }
update_subtask_description() { _CACHE_DESCRIPTIONS=$((_CACHE_DESCRIPTIONS + 1)); }
_fake_verify_pending() { echo 'https://example.com/pending'; return 3; }
STEP_VERIFIER[faketest_pending]=_fake_verify_pending
for VERSION in 0.99.1 0.99.1 0.99.2; do
  verified_steps=()
  tav_exit=0; try_auto_verify faketest_pending || tav_exit=$?
  assert_eq "PR cache: pending stays pending in linked worktree ($VERSION)" "$tav_exit" "3"
done
assert_eq "PR cache: deduplicates within release, separates releases" "$_CACHE_COMMENTS" "2"
_cache_path=$(git -C "$GIT_ROOT" rev-parse --path-format=absolute \
  --git-path autorelease-pr-hash-0.99.2-faketest_pending)
assert_eq "PR cache: writes through linked-worktree Git path" "$([ -s "$_cache_path" ] && echo yes)" yes
VERSION=0.99.3
_CACHE_COMMENT_FAILURE=1
verified_steps=()
tav_exit=0; try_auto_verify faketest_pending || tav_exit=$?
assert_eq "PR cache: failed Jira write stays pending" "$tav_exit" 3
assert_eq "PR cache: failed comment still attempts description" "$_CACHE_DESCRIPTIONS" 3
_CACHE_COMMENT_FAILURE=0
for _attempt in retry cached; do
  verified_steps=()
  tav_exit=0; try_auto_verify faketest_pending || tav_exit=$?
  assert_eq "PR cache: $_attempt stays pending" "$tav_exit" 3
done
assert_eq "PR cache: failed comment is retried, success is deduplicated" "$_CACHE_COMMENTS" 4

# Use the real description helper: a mocked public wrapper would hide its errors.
eval "$_cache_description_fn"
_cache_find_subtask_fn=$(declare -f _find_subtask)
_cache_acli_fn=$(declare -f _acli)
_CACHE_EDITS=0
_CACHE_EDIT_FAILURE=1
_CACHE_LOOKUP=normal
_find_subtask() {
  case "$_CACHE_LOOKUP" in
    failed) return 1 ;;
    empty) return 0 ;;
    normal) echo TEST-SUBTASK ;;
  esac
}
_acli() { _CACHE_EDITS=$((_CACHE_EDITS + 1)); return "$_CACHE_EDIT_FAILURE"; }
VERSION=0.99.4
_cache_path=$(git -C "$GIT_ROOT" rev-parse --path-format=absolute \
  --git-path autorelease-pr-hash-0.99.4-faketest_pending)
verified_steps=()
tav_exit=0; try_auto_verify faketest_pending 2>/dev/null || tav_exit=$?
assert_eq "PR cache: failed description stays pending" "$tav_exit" 3
assert_eq "PR cache: failed description is not cached" "$([ -e "$_cache_path" ] && echo yes || echo no)" no
_CACHE_EDIT_FAILURE=0
for _attempt in retry cached; do
  verified_steps=()
  tav_exit=0; try_auto_verify faketest_pending || tav_exit=$?
  assert_eq "PR cache: description $_attempt stays pending" "$tav_exit" 3
done
assert_eq "PR cache: both writes retry, then deduplicate" "$_CACHE_COMMENTS:$_CACHE_EDITS" 6:2
assert_eq "PR cache: successful description is cached" "$([ -s "$_cache_path" ] && echo yes || echo no)" yes
for _CACHE_LOOKUP in failed empty; do
  VERSION="0.99.5"
  _cache_path=$(git -C "$GIT_ROOT" rev-parse --path-format=absolute \
    --git-path autorelease-pr-hash-0.99.5-faketest_pending)
  verified_steps=()
  tav_exit=0; try_auto_verify faketest_pending 2>/dev/null || tav_exit=$?
  assert_eq "PR cache: $_CACHE_LOOKUP subtask lookup stays pending" "$tav_exit" 3
  assert_eq "PR cache: $_CACHE_LOOKUP subtask lookup is not cached" "$([ -e "$_cache_path" ] && echo yes || echo no)" no
done
assert_eq "PR cache: failed lookup never edits Jira" "$_CACHE_EDITS" 2
eval "$_cache_find_subtask_fn"
eval "$_cache_acli_fn"
GIT_ROOT="$_cache_original_root"
VERSION="$_cache_original_version"
eval "$_cache_comment_fn"
eval "$_cache_description_fn"
unset 'STEP_VERIFIER[faketest_pending]'
rm -rf "$_cache_fixture"

# Cleanup: drop temp verifier map entries, restore real update_step
rm -f "$_VCALL_FILE"
unset 'STEP_VERIFIER[faketest_ok]' 'STEP_VERIFIER[faketest_empty]' \
  'STEP_VERIFIER[faketest_guard]' 'STEP_VERIFIER[faketest_fail]' \
  'STEP_VERIFIER[faketest_precond]'
eval "$_orig_update_step3"

echo ""
echo "=== run_conductor gate|hint exit-2 Integration Tests ==="

# H: a gate step's verifier returns 2 (precondition failure) → run_conductor
# prints "⚠ Cannot verify <step>" AND "Re-run once done: /autorelease VERSION"
# on stderr, then exits the while loop cleanly (returns 0, not exit 1).
# Drives the _tav_rc -eq 2 branch at the conductor level — unit tests F and G
# only exercise try_auto_verify in isolation.
#
# Seed z-stream deps through ecFixes so upstreamRelease (a real gate step) is
# next. Override its verifier with one that returns 2.
_orig_verify_upstream=$(declare -f verify_upstreamRelease)
_orig_update_step_h=$(declare -f update_step)
update_step() { :; }  # silence tracker writes
verify_upstreamRelease() { echo "  oc not logged in" >&2; return 2; }

declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete)
declare -A verified_steps=()
AUTORELEASE_PUSH_LOG=$(mktemp)
ran_pr_step=""; ran_release_yaml_step=""; ran_direct_push_step=""
VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"

_cond_rc=0
_cond_err=$(run_conductor 2>&1) || _cond_rc=$?
rm -f "$AUTORELEASE_PUSH_LOG"

assert_eq   "conductor exit-2: run_conductor returns 0 (loop breaks cleanly)" "$_cond_rc" "0"
assert_contains "conductor exit-2: ⚠ Cannot verify message present" \
  "$_cond_err" "⚠ Cannot verify"
assert_contains "conductor exit-2: Re-run once done hint present" \
  "$_cond_err" "Re-run once done: /autorelease 0.99.1"
assert_contains "conductor exit-2: step title in message" \
  "$_cond_err" "Cut upstream release"

# Verify update_step was NOT called (step must not be marked complete on rc=2)
_update_calls_h=()
update_step() { _update_calls_h+=("$1"); }
declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete)
declare -A verified_steps=()
AUTORELEASE_PUSH_LOG=$(mktemp)
run_conductor 2>/dev/null || true
rm -f "$AUTORELEASE_PUSH_LOG"
assert_eq "conductor exit-2: update_step not called (step not marked complete)" \
  "${#_update_calls_h[@]}" "0"

# Restore
eval "$_orig_verify_upstream"
eval "$_orig_update_step_h"
unset _cond_rc _cond_err _update_calls_h

# I: NOFETCH + step_statuses[$step]='complete' prevents false GATE stop on
# Jira propagation delay. When try_auto_verify returns 0 (verified), the fix
# sets step_statuses[$step]='complete' AND _AUTORELEASE_NOFETCH=1 before
# continue. On the next iteration, find_next_step skips the Jira fetch (NOFETCH)
# so the in-memory 'complete' entry survives, and the conductor does NOT stop
# with a GATE message for that step.
#
# This test simulates: a z-stream run where upstreamRelease is the next gate
# step, its verifier confirms it 'complete', and on re-walk the conductor must
# advance past it (not re-issue a GATE stop) even though Jira fetch is skipped.
_orig_verify_upstream_i=$(declare -f verify_upstreamRelease)
_orig_update_step_i=$(declare -f update_step)
update_step() { :; }
verify_upstreamRelease() { echo '{"tag":"v0.99.1"}'; return 0; }

declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete)
declare -A verified_steps=()
AUTORELEASE_PUSH_LOG=$(mktemp)
ran_pr_step=""; ran_release_yaml_step=""; ran_direct_push_step=""
VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"
_AUTORELEASE_NOFETCH=1  # pre-freeze so re-walks stay in-memory

_cond_i_err=$(run_conductor 2>&1) || true
rm -f "$AUTORELEASE_PUSH_LOG"

assert_eq "NOFETCH-complete: no false GATE stop for verified gate step" \
  "$(printf '%s' "$_cond_i_err" | (grep -c "GATE" || true))" "0"
assert_eq "NOFETCH-complete: no 'Cannot verify' for already-complete step" \
  "$(printf '%s' "$_cond_i_err" | (grep -c "Cannot verify" || true))" "0"

# Restore
eval "$_orig_verify_upstream_i"
eval "$_orig_update_step_i"
_AUTORELEASE_NOFETCH=""
unset _cond_i_err

echo ""
echo "=== find_next_step Fetch/Parse Tests (real Jira read path) ==="

# The DAG-walk tests above run with _AUTORELEASE_TESTING=true, which skips the
# acli fetch entirely. These unset that flag in subshells and mock acli to drive
# the fetch/parse/refuse-on-bad-read block — the code that decides whether a
# read is trustworthy before the conductor acts on it. Subshells isolate the
# `exit 1` refusal paths from the test runner.

# Build an acli-style comments JSON array from "step:status" pairs, each body
# carrying a STEP_DATA fence exactly like update_step writes.
_build_comments() {
  local objs=() pair s st
  for pair in "$@"; do
    s="${pair%%:*}"; st="${pair#*:}"
    objs+=("$(jq -cn --arg s "$s" --arg st "$st" \
      '{body: ("---\n```STEP_DATA\n" + ({_t:"STEP_DATA",step:$s,status:$st,data:{}} | tojson) + "\n```")}')")
  done
  printf '%s\n' "${objs[@]}" | jq -s '.'
}

# A: valid read with 4 complete steps parses and feeds the DAG (→ versionLabels,
# matching the hand-seeded DAG test with the same statuses).
result=$(
  unset _AUTORELEASE_TESTING
  acli() { _build_comments "cveFixes:complete" "ecFixes:complete" "rpmLockfiles:complete" "tektonTasks:complete"; }
  declare -A step_statuses=()
  find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
  echo "$NEXT_STEP"
)
assert_eq "fetch+parse: 4 complete steps → versionLabels" "$result" "versionLabels"

# B: acli fails (nonzero) → refuse, exit 1 (never treat as zero steps done)
rc=0
( unset _AUTORELEASE_TESTING; acli() { return 4; }; declare -A step_statuses=(); \
  find_next_step "0.99.1" "z-stream" "FAKE-123" >/dev/null 2>&1 ) || rc=$?
assert_eq "fetch fails → refuse (exit 1)" "$rc" "1"

# C: acli exits 0 but empty output → refuse (a truncated/blank read is unsafe)
rc=0
( unset _AUTORELEASE_TESTING; acli() { return 0; }; declare -A step_statuses=(); \
  find_next_step "0.99.1" "z-stream" "FAKE-123" >/dev/null 2>&1 ) || rc=$?
assert_eq "fetch empty output → refuse (exit 1)" "$rc" "1"

# D: acli returns non-JSON garbage → refuse
rc=0
( unset _AUTORELEASE_TESTING; acli() { echo "garbage {["; }; declare -A step_statuses=(); \
  find_next_step "0.99.1" "z-stream" "FAKE-123" >/dev/null 2>&1 ) || rc=$?
assert_eq "fetch invalid JSON → refuse (exit 1)" "$rc" "1"

# D2: acli returns bare `null` → refuse. This is the case `jq empty` alone let
# through (it exits 0 on null); the `type=="array"` guard rejects it.
rc=0
( unset _AUTORELEASE_TESTING; acli() { echo "null"; }; declare -A step_statuses=(); \
  find_next_step "0.99.1" "z-stream" "FAKE-123" >/dev/null 2>&1 ) || rc=$?
assert_eq "fetch bare null → refuse (exit 1)" "$rc" "1"

# D3: acli returns a JSON object (e.g. an error body) → refuse. Also passes
# `jq empty`; rejected by the array guard.
rc=0
( unset _AUTORELEASE_TESTING; acli() { echo '{"errorMessages":["boom"]}'; }; declare -A step_statuses=(); \
  find_next_step "0.99.1" "z-stream" "FAKE-123" >/dev/null 2>&1 ) || rc=$?
assert_eq "fetch JSON object (error body) → refuse (exit 1)" "$rc" "1"

# E: genuinely empty tracker (valid "[]") → proceed to the first step. This is
# the load-bearing distinction: "[]" is safe, an empty string is not.
result=$(
  unset _AUTORELEASE_TESTING
  acli() { echo "[]"; }
  declare -A step_statuses=()
  find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
  echo "$NEXT_STEP"
)
assert_eq "fetch valid [] (empty tracker) → first step rpmLockfiles" "$result" "rpmLockfiles"

# F: latest-wins dedup. A step's normal re-run history is two comments — an
# earlier in_progress then a later complete (update_step appends one per run).
# The parser's `group_by(.step) | map(last)` must take the LAST, so rpmLockfiles
# reads complete and the walk advances past it to versionLabels. If dedup
# regressed to map(first), rpmLockfiles would read in_progress and be re-selected
# — a re-run of a done step, the exact hazard the read path guards against.
result=$(
  unset _AUTORELEASE_TESTING
  acli() { _build_comments "rpmLockfiles:in_progress" "rpmLockfiles:complete"; }
  declare -A step_statuses=()
  find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
  echo "$NEXT_STEP"
)
assert_eq "fetch+parse: dup step in_progress→complete → advances (versionLabels)" "$result" "versionLabels"

# G: a non-complete status is not mistaken for done. rpmLockfiles present only as
# in_progress must still be selected (not skipped). Guards status extraction: if
# the parser dropped .status or coerced it to complete, the walk would wrongly
# advance to versionLabels.
result=$(
  unset _AUTORELEASE_TESTING
  acli() { _build_comments "rpmLockfiles:in_progress"; }
  declare -A step_statuses=()
  find_next_step "0.99.1" "z-stream" "FAKE-123" 2>/dev/null
  echo "$NEXT_STEP"
)
assert_eq "fetch+parse: lone in_progress step is not skipped" "$result" "rpmLockfiles"

echo ""
echo "=== run_dry_run Tests (--dry-run preview) ==="

# run_dry_run reads the VERSION/RELEASE_TYPE/TRACKER globals and mutates the
# file-scope step_statuses; it prints everything to stderr and never writes.
assert_not_contains() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✗ $1 (unexpectedly present: '$3')"; FAIL=$((FAIL + 1))
  else echo "  ✓ $1"; PASS=$((PASS + 1)); fi
}

VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"

# DR-1: Fresh z-stream → dry-run shows the first ready script step (rpmLockfiles)
# and stops there because it is a `review` run step. The walk stops at the first
# review step it encounters, not at the last one in the batch. No verifier crossed →
# plain "Stops at" (no "Earliest possible stop").
declare -A step_statuses=()
dr=$(run_dry_run 2>&1)
assert_contains "dry-run fresh z: runs rpmLockfiles"   "$dr" "run: scripts/rpm-lockfile-update.sh 0.99.1"
assert_contains "dry-run fresh z: stops at rpmLockfiles (review)" "$dr" "Stops at: RPM lockfile updates — verifies existing work first"
assert_not_contains "dry-run fresh z: no conditional stop (no gate crossed)" "$dr" "Earliest possible stop"

# DR-2: Mid-chain resume (seed through ecFixes, the plan's 5-step seed) →
# upstreamRelease shown "chains only if it passes" and the walk CONTINUES past it
# → bundleShas RUNS and then STOPS. bundleShas is `review` (the human stop that
# breaks the bundleShas → componentStage auto-chain, so the operator merges the
# SHA-bump PR and awaits the rebuild first), so componentStage is NOT reached.
# The flagship case: a verifier gate is conditional-not-hard-stop AND a review
# run stops.
step_statuses=([rpmLockfiles]=complete [versionLabels]=complete [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete)
midout=$(run_dry_run 2>&1)
assert_contains "dry-run mid: upstreamRelease conditional gate" "$midout" \
  "gate · auto-verifies: v0.99.1 tag exists on all upstream component repos (submariner-operator, submariner, lighthouse, shipyard, subctl) (verify_upstreamRelease;"
assert_contains "dry-run mid: chains to bundleShas"   "$midout" "run: scripts/bundle-image-update.sh 0.99.1"
assert_not_contains "dry-run mid: stops at bundleShas, componentStage NOT reached" "$midout" \
  "run: scripts/create-component-release.sh 0.99.1 stage"
assert_contains "dry-run mid: conditional stop line" "$midout" \
  "Earliest possible stop: Cut upstream release (verifier: v0.99.1 tag exists on all upstream component repos"
assert_contains "dry-run mid: stops at bundleShas (review)" "$midout" \
  "Otherwise stops at: Update bundle SHAs — runs the script then pauses for review — re-run /autorelease 0.99.1 to execute"

# DR-2b: each completed step's ✓-done line prints at most once (guards the
# _AUTORELEASE_QUIET set-before-rewalk — a leak would reprint it every re-walk).
assert_eq "dry-run mid: ✓ done printed once per step" \
  "$(printf '%s\n' "$midout" | grep -c '✓ RPM lockfile updates: done')" "1"

# DR-2c: footnote present on a run-stop; no push-log/Pending-Actions trailer.
assert_contains "dry-run mid: optimism footnote present" "$midout" "this offline preview is optimistic"
assert_not_contains "dry-run mid: no push-log trailer" "$midout" "Pending Actions"

# DR-3: Side-effect classification, git-push arm. The mid-chain run stops at the
# bundleShas review step → exactly one "→ then" line: bundleShas → git push.
assert_contains "dry-run side-effect: bundleShas → git push"   "$midout" "→ then: git push (direct push, no PR; wait ~15-30 min for rebuild)"
assert_eq "dry-run side-effect: mid-run has exactly 1 → then (stops at bundleShas)" \
  "$(printf '%s\n' "$midout" | grep -c '→ then:')" "1"

# DR-3b: apply/watch arm. componentStage is "review", so dry-run stops there
# (does not chain to releaseNotes). Exactly one "→ then" for apply/watch.
step_statuses=([rpmLockfiles]=complete [versionLabels]=complete [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete [upstreamRelease]=complete [bundleShas]=complete)
compout=$(run_dry_run 2>&1)
assert_contains "dry-run side-effect: componentStage → apply/watch" "$compout" "→ then: make apply/watch (release CR)"
assert_not_contains "dry-run side-effect: stops before releaseNotes" "$compout" "run: scripts/add-release-notes.sh 0.99.1"
assert_eq "dry-run side-effect: exactly 1 → then (stops at componentStage)" \
  "$(printf '%s\n' "$compout" | grep -c '→ then:')" "1"

# DR-3c: fbcStageReleases (also a RELEASE_YAML step) → make apply/watch.
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [releaseNotes]=complete [fbcCatalogUpdate]=complete)
fbcstage=$(run_dry_run 2>&1)
assert_contains "dry-run: fbcStageReleases shown"        "$fbcstage" "run: scripts/create-fbc-releases.sh 0.99.1 stage"
assert_contains "dry-run: fbcStageReleases → apply/watch" "$fbcstage" "→ then: make apply/watch (release CR)"

# DR-3d: no trailing space on an extra-args-less run: line (bundleShas has none).
bs_line=$(printf '%s\n' "$midout" | grep 'bundle-image-update.sh')
assert_eq "dry-run: no trailing space on args-less run line" "$bs_line" \
  "       run: scripts/bundle-image-update.sh 0.99.1"

# DR-4: fbcProdUrls terminal (seed all complete except fbcProdUrls) → prints the
# "all release steps shipped" block pointing at the prod-URL conversion with a
# re-run-to-close nudge; NOT "all done", NOT the generic --complete hint nudge,
# and NO optimism footnote (the terminal carries its own text).
step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [releaseNotes]=complete [fbcCatalogUpdate]=complete [fbcStageReleases]=complete [qeValidation]=complete [componentProd]=complete [fbcProdReleases]=complete)
term=$(run_dry_run 2>&1)
assert_contains "dry-run terminal: all-shipped block" "$term" "All automated steps complete for 0.99.1"
assert_contains "dry-run terminal: re-run-to-close nudge" "$term" "Re-run once done to close the release: /autorelease 0.99.1"
assert_contains "dry-run terminal: dry-run conversion caveat" "$term" "cannot confirm whether the conversion has happened"
assert_not_contains "dry-run terminal: not 'nothing left'" "$term" "Nothing left to run"
assert_not_contains "dry-run terminal: no --complete nudge" "$term" "--complete fbcProdUrls"
assert_not_contains "dry-run terminal: no optimism footnote" "$term" "this offline preview is optimistic"

# DR-5: genuinely all done (seed everything) → "Nothing left to run", no footnote.
for step in "${STEP_ORDER[@]}"; do step_statuses[$step]=complete; done
alldone=$(run_dry_run 2>&1)
assert_contains "dry-run all-done: nothing left" "$alldone" "Nothing left to run for 0.99.1"
assert_not_contains "dry-run all-done: not terminal block" "$alldone" "All automated steps complete"
assert_not_contains "dry-run all-done: no optimism footnote" "$alldone" "this offline preview is optimistic"

# DR-6: fresh y-stream → createBranches (hint+verifier) chains with a PLAIN label
# (no "gate ·"), then stops at configureDownstream (the first review step in y-stream).
VERSION="0.99.0"; RELEASE_TYPE="y-stream"; TRACKER="FAKE-9"
declare -A step_statuses=()
yout=$(run_dry_run 2>&1)
assert_contains "dry-run y: createBranches plain label" "$yout" \
  "auto-verifies: release-0.99 branches exist on all upstream repos (verify_createBranches;"
assert_not_contains "dry-run y: createBranches has no gate · prefix" "$yout" \
  "gate · auto-verifies: release-0.99 branches exist"
assert_contains "dry-run y: conditional stop names createBranches verifier" "$yout" \
  "Earliest possible stop: Create upstream release branches (verifier: release-0.99 branches exist on all upstream repos)"
assert_contains "dry-run y: configureDownstream listed as run step" "$yout" "run: scripts/configure-downstream.sh 0.99.0"
assert_contains "dry-run y: stops at configureDownstream (first review)" "$yout" "Otherwise stops at: Configure Konflux downstream"

# DR-6b: ecFixes is now a review-level run step (has script + verifier).
VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"
step_statuses=([rpmLockfiles]=complete [versionLabels]=complete [tektonTasks]=complete [cveFixes]=complete)
ecout=$(run_dry_run 2>&1)
assert_contains "dry-run: ecFixes listed as run step" "$ecout" \
  "run: scripts/tekton-task-refs-update.sh 0.99.1"
assert_not_contains "dry-run: ecFixes has no gate · prefix" "$ecout" \
  "gate · auto-verifies: EC passes on Konflux snapshot"

# DR-7: fetch-once/freeze transition — the ONLY coverage of the NOFETCH arm
# (dead under _AUTORELEASE_TESTING). Unset it in a subshell, spy on the fetch, and
# assert exactly one real fetch AND that the fetched state drives the walk.
_FETCH_SPY=$(mktemp)
result=$(
  unset _AUTORELEASE_TESTING
  _fetch_tracker_comments() { echo x >>"$_FETCH_SPY"; _build_comments \
    "rpmLockfiles:complete" "versionLabels:complete" "tektonTasks:complete" \
    "cveFixes:complete" "ecFixes:complete"; }
  declare -A step_statuses=()
  VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"
  run_dry_run 2>&1
)
assert_eq "dry-run freeze: exactly one fetch (rest walk in memory)" "$(wc -l <"$_FETCH_SPY")" "1"
assert_contains "dry-run freeze: fetched state drives the walk" "$result" \
  "auto-verifies: v0.99.1 tag exists on all upstream component repos"
rm -f "$_FETCH_SPY"

# DR-8: a bad Jira read refuses the dry run too (find_next_step's own exit 1),
# and nothing is previewed. Subshell contains the exit.
rc=0
badout=$(
  unset _AUTORELEASE_TESTING
  _fetch_tracker_comments() { return 4; }
  declare -A step_statuses=()
  VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"
  run_dry_run 2>&1
) || rc=$?
assert_eq "dry-run bad read → exit 1" "$rc" "1"
assert_not_contains "dry-run bad read → nothing previewed" "$badout" "Would run next"

# DR-9: strictly read-only. Redefine every WRITE function dry-run could reach —
# update_step and all four verify_* — to touch a sentinel then fail. Run on TWO
# seeds (mid-chain resume AND fbcProdUrls-terminal). Isolated in a subshell so the
# redefinitions don't leak. No sentinel written == strictly read-only.
ro_rc=0
(
  SENTINEL=$(mktemp -u)
  update_step() { touch "$SENTINEL"; return 1; }
  verify_createBranches() { touch "$SENTINEL"; return 1; }
  verify_upstreamRelease() { touch "$SENTINEL"; return 1; }
  verify_ecFixes() { touch "$SENTINEL"; return 1; }
  verify_fbcProdUrls() { touch "$SENTINEL"; return 1; }
  VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"
  declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete [tektonTasks]=complete [cveFixes]=complete [ecFixes]=complete)
  run_dry_run >/dev/null 2>&1
  step_statuses=([cveFixes]=complete [ecFixes]=complete [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete [releaseNotes]=complete [fbcCatalogUpdate]=complete [fbcStageReleases]=complete [qeValidation]=complete [componentProd]=complete [fbcProdReleases]=complete)
  run_dry_run >/dev/null 2>&1
  [ -e "$SENTINEL" ] && exit 1
  exit 0
) || ro_rc=$?
assert_eq "dry-run strictly read-only (2 seeds, no write fn called)" "$ro_rc" "0"

echo ""
echo "=== run_preflight Tests (readiness report) ==="

# run_preflight probes jq/git (real, present here) plus acli/gh/oc/skopeo, which
# we stub as shell functions so `command -v` sees them present and the auth/login
# sub-probes read our canned exit/output. Restored to good stubs between cases.
# acli stub: exits 0 (authenticated) — the probe calls "acli jira auth status"
# and trusts its exit code (0 = authenticated, non-zero = not authenticated).
_pf_good_acli()   { acli() { return 0; }; }
_pf_good_gh()     { gh() { return 0; }; }
_pf_good_oc()     { oc() { [ "$1" = whoami ] && { echo "kube:admin"; return 0; }; return 0; }; }
# registry.redhat.io credential helper: creates a temp ~/.docker/config.json with a
# registry.redhat.io entry and sets _PREFLIGHT_DOCKER_CFG to point at it. The
# preflight reads this file (prod_index_has_bundle uses oc image extract which reads
# ~/.docker/config.json, not skopeo's /run/containers/auth.json).
_pf_reg_dir=""
_pf_good_registry() {
  _pf_reg_dir=$(mktemp -d)
  mkdir -p "$_pf_reg_dir/.docker"
  printf '{"auths":{"registry.redhat.io":{"auth":"dXNlcjpwYXNz"}}}\n' \
    > "$_pf_reg_dir/.docker/config.json"
  _PREFLIGHT_DOCKER_CFG="$_pf_reg_dir/.docker/config.json"
}
_pf_cleanup_registry() {
  rm -rf "${_pf_reg_dir:-}"
  _pf_reg_dir=""
  unset _PREFLIGHT_DOCKER_CFG
}
_pf_good_acli; _pf_good_gh; _pf_good_oc; _pf_good_registry

# All good → every line ✓, no warnings, returns 0.
pf=$(run_preflight 2>&1); pf_rc=$?
assert_eq "preflight all-good: returns 0" "$pf_rc" "0"
assert_contains "preflight all-good: jq ✓"  "$pf" "✓ jq"
assert_contains "preflight all-good: git ✓" "$pf" "✓ git"
assert_contains "preflight all-good: acli authed"  "$pf" "✓ acli — Jira authenticated"
assert_contains "preflight all-good: gh authed"    "$pf" "✓ gh — authenticated"
assert_contains "preflight all-good: oc logged in (user shown)" "$pf" "✓ oc — logged in (kube:admin)"
assert_contains "preflight all-good: registry.redhat.io ✓" "$pf" "✓ registry.redhat.io — credentials in"
assert_not_contains "preflight all-good: no warnings" "$pf" "⚠"

# gh unauthed → ⚠ with the login hint; unrelated probes stay ✓.
gh() { return 1; }
pf=$(run_preflight 2>&1)
assert_contains "preflight gh-unauthed: ⚠ + fix" "$pf" "gh — not authenticated; run: gh auth login"
assert_contains "preflight gh-unauthed: acli still ✓" "$pf" "✓ acli — Jira authenticated"
_pf_good_gh

# oc not logged in → ⚠ that explains the silent-verifier consequence.
oc() { return 1; }
pf=$(run_preflight 2>&1)
assert_contains "preflight oc-logged-out: ⚠ verifier note" "$pf" "verifier gate steps can't self-confirm"
_pf_good_oc

# acli exits non-zero (not authenticated) → ⚠ + login hint.
acli() { return 1; }
pf=$(run_preflight 2>&1)
assert_contains "preflight acli-unauthed: ⚠ + login hint" "$pf" \
  "acli — not authenticated to Jira; see 'Jira login' in README.md"
_pf_good_acli

# Never blocks: every cred failing still returns 0 (purely additive, per plan).
# For the registry check, point at a non-existent config file to simulate missing creds.
acli() { return 1; }; gh() { return 1; }; oc() { return 1; }
_PREFLIGHT_DOCKER_CFG="/nonexistent/docker/config.json"
run_preflight >/dev/null 2>&1; pf_rc=$?
assert_eq "preflight all-fail: still returns 0 (never blocks)" "$pf_rc" "0"
_pf_cleanup_registry
_pf_good_acli; _pf_good_gh; _pf_good_oc; _pf_good_registry

# Fix 3: acli auth check calls "jira auth status" (not a remote API endpoint like
# "jira project list").  acli runs as a simple command (not a pipeline), so
# variable assignments in the function body execute in the current shell; a temp
# file is still used to be robust against any future refactoring.
_acli_args_file=$(mktemp)
acli() { echo "$*" >"$_acli_args_file"; return 0; }
run_preflight >/dev/null 2>&1
assert_eq "preflight acli: calls jira auth status" \
  "$(cat "$_acli_args_file")" "jira auth status"
rm -f "$_acli_args_file"
_pf_good_acli

# Exit-code-only: acli exits 0 → authenticated regardless of output text.
# The probe discards all output, so any text (including absence of keywords) is
# irrelevant; only the exit code matters.
acli() { echo "Token expired or unavailable"; return 0; }
pf=$(run_preflight 2>&1)
assert_contains "preflight acli exit-0: treated as authed (exit code trusted)" "$pf" \
  "✓ acli — Jira authenticated"
_pf_good_acli

# False-positive prevention: 'Unauthenticated' contains the substring 'authenticated'
# — a grep-based probe would match and incorrectly report authenticated.  The
# exit-code probe correctly reports unauthed when acli exits non-zero.
acli() { echo "Unauthenticated"; return 1; }
pf=$(run_preflight 2>&1)
assert_contains "preflight acli 'Unauthenticated' exit-1: no false positive (unauthed)" "$pf" \
  "acli — not authenticated to Jira"
_pf_good_acli

# False-positive prevention: 'You are not logged in' contains 'logged in' — a
# case-insensitive grep for 'Logged in' would match.  Exit-code probe correctly
# reports unauthed.
acli() { echo "You are not logged in"; return 1; }
pf=$(run_preflight 2>&1)
assert_contains "preflight acli 'not logged in' exit-1: no false positive (unauthed)" "$pf" \
  "acli — not authenticated to Jira"
_pf_good_acli

# Strictly read-only: redefine a write function to trip a sentinel; preflight
# (all reads) must never touch it.
_PF_SENT=$(mktemp -u)
_pf_orig_update=$(declare -f update_step)
update_step() { touch "$_PF_SENT"; }
run_preflight >/dev/null 2>&1
assert_eq "preflight strictly read-only (no update_step)" \
  "$([ -e "$_PF_SENT" ] && echo touched || echo clean)" "clean"
eval "$_pf_orig_update"; rm -f "$_PF_SENT"; _pf_good_registry

# Fix 4: registry.redhat.io / ~/.docker/config.json checks.
# prod_index_has_bundle uses "oc image extract" which reads ~/.docker/config.json
# (not skopeo's /run/containers/auth.json). The preflight checks the correct store.
#
# ~/.docker/config.json missing → ⚠ "not found" with docker-login hint.
_pf_cleanup_registry  # start clean
_PREFLIGHT_DOCKER_CFG="/tmp/pf4-nonexistent-$$/config.json"
pf=$(run_preflight 2>&1)
assert_contains "preflight docker-cfg-missing: ⚠ not found" "$pf" "not found"
assert_contains "preflight docker-cfg-missing: docker-login hint" "$pf" \
  "docker login registry.redhat.io"
assert_contains "preflight docker-cfg-missing: acli still ✓" "$pf" "✓ acli — Jira authenticated"
_pf_cleanup_registry; _pf_good_registry  # restore good config

# ~/.docker/config.json exists but registry.redhat.io key missing → ⚠ + docker-login hint.
_pf_no_reg_dir=$(mktemp -d)
printf '{"auths":{}}\n' > "$_pf_no_reg_dir/config.json"
_PREFLIGHT_DOCKER_CFG="$_pf_no_reg_dir/config.json"
pf=$(run_preflight 2>&1)
assert_contains "preflight registry-missing-from-cfg: ⚠ not in config" "$pf" \
  "not in"
assert_contains "preflight registry-missing-from-cfg: docker-login hint" "$pf" \
  "docker login registry.redhat.io"
assert_contains "preflight registry-missing-from-cfg: oc still ✓" "$pf" "✓ oc — logged in"
rm -rf "$_pf_no_reg_dir"
_pf_cleanup_registry; _pf_good_registry  # restore good config

# Empty-object auth entry (docker logout residue) → ⚠, not false ✓.
# `docker logout` on many systems leaves {"auths":{"registry.redhat.io":{}}} rather
# than removing the key. The old jq '.auths["registry.redhat.io"] // empty' exits 0
# for {} (empty object is truthy), producing a false ✓. The new expression checks
# that .auth or .identitytoken is present and non-empty.
_pf_empty_auth_dir=$(mktemp -d)
printf '{"auths":{"registry.redhat.io":{}}}\n' > "$_pf_empty_auth_dir/config.json"
_PREFLIGHT_DOCKER_CFG="$_pf_empty_auth_dir/config.json"
pf=$(run_preflight 2>&1)
assert_contains "preflight registry-empty-obj: ⚠ credentials empty" "$pf" \
  "credentials empty"
assert_contains "preflight registry-empty-obj: login hint present" "$pf" \
  "docker login registry.redhat.io"
assert_not_contains "preflight registry-empty-obj: no false ✓" "$pf" \
  "✓ registry.redhat.io — credentials in"
rm -rf "$_pf_empty_auth_dir"
_pf_cleanup_registry; _pf_good_registry  # restore good config

# Good config → ✓ line, no registry warning.
pf=$(run_preflight 2>&1)
assert_contains "preflight registry-ok: ✓ credentials found" "$pf" \
  "✓ registry.redhat.io — credentials in"
assert_not_contains "preflight registry-ok: no registry warning" "$pf" \
  "docker login registry.redhat.io"

# Argument verification: jq must be called with '.auths["registry.redhat.io"]' to
# read the correct key. Capture all jq invocations and assert the registry key is queried.
_pf_jq_args_file=$(mktemp)
_orig_jq=$(declare -f jq 2>/dev/null || echo "")
jq() {
  # Record first invocation; delegate to real jq for all calls so the preflight works.
  [ ! -s "$_pf_jq_args_file" ] && echo "$*" > "$_pf_jq_args_file"
  builtin command jq "$@"
}
run_preflight >/dev/null 2>&1
assert_contains "preflight registry: jq queries registry.redhat.io key" \
  "$(cat "$_pf_jq_args_file")" 'registry.redhat.io'
rm -f "$_pf_jq_args_file"
[ -n "$_orig_jq" ] && eval "$_orig_jq" || unset -f jq

echo ""
echo "=== Snapshot Staleness Warning Tests ==="

# The staleness warning in find_next_step's complete arm fires when a snapshot-rule
# step's recorded snapshot differs from bundleShas's recorded snapshot.
# step_snaps is normally populated by the Jira fetch, which is skipped under
# _AUTORELEASE_TESTING=true; seed it directly to test the warning path.

# Warning fires: ecFixes was verified on OLD snap, bundleShas records NEW snap.
# Reset QUIET — a prior test leaves it "true" which would suppress the warning.
_AUTORELEASE_QUIET=""
step_snaps=([ecFixes]="submariner-0-99-OLD" [bundleShas]="submariner-0-99-NEW")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_contains "staleness: warning fires when snapshots differ" \
  "$_stale_err" "stale — snapshot changed since completion"
assert_contains "staleness: --refresh suggestion included" \
  "$_stale_err" "--refresh ecFixes"

# No warning when snapshots match.
step_snaps=([ecFixes]="submariner-0-99-SAME" [bundleShas]="submariner-0-99-SAME")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: no warning when snapshots match" \
  "$_stale_err" "stale — snapshot"

# No warning when bundleShas snap is absent (can't compare; safe direction).
step_snaps=([ecFixes]="submariner-0-99-OLD")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: no warning when bundleShas snap absent" \
  "$_stale_err" "stale — snapshot"

# No warning when step snap is absent (step completed before snapshot tracking).
step_snaps=([bundleShas]="submariner-0-99-NEW")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: no warning when step snap absent" \
  "$_stale_err" "stale — snapshot"

# Time-based rule (cveFixes="3d") must NOT trigger the snapshot-staleness check.
# Guards the `if [ "${STALENESS_RULES[$step]:-}" = "snapshot" ]` gate.
step_snaps=([cveFixes]="submariner-0-99-OLD" [bundleShas]="submariner-0-99-NEW")
declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: time-rule step not snapshot-stale" \
  "$_stale_err" "stale — snapshot"

# Snapshot staleness warning is suppressed when _AUTORELEASE_QUIET=true.
# Mirrors the positive test above but with QUIET=true — ensures the QUIET guard
# covers the staleness path.
_AUTORELEASE_QUIET=true
step_snaps=([ecFixes]="submariner-0-99-OLD" [bundleShas]="submariner-0-99-NEW")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: quiet suppresses snapshot warning" \
  "$_stale_err" "stale — snapshot"
_AUTORELEASE_QUIET=""

# Time-based staleness warning fires when step_timestamps shows a timestamp
# older than the rule (cveFixes="3d"). Seed an epoch timestamp well in the past.
_AUTORELEASE_QUIET=""
step_snaps=()
step_timestamps=([cveFixes]="2000-01-01T00:00:00Z")
declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_contains "staleness: time-rule fires when stale" \
  "$_stale_err" "stale — completed"
assert_contains "staleness: time-rule includes --refresh suggestion" \
  "$_stale_err" "--refresh cveFixes"

# Once upstreamRelease is complete the tag exists: CVE fixes are not redone, so the
# age warning (and its --refresh suggestion) must not fire for cveFixes.
_AUTORELEASE_QUIET=""
declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete [upstreamRelease]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: no cveFixes age warning once upstream is tagged" \
  "$_stale_err" "--refresh cveFixes"
# ...but other time-rule steps keep their warning.
step_timestamps=([rpmLockfiles]="2000-01-01T00:00:00Z")
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_contains "staleness: rpmLockfiles age warning unaffected by upstream tag" \
  "$_stale_err" "--refresh rpmLockfiles"
step_timestamps=([cveFixes]="2000-01-01T00:00:00Z")
declare -A step_statuses=([rpmLockfiles]=complete [versionLabels]=complete \
  [tektonTasks]=complete [cveFixes]=complete)

# The release display must not turn one tagged repository into source completion.
check_step_5_definition=$(sed -n '/^check_step_5() {/,/^}/p' "$(dirname "${BASH_SOURCE[0]}")/../release-status.sh")
step5_output() (
  eval "$check_step_5_definition"
  VERSION=0.99.1 SNAPSHOT=submariner-0-99-candidate
  timeout() {
    [ "$1" = 30 ] || return 2
    [ "${STEP5_TIMEOUT:-false}" = false ] || return 124
    shift
    "$@"
  }
  git() {
    if [[ "$*" == *"/$STEP5_MISSING"* ]] && [ -n "${STEP5_MISSING:-}" ]; then return 0; fi
    if [ "${STEP5_UNREACHABLE:-}" = true ]; then return 1; fi
    printf 'abc\trefs/tags/v0.99.1\n'
  }
  check_step_5
)
STEP5_MISSING="" STEP5_UNREACHABLE=false
assert_contains "all five tags permit source reuse" "$(step5_output)" "Reuse completed upstream"
assert_contains "tagged source still requires exact downstream evidence" "$(step5_output)" "exact snapshot submariner-0-99-candidate"
STEP5_MISSING=lighthouse
assert_contains "partial tag set is incomplete" "$(step5_output)" "tag set is incomplete"
STEP5_MISSING="" STEP5_UNREACHABLE=true
assert_contains "unreachable tag set is unknown" "$(step5_output)" "Could not verify"
STEP5_UNREACHABLE=false STEP5_TIMEOUT=true
assert_contains "timed-out tag set is unknown" "$(step5_output)" "Could not verify"
assert_not_contains "timeout never permits completed source reuse" "$(step5_output)" "Reuse completed upstream"
STEP5_TIMEOUT=false

# Time-based staleness suppressed when _AUTORELEASE_QUIET=true.
_AUTORELEASE_QUIET=true
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_not_contains "staleness: quiet suppresses time-rule warning" \
  "$_stale_err" "stale — completed"
_AUTORELEASE_QUIET=""
step_timestamps=()

# Restore step_snaps (file-scope; persists across sections).
step_snaps=()

echo ""
echo "=== Staleness Rule Configuration Tests (Fix 4) ==="

# Fix 4a: fbcProdUrls must have NO staleness rule.
# The quay.io→registry.redhat.io conversion is a one-time permanent action;
# a time-based rule would falsely re-flag it as stale 75+ days after release.
if [ -n "${STALENESS_RULES[fbcProdUrls]+_}" ]; then
  assert_eq "Fix 4a: fbcProdUrls has no STALENESS_RULES entry (permanent action)" \
    "present" "absent"
else
  assert_eq "Fix 4a: fbcProdUrls has no STALENESS_RULES entry (permanent action)" \
    "absent" "absent"
fi

# Fix 4b: componentStage must have the "snapshot" staleness rule.
# If bundleShas records a newer snapshot after componentStage completes, the
# stage YAML references the old snapshot — release-ls surfaces this so the
# operator can --refresh componentStage before proceeding.
assert_eq "Fix 4b: componentStage STALENESS_RULES entry is 'snapshot'" \
  "${STALENESS_RULES[componentStage]:-}" "snapshot"

# Sanity: other snapshot-rule steps retained (guards against accidental removal).
assert_eq "Fix 4b: ecFixes staleness rule retained" \
  "${STALENESS_RULES[ecFixes]:-}" "snapshot"
assert_eq "Fix 4b: bundleShas staleness rule retained" \
  "${STALENESS_RULES[bundleShas]:-}" "snapshot"

# Sanity: componentStage staleness triggers warning when snapshots differ.
# Uses the same find_next_step path already tested for ecFixes; verifies that
# the rule applies to componentStage specifically.
_AUTORELEASE_QUIET=""
step_snaps=([componentStage]="submariner-0-99-OLD" [bundleShas]="submariner-0-99-NEW")
declare -A step_statuses=([cveFixes]=complete [ecFixes]=complete \
  [rpmLockfiles]=complete [tektonTasks]=complete [versionLabels]=complete \
  [upstreamRelease]=complete [bundleShas]=complete [componentStage]=complete)
_stale_err=$(find_next_step "0.99.1" "z-stream" "FAKE-123" 2>&1 >/dev/null)
assert_contains "Fix 4b: componentStage staleness warning fires" \
  "$_stale_err" "Component stage release"
assert_contains "Fix 4b: componentStage --refresh suggestion" \
  "$_stale_err" "--refresh componentStage"
step_snaps=()
declare -A step_statuses=()

echo ""
echo "=== Dry-run In-Progress Annotation Tests ==="

# run_dry_run annotates in_progress steps inline (e.g., "RPM lockfile updates
# (in_progress)") to visually connect the upfront ⚠ warning to the numbered
# step — without the annotation, operators must mentally match step names across
# two separate blocks. Tests run under _AUTORELEASE_TESTING=true (fetch stubbed),
# so step_statuses is seeded directly.

VERSION="0.99.1"; RELEASE_TYPE="z-stream"; TRACKER="FAKE-123"

# in_progress step is annotated in the numbered list.
declare -A step_statuses=([rpmLockfiles]=in_progress)
dr10=$(run_dry_run 2>&1)
assert_contains "dry-run: in_progress step annotated in numbered list" \
  "$dr10" "RPM lockfile updates (in_progress)"

assert_contains "dry-run: resumed work verifies before dispatch" "$dr10" "first: verify_rpmLockfiles"
assert_contains "dry-run: resumed script is conditional" "$dr10" "if needed after verification, run:"
assert_not_contains "dry-run: resumed verifier does not promise rerun" "$dr10" "runs the script then pauses for review"

# A pending RPM refresh requires the updater after open PRs clear.
dr_refresh=$(step_refresh[rpmLockfiles]=true; run_dry_run 2>&1)
assert_contains "dry-run: RPM refresh is pending" "$dr_refresh" "refresh pending"
assert_contains "dry-run: RPM refresh dispatch waits for PRs" "$dr_refresh" \
  "once no PRs are open, run: scripts/rpm-lockfile-update.sh 0.99.1"
assert_not_contains "dry-run: RPM refresh cannot advance on verification" "$dr_refresh" "advance"

# A non-in_progress step (fresh / no status) has no annotation.
declare -A step_statuses=()
dr10b=$(run_dry_run 2>&1)
assert_not_contains "dry-run: fresh step has no annotation" \
  "$dr10b" "RPM lockfile updates (in_progress)"

echo ""
echo "=== auto_close_verdict Tests (item 9) ==="

# Provably shipped: bundle live AND every in-scope index lists the bundle.
assert_eq "shipped + all in-scope indexes present -> close" \
  "$(auto_close_verdict shipped 7 7)" "close"

# Bundle live but an index still missing the bundle -> hold off.
assert_eq "shipped + partial indexes -> skip" \
  "$(auto_close_verdict shipped 7 6)" "skip"

# Bundle not confirmed live -> never close, even if indexes somehow matched.
assert_eq "not-shipped -> skip" \
  "$(auto_close_verdict not-shipped 7 7)" "skip"
assert_eq "unreachable bundle -> skip" \
  "$(auto_close_verdict unreachable 7 0)" "skip"

# Undeterminable scope (0 OCP versions) -> skip, never a vacuous close.
assert_eq "shipped + empty scope -> skip" \
  "$(auto_close_verdict shipped 0 0)" "skip"

# try_auto_close with an index probe that failed: the hint must not blame
# `oc login` (the probe reads registry credentials, not the cluster login) and
# must name the probe budget, since a timeout is the common cause.
ac_out=$( (
  skopeo() { :; }; oc() { :; }
  prod_bundle_shipped() { PROD_BUNDLE_VERDICT=shipped; }
  get_fbc_ocp_scope() { echo "4-16 4-17"; }
  prod_index_has_bundle() { [ "$1" = 4-16 ] && echo unreachable || echo present; }
  close_release_tracker() { echo "CLOSED"; }
  try_auto_close 0.24.3
) 2>&1 || true)
assert_contains "auto-close unreachable: skipped" "$ac_out" "Auto-close skipped"
assert_contains "auto-close unreachable: pending lists probe failure" "$ac_out" "4.16(unreachable)"
assert_not_contains "auto-close unreachable: not closed" "$ac_out" "CLOSED"
assert_not_contains "auto-close unreachable: no oc login hint" "$ac_out" "oc login"
assert_not_contains "auto-close unreachable: no claim the bundle is missing" "$ac_out" "is not yet in"
assert_contains "auto-close unreachable: names registry login" "$ac_out" "docker login registry.redhat.io"
assert_contains "auto-close unreachable: names probe budget" "$ac_out" "PROD_INDEX_EXTRACT_TIMEOUT"

echo ""
echo "=== STEP_SKILL_HINT Consistency Tests (jira-tracker.sh Fix 2) ==="

# tektonComponents has a STEP_SCRIPT entry so the conductor dispatches via the
# "run" arm.  A STEP_SKILL_HINT entry for it would be dead code and show stale
# text in --dry-run output.  Verify the entry was removed.
if [ -n "${STEP_SKILL_HINT[tektonComponents]+_}" ]; then
  assert_eq "tektonComponents: no STEP_SKILL_HINT (dead code removed)" \
    "present" "absent"
else
  assert_eq "tektonComponents: no STEP_SKILL_HINT (dead code removed)" \
    "absent" "absent"
fi

# Sanity: createBranches has NO STEP_SCRIPT so its hint must still exist.
if [ -n "${STEP_SKILL_HINT[createBranches]+_}" ]; then
  assert_eq "createBranches: STEP_SKILL_HINT retained (no script)" \
    "present" "present"
else
  assert_eq "createBranches: STEP_SKILL_HINT retained (no script)" \
    "absent" "present"
fi

# Every step that has a STEP_SKILL_HINT must NOT also have a STEP_SCRIPT (the
# hint is only reachable when the conductor falls to the "hint" arm, which only
# fires when there is no backing script).
for _hint_step in "${!STEP_SKILL_HINT[@]}"; do
  if [ -n "${STEP_SCRIPT[$_hint_step]+_}" ]; then
    assert_eq "STEP_SKILL_HINT[$_hint_step] has no STEP_SCRIPT (dead-hint guard)" \
      "script-present" "no-script"
  else
    assert_eq "STEP_SKILL_HINT[$_hint_step] has no STEP_SCRIPT (dead-hint guard)" \
      "no-script" "no-script"
  fi
done

echo ""
echo "=== check_bot_branches Tests (tekton-component-setup.sh Fix 1) ==="

# Source tekton-component-setup.sh in test mode so main() doesn't run.
# NOTE: autorelease.sh (sourced above) resets SCRIPT_DIR to scripts/ when
# sourced, so use that value directly — it points to the scripts/ directory.
export _TEKTON_COMPONENT_SETUP_TESTING=true
source "$SCRIPT_DIR/tekton-component-setup.sh"

# gh present, bot branch found → returns 0 (proceed).
gh() {
  echo "konflux-submariner-operator-0-25"
  echo "main"
  echo "release-0.25"
}
cb_rc=0; check_bot_branches "0.25" 2>/dev/null || cb_rc=$?
assert_eq "bot-branch check: branch found → exit 0" "$cb_rc" "0"

# gh present, no matching bot branch → returns 1 with helpful message.
gh() {
  echo "main"
  echo "release-0.25"
}
cb_rc=0; cb_err=""
cb_err=$(check_bot_branches "0.25" 2>&1) || cb_rc=$?
assert_eq "bot-branch check: branch absent → exit 1" "$cb_rc" "1"
assert_contains "bot-branch check: error mentions branch pattern" "$cb_err" "Tekton config PR branches not found"
assert_contains "bot-branch check: error includes gh check command" "$cb_err" "gh api --paginate repos/submariner-io/submariner-operator/branches"

# gh auth/network failure → returns 0 with a non-blocking warning (never blocks).
gh() { return 1; }
cb_rc=0; cb_err=""
cb_err=$(check_bot_branches "0.25" 2>&1) || cb_rc=$?
assert_eq "bot-branch check: gh failure → exit 0 (non-blocking)" "$cb_rc" "0"
assert_contains "bot-branch check: gh failure emits advisory warning" "$cb_err" "Could not reach GitHub"

# gh not present → returns 0 (skip check, not available in all envs).
# Strip PATH so even a real gh binary is invisible to command -v.
_orig_gh_cb=$(declare -f gh)
_no_gh_dir=$(mktemp -d)
_orig_PATH="$PATH"
unset -f gh
PATH="$_no_gh_dir"
cb_rc=0; check_bot_branches "0.25" 2>/dev/null || cb_rc=$?
assert_eq "bot-branch check: gh absent → exit 0 (skip)" "$cb_rc" "0"
PATH="$_orig_PATH"
rm -rf "$_no_gh_dir"
eval "$_orig_gh_cb"  # restore

# Dash version derived correctly: 0.25 → 0-25 in the grep pattern.
gh() { echo "konflux-submariner-operator-0-25"; }
cb_rc=0; check_bot_branches "0.25" 2>/dev/null || cb_rc=$?
assert_eq "bot-branch check: dash-version conversion 0.25→0-25 matches" "$cb_rc" "0"

# Exact version suffix anchor: 0-25 must NOT match 0-250 (longer version).
gh() { echo "konflux-submariner-operator-0-250"; }
cb_rc=0; check_bot_branches "0.25" 2>/dev/null || cb_rc=$?
assert_eq "bot-branch check: suffix anchor prevents 0-250 matching 0-25" "$cb_rc" "1"

# Start-of-line anchor: branch name containing "konflux-" not at position 0
# must NOT produce a false-positive match.
gh() { echo "docs-konflux-bundle-sha-check-0-25"; echo "wip-for-konflux-operator-0-25"; }
cb_rc=0; check_bot_branches "0.25" 2>/dev/null || cb_rc=$?
assert_eq "bot-branch check: ^-anchor rejects mid-name konflux- match" "$cb_rc" "1"

# --paginate must be present in the gh api invocation.  Because check_bot_branches
# calls gh inside a command substitution subshell, a plain variable assignment
# would be lost.  Use a temp file to capture args across the subshell boundary.
_gh_args_file=$(mktemp)
gh() { echo "$*" > "$_gh_args_file"; echo "konflux-submariner-operator-0-25"; }
check_bot_branches "0.25" 2>/dev/null || true
_gh_args_seen=$(cat "$_gh_args_file")
rm -f "$_gh_args_file"
assert_contains "bot-branch check: gh api call includes --paginate" "$_gh_args_seen" "--paginate"

# Restore gh stub for any later tests.
gh() { return 0; }

echo ""
echo "=== get_fbc_ocp_scope Boundary Test (Fix 5a) ==="

# Verify the <= boundary: a FBC YAML dated exactly FBC_DATE_MATCH_WINDOW_SECS
# before the component release must be INCLUDED (the condition is -le, not -lt).
# FBC_DATE_MATCH_WINDOW_SECS = 259200 s = exactly 3 days.
# Choosing dates 3 full days apart (20260103 and 20260106) gives a diff of
# exactly 259200 s at midnight, which must satisfy date_diff_abs -le 259200.
_scope_fixture=$(mktemp -d)
_scope_mm="0.99"
_scope_fvd="0-99-1"
_scope_env="prod"
mkdir -p "$_scope_fixture/releases/$_scope_mm/$_scope_env"
mkdir -p "$_scope_fixture/releases/fbc/4-21/$_scope_env"
# Component release date: 20260106
touch "$_scope_fixture/releases/$_scope_mm/$_scope_env/submariner-$_scope_fvd-$_scope_env-20260106-01.yaml"
# FBC date: exactly 3 days (259200 s) before component = 20260103
touch "$_scope_fixture/releases/fbc/4-21/$_scope_env/submariner-fbc-4-21-$_scope_env-20260103-01.yaml"
_scope_result=$(get_fbc_ocp_scope "$_scope_fixture" "$_scope_mm" "$_scope_fvd" "$_scope_env" "21")
assert_contains "fbc-scope boundary: date diff == window → included (≤ not <)" \
  "$_scope_result" "21"

# One day beyond the window (4 days apart) must be EXCLUDED.
rm -rf "$_scope_fixture/releases/fbc/4-21"
mkdir -p "$_scope_fixture/releases/fbc/4-21/$_scope_env"
# FBC date: 4 days before component = 20260102 → diff = 345600 > 259200
touch "$_scope_fixture/releases/fbc/4-21/$_scope_env/submariner-fbc-4-21-$_scope_env-20260102-01.yaml"
_scope_result2=$(get_fbc_ocp_scope "$_scope_fixture" "$_scope_mm" "$_scope_fvd" "$_scope_env" "21")
assert_eq "fbc-scope boundary: date diff > window → excluded" "$_scope_result2" ""

rm -rf "$_scope_fixture"

echo ""
echo "=== Empty-auth Registry Preflight Test (Fix 5b) ==="

# Complement to the existing empty-object test: verify that an auth key present
# but holding an empty string is also treated as missing credentials (not a
# false ✓). {'auths':{'registry.redhat.io':{'auth':''}}} is produced by some
# credential helpers that blank rather than remove the token on logout.
_pf_empty_str_dir=$(mktemp -d)
printf '{"auths":{"registry.redhat.io":{"auth":""}}}\n' > "$_pf_empty_str_dir/config.json"
_PREFLIGHT_DOCKER_CFG="$_pf_empty_str_dir/config.json"
pf_str=$(run_preflight 2>&1)
assert_contains "preflight registry-empty-str: ⚠ credentials empty" "$pf_str" "credentials empty"
assert_contains "preflight registry-empty-str: docker-login hint" "$pf_str" \
  "docker login registry.redhat.io"
assert_not_contains "preflight registry-empty-str: no false ✓" "$pf_str" \
  "✓ registry.redhat.io — credentials in"
rm -rf "$_pf_empty_str_dir"
_pf_cleanup_registry; _pf_good_registry  # restore good config

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then echo "All $PASS tests passed"
else echo "$FAIL FAILED, $PASS passed"; fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
[ "$FAIL" -eq 0 ] || exit 1
