#!/usr/bin/env bash
# Tests for bundle-image-update.sh.
# Run: ./scripts/lib/test-bundle-image-update.sh
#
# Sources the real script (main is guarded by BASH_SOURCE != $0, so sourcing runs
# no update). Covers the pure branch-misroute guard assert_expected_branch, which
# is the cross-step safety net keeping the SHA-bump commit off a stray fix branch.
# shellcheck disable=SC2034  # globals are read by the sourced scripts
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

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

# A missing tag stops the real main unless it is making a pre-tag candidate.
# require_upstream_tag itself is covered by test-upstream-tags.sh.
tag_gate_main() (
  local tracker_lookup="${2:-found}"
  _git_ls_remote() { :; }
  # shellcheck disable=SC2034  # read by the sourced main
  TRACKER_LIB=/nonexistent ALLOW_PRE_TAG_CANDIDATE="$1"
  check_prerequisites() { :; }
  parse_arguments() { TARGET_VERSION=0.25.0; }
  find_release_tracker() {
    case "$tracker_lookup" in
      failed) return 2 ;;
      absent) return 0 ;;
      *) echo ACM-1 ;;
    esac
  }
  [ "$tracker_lookup" != unavailable ] || unset -f find_release_tracker
  get_step() { echo "{}"; }
  update_step() { echo update_step; }
  find_snapshot() { echo find_snapshot; }
  check_snapshot_operands() { :; }
  check_freshness() { :; }; extract_shas() { :; }; print_summary() { :; }
  # shellcheck disable=SC2120  # called by the sourced main with the tag gate result
  check_component_versions() { echo "check_component_versions $1"; }
  check_origin_already_updated() { return 0; }
  main
)
TAG_RC=0
TAG_SPY=$(tag_gate_main "" 2>/dev/null) || TAG_RC=$?
if [ "$TAG_RC" = 1 ] && [ -z "$TAG_SPY" ]; then echo "  ✓ missing tag stops before any work"; PASS=$((PASS + 1))
else echo "  ✗ missing tag stops before any work (rc $TAG_RC, ran: $TAG_SPY)"; FAIL=$((FAIL + 1)); fi
TAG_RC=0
TAG_SPY=$(tag_gate_main true 2>/dev/null) || TAG_RC=$?
if [ "$TAG_RC" = 0 ] && [[ "$TAG_SPY" == *"check_component_versions false"* ]]; then echo "  ✓ pre-tag candidate skips ancestry checks"; PASS=$((PASS + 1))
else echo "  ✗ pre-tag candidate must skip ancestry checks (rc $TAG_RC, ran: $TAG_SPY)"; FAIL=$((FAIL + 1)); fi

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
  if [ "$2" = snapshots ]; then
    echo "$_snap_name push"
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
echo "=== find_snapshot Rebuilt Operand Tests ==="

assert_snapshot_pins() {  # <desc> <scenario> <want-rc> <output> [allow] [snapshot] [origin matches] [source]
  local rc=0 out scenario="$2"
  out=$(
    # shellcheck disable=SC2034  # consumed by find_snapshot
    SNAPSHOT_ARG="${6-submariner-0-25-old}" ALLOW_REBUILT_OPERANDS="${5:-}"
    local origin_matches="${7:-false}" baseline="${8:-}"
    TRACKER_LIB=/nonexistent
    check_prerequisites() { :; }; parse_arguments() { :; }; require_upstream_tag() { :; }
    find_release_tracker() { echo TEST-1; }
    get_step() { jq -cn --arg s "$baseline" '{data:{sourceSnapshot:$s}}'; }
    update_step() { :; }; check_freshness() { :; }; extract_shas() { :; }
    check_component_versions() { :; }; check_origin_already_updated() { "$origin_matches"; }
    update_config() { :; }; generate_bundle() { :; }; verify_shas() { :; }; commit_changes() { :; }
    print_summary() { echo "Selected: $SNAPSHOT"; }
    snapshot_time() {
      case "$1" in
        *-source) echo "2026-01-01T00:00:00Z" ;;
        *-future) echo "2026-01-01T05:00:00Z" ;;
        *-failed) echo "2026-01-01T04:00:00Z" ;;
        *) echo "2026-01-01T03:00:00Z" ;;
      esac
    }
    oc() {
      local args="$*" pair component digest image
      if [ "$2" = snapshots ]; then
        [[ "$args" == *"-l pac.test.appstudio.openshift.io/event-type in (push,retest-all-comment,incoming)"* ]] || return 1
        [ "$scenario" != list-error ] || return 1
        [ "$scenario" != no-snapshots ] || return 0
        printf '%s\n' 'submariner-0-25-old push <none> <none>' \
          'submariner-0-25-new retest-all-comment operator-on-push <none>' 'submariner-0-25-failed incoming <none> <none>'
        if [[ "$scenario" == labelled-* ]]; then
          # Model the server-side selector and the requested provenance columns.
          if [[ "$args" != *'!pac.test.appstudio.openshift.io/pull-request'* ]]; then
            [[ "$args" == *'.metadata.labels.pac\.test\.appstudio\.openshift\.io/pull-request'* ]] || return 1
            printf '%s\n' "submariner-0-25-merged ${scenario#labelled-} operator-on-push 123" \
              'submariner-0-25-pr-retest retest-all-comment operator-on-push 123'
          fi
          printf '%s\n' 'submariner-0-25-pr-pipeline-retest retest-all-comment operator-on-pull-request <none>'
        fi
      elif [[ "$args" == *"AppStudioTestSucceeded"* ]]; then
        [ "$scenario" != status-error ] || return 1
        if [ "$3" = submariner-0-25-failed ] || [ "$scenario" = fallback ]; then
          echo "False"
        else
          echo "True"
        fi
      elif [[ "$args" == *"creationTimestamp"* ]]; then
        snapshot_time "$3"
      elif [[ "$args" == *"jsonpath="*".containerImage}"* ]]; then
        case "$3" in
          *-source|*-future) echo "quay.io/bundle@sha256:bbbbbbbb" ;;
          *) echo "quay.io/bundle@sha256:aaaaaaaa" ;;
        esac
      elif [[ "$args" == *"-o json"* ]]; then
        [ "$scenario" != json-error ] || return 1
        [ "$scenario" != latest-json-error ] || [ "$3" != submariner-0-25-failed ] || return 1
        if [ "$scenario" = invalid-json ]; then echo invalid; return; fi
        for pair in "${COMPONENT_MAP[@]}" submariner-bundle:bundle subctl:subctl; do
          component="${pair%%:*}"
          [ "$scenario" != missing-operand ] || [ "$component" != nettest ] || continue
          digest=aaaaaaaa
          image="quay.io/old/$component"
          if [ "$3" != submariner-0-25-old ]; then
            image="quay.io/new/$component"  # Compare digests, not repository names.
            if [ "$scenario" = "$component" ] || [ "$scenario" = multiple ] || \
               [ "$scenario" = fallback ]; then digest=bbbbbbbb; fi
            if { [ "$3" = submariner-0-25-failed ] && [ "$scenario" = failed-rebuilt ]; } || \
               [[ "$3" == *-retest ]]; then
              [ "$component" != nettest ] || digest=bbbbbbbb
            fi
          fi
          jq -cn --arg name "$component-0-25" --arg image "$image@sha256:$digest" \
            '{name: $name, containerImage: $image}'
        done | jq -s --arg t "$(snapshot_time "$3")" '{metadata:{creationTimestamp:$t},spec:{components:.}}'
      else
        return 1
      fi
    }
    gh() { return 1; }
    main 2>&1
  ) || rc=$?
  if [ "$rc" = "$3" ] && [[ "$out" == *"$4"* ]]; then
    echo "  ✓ $1"; PASS=$((PASS + 1))
  else
    echo "  ✗ $1 (got rc $rc, want $3; expected '$4'; got: '$out')"; FAIL=$((FAIL + 1))
  fi
}

# Every pinned operand matters, including the operator and nettest. The bundle
# and subctl are present in snapshots but are not pinned via COMPONENT_MAP.
for pair in "${COMPONENT_MAP[@]}"; do
  scenario="${pair%%:*}"
  assert_snapshot_pins "rebuilt $scenario stops explicit pins" "$scenario" 1 "$scenario-0-25"
done
scenario=multiple
assert_snapshot_pins "error lists all rebuilt operands" "$scenario" 1 \
  "submariner-operator-0-25 submariner-gateway-0-25 submariner-route-agent-0-25 submariner-globalnet-0-25 lighthouse-agent-0-25 lighthouse-coredns-0-25 nettest-0-25"
assert_snapshot_pins "error explains the staging failure" "$scenario" 1 "cannot be staged without manual assembly"
assert_snapshot_pins "error recommends waiting for current operands" "$scenario" 1 "Wait for a passing snapshot with the current operands"
assert_snapshot_pins "rebuilt operands require explicit true" "$scenario" 1 "ALLOW_REBUILT_OPERANDS=true" false
assert_snapshot_pins "explicit override warns about rebuilt operands" "$scenario" 0 "WARNING:" true
scenario=failed-rebuilt
assert_snapshot_pins "newer failing build's rebuilt operands stop explicit pins" "$scenario" 1 "nettest-0-25"
assert_snapshot_pins "newest build is accepted while its tests fail" "$scenario" 0 \
  "Selected: submariner-0-25-failed" "" submariner-0-25-failed
assert_snapshot_pins "newer failing build's rebuilt operands stop automatic fallback" "$scenario" 1 \
  "nettest-0-25" "" ""
assert_snapshot_pins "automatic override keeps the newest passing snapshot" "$scenario" 0 \
  "Selected: submariner-0-25-new" true ""
for selection in "" submariner-0-25-new; do
  assert_snapshot_pins "shipping rebuild warns for later operands (selection '$selection')" "$scenario" 0 \
    "WARNING: Operands rebuilt" "" "$selection" true submariner-0-25-source
  assert_snapshot_pins "a new update still rejects later operands (selection '$selection')" "$scenario" 1 \
    "nettest-0-25" "" "$selection" false submariner-0-25-source
  assert_snapshot_pins "unchanged origin without a source still rejects later operands" "$scenario" 1 \
    "nettest-0-25" "" "$selection" true
done
assert_snapshot_pins "a different digest older than the source still rejects later operands" "$scenario" 1 \
  "nettest-0-25" "" "" true submariner-0-25-future
assert_snapshot_pins "the source bundle still rejects later operands" "$scenario" 1 \
  "nettest-0-25" "" "" true submariner-0-25-new
assert_snapshot_pins "unreadable newer operands still stop a shipping rebuild" latest-json-error 1 \
  "Could not compare operand digests" "" "" true submariner-0-25-source
scenario=submariner-bundle
assert_snapshot_pins "bundle rebuild alone is allowed" "$scenario" 0 "Selected: submariner-0-25-old"
scenario=subctl
assert_snapshot_pins "subctl rebuild alone is allowed" "$scenario" 0 "Selected: submariner-0-25-old"
scenario=json-error
assert_snapshot_pins "newest build needs no comparison" "$scenario" 0 \
  "Selected: submariner-0-25-failed" "" submariner-0-25-failed
scenario=multiple
assert_snapshot_pins "default still chooses newest passing snapshot" "$scenario" 0 \
  "Selected: submariner-0-25-new" "" ""
for event in push incoming; do
  assert_snapshot_pins "automatic selection picks labelled $event over older builds and skips newer PR retests" \
    "labelled-$event" 0 "Selected: submariner-0-25-merged" "" ""
done
assert_snapshot_pins "newer passing PR retest cannot displace branch operands" labelled-push 0 "Selected: submariner-0-25-old"
scenario=fallback
assert_snapshot_pins "comparison uses newest build when no tests pass" "$scenario" 1 "nettest-0-25"
assert_snapshot_pins "default still falls back when no tests pass" "$scenario" 0 \
  "Selected: submariner-0-25-failed" "" ""
assert_snapshot_pins "explicit comparison does not need test status" status-error 0 "Selected: submariner-0-25-old"
assert_snapshot_pins "automatic selection still requires test status" status-error 1 "Could not read snapshot status" "" ""
for scenario in no-snapshots list-error json-error latest-json-error missing-operand invalid-json; do
  assert_snapshot_pins "$scenario stops unverifiable pins" "$scenario" 1 "Could not compare operand digests"
  assert_snapshot_pins "$scenario override warns and continues" "$scenario" 0 "WARNING:" true
done

echo ""
echo "=== find_snapshot Manual Snapshot Tests ==="

# Model server-side label filtering, including empty and false-looking values.
oc() {
  if [ "$2" = snapshots ]; then
    if [ "$_built_available" = true ]; then
      echo "submariner-0-25-built push"
    fi
    if [[ "$*" != *'!submariner.io/manual-assemble'* ]]; then
      echo "submariner-0-25-manual push"
    fi
  elif [[ "$*" == *"AppStudioTestSucceeded"* ]]; then
    echo "$_test_status"
  elif [[ "$*" == *"creationTimestamp"* ]]; then
    echo "2026-01-01T03:00:00+00:00"
  elif [[ "$*" == *"-o json"* ]]; then
    if [ "$_manual_label_present" = true ]; then
      jq -cn --arg value "$_manual_label" '{metadata:{labels:{"submariner.io/manual-assemble":$value}}}'
    else
      echo '{"metadata":{}}'
    fi
  fi
}
gh() { return 1; }

_built_available=true
for _test_status in True False; do
  _selection=$(find_snapshot 2>&1)
  if [[ "$_selection" == *"Using snapshot: submariner-0-25-built "* ]]; then
    echo "  ✓ auto selection excludes manual snapshot (tests $_test_status)"; PASS=$((PASS + 1))
  else
    echo "  ✗ auto selection excludes manual snapshot (tests $_test_status): $_selection"; FAIL=$((FAIL + 1))
  fi
done
_built_available=false
_selection_rc=0
_selection=$(find_snapshot 2>&1) || _selection_rc=$?
if [ "$_selection_rc" = 1 ] && [[ "$_selection" == *"No snapshots found"* ]]; then
  echo "  ✓ manual-only list has no automatic candidate"; PASS=$((PASS + 1))
else
  echo "  ✗ manual-only list has no automatic candidate (rc $_selection_rc): $_selection"; FAIL=$((FAIL + 1))
fi

# shellcheck disable=SC2034  # consumed by find_snapshot in the sourced script
SNAPSHOT_ARG=submariner-0-25-manual
_manual_label_present=true
for _manual_label in true '' false; do
  _selection_rc=0
  _selection=$(find_snapshot 2>&1) || _selection_rc=$?
  if [ "$_selection_rc" = 0 ] && [[ "$_selection" == *"Using specified snapshot: $SNAPSHOT_ARG "* ]] &&
     [[ "$_selection" == *"WARNING:"*"$SNAPSHOT_ARG"*"submariner.io/manual-assemble"* ]]; then
    echo "  ✓ explicit manual snapshot allowed with warning (label '$_manual_label')"; PASS=$((PASS + 1))
  else
    echo "  ✗ explicit manual snapshot allowed with warning (label '$_manual_label', rc $_selection_rc): $_selection"; FAIL=$((FAIL + 1))
  fi
done
_manual_label_present=false
_selection=$(find_snapshot 2>&1)
if [[ "$_selection" != *"WARNING:"* ]]; then
  echo "  ✓ explicit built snapshot has no manual warning"; PASS=$((PASS + 1))
else
  echo "  ✗ explicit built snapshot has no manual warning: $_selection"; FAIL=$((FAIL + 1))
fi
# shellcheck disable=SC2034  # consumed by find_snapshot in the sourced script
SNAPSHOT_ARG=""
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
    gh() {
      case "$*" in
        *commits/v0.25.0*) echo abc ;;
        *contents/package/Dockerfile.*) printf 'RUN go build -ldflags "-X main.version=%s"\nLABEL version="v0.25.0"\n' "$GATE_DOCKERFILE_VERSION" ;;
        *) return 1 ;;
      esac
    }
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

assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}

echo ""
echo "=== Tracker Lookup Tests ==="

TAG_RC=0
TAG_SPY=$(tag_gate_main true failed 2>&1) || TAG_RC=$?
assert_eq "failed tracker lookup stops with a clear error" "$TAG_RC:$TAG_SPY" \
  '1:ERROR: Could not look up Jira release tracker for 0.25.0'
for tracker_lookup in absent unavailable; do
  TAG_RC=0
  TAG_SPY=$(tag_gate_main true "$tracker_lookup" 2>/dev/null) || TAG_RC=$?
  assert_eq "$tracker_lookup tracker lookup still allows standalone selection" \
    "$TAG_RC:$(grep -Ex 'find_snapshot|update_step' <<< "$TAG_SPY" || true)" '0:find_snapshot'
done

echo ""
echo "=== Bundle Version Label Tests ==="

LABEL_FIX=$(mktemp -d)
trap 'rm -rf "$LABEL_FIX"' EXIT
printf 'FROM scratch\nLABEL csv-version="0.24.1"\nLABEL version="v0.24.1"\nLABEL release="v0.24.1"\n' >"$LABEL_FIX/stale"
sed 's/0.24.1/0.24.3/g' "$LABEL_FIX/stale" >"$LABEL_FIX/expected"

# Exercise the real main for label-only repairs and the SHA-only bootstrap.
# Git is a spy: no branches, index or commits in the caller's repo are changed.
for label_case in sha-only version-bump csv-only version-only release-only unprefixed current missing-version bootstrap-update bootstrap-current missing-local; do
  cp "$LABEL_FIX/stale" "$LABEL_FIX/bundle.Dockerfile.konflux"
  [ "$label_case" != current ] || cp "$LABEL_FIX/expected" "$LABEL_FIX/bundle.Dockerfile.konflux"
  [ "$label_case" != missing-version ] || sed -i '/LABEL version=/d' "$LABEL_FIX/bundle.Dockerfile.konflux"
  case "$label_case" in
    csv-only|version-only|release-only)
      cp "$LABEL_FIX/expected" "$LABEL_FIX/bundle.Dockerfile.konflux"
      label="${label_case%-only}"
      [ "$label" != csv ] || label=csv-version
      sed -i "/^LABEL $label=/s/0.24.3/0.24.1/" "$LABEL_FIX/bundle.Dockerfile.konflux"
      ;;
    unprefixed) sed -i 's/="v/="/g' "$LABEL_FIX/bundle.Dockerfile.konflux" ;;
    bootstrap-*|missing-local) rm -f "$LABEL_FIX/bundle.Dockerfile.konflux" ;;
  esac
  LABEL_RC=0
  (
    cd "$LABEL_FIX"
    # shellcheck disable=SC2034  # Globals consumed by the sourced main.
    TRACKER_LIB=/nonexistent VERSION_DOT=0.24 TARGET_VERSION=v0.24.3 UPDATE_TYPE=sha-only PR_BRANCH=bundle-labels
    # shellcheck disable=SC2034  # Consumed by commit_changes.
    [ "$label_case" != version-bump ] || UPDATE_TYPE=version-bump
    # shellcheck disable=SC2034  # Read by check_origin_already_updated.
    COMPONENT_SHAS[submariner-operator]=sha256:abc
    check_prerequisites() { :; }; parse_arguments() { :; }
    find_release_tracker() { :; }; require_upstream_tag() { :; }
    find_snapshot() { :; }; extract_shas() { :; }; check_component_versions() { :; }
    check_snapshot_operands() { :; }
    update_config() { echo update_config; }; generate_bundle() { :; }; verify_shas() { :; }; print_summary() { :; }
    git() {
      case "$1" in
        rev-parse) [ "$3" = origin/release-0.24 ] ;;
        cat-file) [ "$2:$3" = '-e:origin/release-0.24:bundle.Dockerfile.konflux' ] && [[ "$label_case" != bootstrap-* ]] ;;
        show)
          case "$2" in
            *:bundle/manifests/*)
              local digest=abc
              case "$label_case" in bootstrap-update|missing-local) digest=def ;; esac
              cat <<CSV
spec:
  version: 0.24.3
  relatedImages:
  - {name: submariner-operator, image: quay.io/op@sha256:abc}
  install:
    spec:
      deployments:
      - name: submariner-operator
        spec:
          template:
            spec:
              containers:
              - env:
                - name: RELATED_IMAGE_submariner-operator
                  value: quay.io/op@sha256:$digest
                image: quay.io/op@sha256:abc
                name: submariner-operator
CSV
              ;;
            *:"$CONFIG_FILE")
              printf -- '- op: replace\n  path: /spec/template/spec/containers/0/image\n  value: quay.io/op@sha256:abc\n' ;;
            *:bundle.Dockerfile.konflux)
              if [ "$label_case" = missing-local ]; then cat stale; else cat bundle.Dockerfile.konflux; fi ;;
            *) return 1 ;;
          esac
          ;;
        checkout) : ;;
        add) printf '%s\n' "${@:2}" >>staged ;;
        diff)
          [ "$label_case" != bootstrap-update ] && \
            ! { grep -qxF bundle.Dockerfile.konflux staged && ! cmp -s stale bundle.Dockerfile.konflux; } ;;
        commit) echo commit >>commits ;;
        *) return 1 ;;
      esac
    }
    main
  ) >"$LABEL_FIX/output" 2>&1 || LABEL_RC=$?
  if [ "$label_case" = missing-version ]; then
    assert_eq "missing version label does not pass as csv-version" "$LABEL_RC" 1
  elif [ "$label_case" = missing-local ]; then
    assert_eq "origin Dockerfile missing locally stops with setup advice" \
      "$LABEL_RC:$(grep -F 'Run bundle setup first' "$LABEL_FIX/output" || true)" \
      '1:Run bundle setup first: /konflux-bundle-setup 0.24'
    assert_eq "missing local Dockerfile stops before updating config" \
      "$(grep -x update_config "$LABEL_FIX/output" || true)" ""
  elif [[ "$label_case" == bootstrap-* ]]; then
    assert_eq "$label_case succeeds without a bundle Dockerfile" "$LABEL_RC" 0
    assert_eq "$label_case does not stage the missing Dockerfile" \
      "$(grep -xF bundle.Dockerfile.konflux "$LABEL_FIX/staged" 2>/dev/null || true)" ""
    if [ "$label_case" = bootstrap-update ]; then
      assert_eq "bootstrap update reports skipped labels once" \
        "$(grep -cF 'Skipping bundle version labels: bundle.Dockerfile.konflux is absent' "$LABEL_FIX/output" || true)" 1
      assert_eq "bootstrap stages and commits the SHA update" "$(cat "$LABEL_FIX/commits" 2>/dev/null || true)" commit
    else
      assert_eq "current bootstrap pins skip the commit" "$(cat "$LABEL_FIX/commits" 2>/dev/null || true)" ""
      assert_eq "current bootstrap pins skip staging" "$(cat "$LABEL_FIX/staged" 2>/dev/null || true)" ""
    fi
  else
    assert_eq "$label_case update succeeds" "$LABEL_RC" 0
    LABEL_CONTENT=$(cat "$LABEL_FIX/bundle.Dockerfile.konflux")
    assert_eq "$label_case labels match target" "$LABEL_CONTENT" "$(cat "$LABEL_FIX/expected")"
    if [ "$label_case" = current ]; then
      assert_eq "matching origin labels and SHAs skip the commit" "$(cat "$LABEL_FIX/commits" 2>/dev/null || true)" ""
    else
      assert_eq "$label_case labels alone produce a commit" "$(cat "$LABEL_FIX/commits" 2>/dev/null || true)" commit
      (cd "$LABEL_FIX"; TARGET_VERSION=0.24.3 update_dockerfile_labels) >/dev/null
      assert_eq "$label_case repeated label update is a no-op" "$(cat "$LABEL_FIX/bundle.Dockerfile.konflux")" "$LABEL_CONTENT"
    fi
  fi
  rm -f "$LABEL_FIX/staged" "$LABEL_FIX/commits"
done

echo "=== check_origin_already_updated Tests ==="

assert_origin_updated() {  # <desc> <want-rc>
  local rc=0 out
  out=$(cd "$LABEL_FIX" && check_origin_already_updated) || rc=$?
  if [ "$rc" = "$2" ] && { [ "$rc" = 0 ] || [ -z "$out" ]; }; then
    echo "  ✓ $1"; PASS=$((PASS + 1))
  else
    echo "  ✗ $1 (got rc $rc, want $2; output: $out)"; FAIL=$((FAIL + 1))
  fi
}

# Stub only the remote-ref reads; these tests need no repository or network.
git() {
  case "$*" in
    "rev-parse --verify origin/release-0.25") return 0 ;;
    "cat-file -e origin/release-0.25:bundle.Dockerfile.konflux") return 0 ;;
    "show origin/release-0.25:bundle/manifests/submariner.clusterserviceversion.yaml")
      printf '%s\n' "$_origin_csv" ;;
    "show origin/release-0.25:bundle.Dockerfile.konflux")
      printf 'LABEL csv-version="%s"\nLABEL version="v0.25.0"\nLABEL release="v0.25.0"\n' "$_origin_label" ;;
    "show origin/release-0.25:$CONFIG_FILE")
      printf -- '- op: add\n  path: /spec/template/spec/containers/0/env/-\n  value:\n    name: RELATED_IMAGE_submariner-operator\n    value: quay.io/op@%s\n' "${COMPONENT_SHAS[submariner-operator]}"
      printf -- '- op: replace\n  path: /spec/template/spec/containers/0/image\n  value: quay.io/op@%s\n' "${COMPONENT_SHAS[submariner-operator]}" ;;
    *) return 1 ;;
  esac
}
# shellcheck disable=SC2034  # consumed by check_origin_already_updated
VERSION_DOT=0.25
TARGET_VERSION=0.25.0
COMPONENT_SHAS=()
_origin_label="$TARGET_VERSION"
_origin_csv=$(cat <<CSV
spec:
  version: $TARGET_VERSION
  install:
    spec:
      deployments:
      - name: submariner-operator
        spec:
          template:
            spec:
              containers:
              - env:
CSV
)
_pin_index=0
_related_images=$'\n  relatedImages:'
for _image in submariner-operator submariner-gateway submariner-routeagent submariner-globalnet \
              submariner-lighthouse-agent submariner-lighthouse-coredns submariner-nettest \
              submariner-metrics-proxy; do
  _pin_index=$((_pin_index + 1))
  printf -v _sha 'sha256:%064d' "$_pin_index"
  _repo="$_image"
  if [ "$_image" = submariner-metrics-proxy ]; then
    _sha="${COMPONENT_SHAS[submariner-nettest]}"
    _repo=submariner-nettest
  fi
  _ref="registry.redhat.io/submariner/$_repo@$_sha"
  COMPONENT_SHAS["$_image"]="$_sha"
  _origin_csv+=$'\n'"                - name: RELATED_IMAGE_$_image"
  _origin_csv+=$'\n'"                  value: $_ref"
  # Both variables use the single unnamed nettest entry in the generated CSV.
  if [ "$_image" != submariner-metrics-proxy ]; then
    _related_images+=$'\n'"  - {name: \"${_image#submariner-nettest}\", image: $_ref}"
  fi
done
_deployment_sha="${COMPONENT_SHAS[submariner-operator]}"
_origin_csv+=$'\n'"                image: quay.io/op@$_deployment_sha"
_origin_csv+=$'\n'"                name: submariner-operator"
_origin_csv+="$_related_images"
_matching_csv="$_origin_csv"
assert_origin_updated "all pins, deployment image and CSV version match" 0
printf -v _stale_sha 'sha256:%064d' 99
for _image in submariner-gateway submariner-nettest; do
  _origin_csv=$(sed "/^  - {.*$_image@/s/${COMPONENT_SHAS[$_image]}/$_stale_sha/" <<< "$_matching_csv")
  assert_origin_updated "stale $_image in relatedImages requires an update" 1
  _origin_csv=$(sed "/^  - {.*$_image@/d" <<< "$_matching_csv")
  assert_origin_updated "missing $_image in relatedImages requires an update" 1
done
_origin_csv="${_matching_csv/image: quay.io\/op@$_deployment_sha/image: quay.io\/op@$_stale_sha}"
assert_origin_updated "stale operator deployment image requires an update despite current pins" 1
_origin_csv="$_matching_csv"
_origin_label=0.24.0
assert_origin_updated "stale origin labels require an update despite missing local Dockerfile" 1
_origin_label="$TARGET_VERSION"

# Each operand can rebuild independently while the operator stays unchanged.
for _image in "${!COMPONENT_SHAS[@]}"; do
  _saved_sha="${COMPONENT_SHAS[$_image]}"
  printf -v COMPONENT_SHAS["$_image"] 'sha256:%064d' 99
  assert_origin_updated "changed $_image pin requires an update" 1
  COMPONENT_SHAS["$_image"]="$_saved_sha"
done

# All selected digests still occur, but at the wrong image references.
_origin_csv="${_matching_csv//RELATED_IMAGE_submariner-gateway/RELATED_IMAGE_swapped}"
_origin_csv="${_origin_csv//RELATED_IMAGE_submariner-globalnet/RELATED_IMAGE_submariner-gateway}"
_origin_csv="${_origin_csv//RELATED_IMAGE_swapped/RELATED_IMAGE_submariner-globalnet}"
assert_origin_updated "digests under other image names do not match" 1

_origin_csv="${_matching_csv/  version: 0.25.0/  version: 0.24.0}"
assert_origin_updated "matching pins with a different CSV version require an update" 1
unset -f git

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
  if { [ "$_FAIL_SOURCE_WRITE" = true ] && jq -e '.sourceSnapshot' <<< "$4" >/dev/null; } ||
     { [ "${_FAIL_COMPLETE_WRITE:-}" = true ] && [ "$3" = complete ]; }; then
    [ "${6:-}" != --strict ]
    return $?
  fi
  _BUNDLE_RECORD=$(jq -cn --arg status "$3" --argjson data "$4" \
    '{status:$status,timestamp:"2026-11-01T00:00:00Z",data:$data}')
  _BUNDLE_WRITES+=("$_BUNDLE_RECORD")
}
find_snapshot() { SNAPSHOT="$_SELECTED"; }
_select_latest_snapshot() { echo "$_SELECTED"; }
extract_shas() { :; }
check_component_versions() { :; }
check_origin_already_updated() { "$_ALREADY_UPDATED"; }
update_config() { :; }
generate_bundle() { :; }
update_dockerfile_labels() { :; }
verify_shas() { :; }
commit_changes() { COMMIT_CREATED=true; }
get_gh_user() { echo test-user; }
fork_remote() { echo test-fork; }
git() { [ "$1" != cat-file ]; }
AUTORELEASE_PUSH_LOG="$LABEL_FIX/push-ready"
oc() {
  if [[ "$*" == *creationTimestamp* ]]; then
    if [ "$3" = snap-source ]; then echo 2026-01-01T00:00:00Z; else echo "${_SHIPPING_TIME-2026-01-02T00:00:00Z}"; fi
    return
  fi
  case "$3" in
    snap-source|snap-unrelated) echo 'quay.io/bundle@sha256:aaaa' ;;
    snap-rebuilt) echo 'quay.io/bundle@sha256:bbbb' ;;
    *) return 1 ;;
  esac
}

main >/dev/null
assert_eq "PR run stays in_progress" "$(jq -r '.status' <<< "$_BUNDLE_RECORD")" in_progress
assert_eq "PR run records source snapshot" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
assert_eq "PR run records version" "$(jq -r '.data.version' <<< "$_BUNDLE_RECORD")" 0.25.0
assert_eq "PR source is not recorded as shipping snapshot" "$(jq -r '.data.snapshot // empty' <<< "$_BUNDLE_RECORD")" ""
assert_eq "successful source write queues publication" \
  "$(grep -cF 'gh pr create' "$AUTORELEASE_PUSH_LOG" || true)" 1
_pr_record="$_BUNDLE_RECORD"

_ALREADY_UPDATED=true
for _SELECTED in snap-source snap-unrelated; do
  _BUNDLE_RECORD="$_pr_record" _BUNDLE_WRITES=() _pending_rc=0
  main >"$LABEL_FIX/pending" 2>&1 || _pending_rc=$?
  assert_eq "pending rebuild ($_SELECTED) exits successfully" "$_pending_rc" 0
  assert_eq "pending rebuild ($_SELECTED) keeps the source and no shipping snapshot" \
    "$(jq -c '[.status,.data.sourceSnapshot,.data.snapshot]' <<< "$_BUNDLE_RECORD")" \
    '["in_progress","snap-source",null]'
  assert_eq "pending rebuild asks for a rerun" "$(grep -ic 'rerun.*after the rebuild' "$LABEL_FIX/pending" || true)" 1
done
_BUNDLE_RECORD=${_pr_record//snap-source/snap-gone}
_SELECTED=snap-gone main >/dev/null
assert_eq "unreadable baseline selected again keeps bundleShas pending" \
  "$_BUNDLE_RECORD" "${_pr_record//snap-source/snap-gone}"
_gate_rc=0
_gate_out=$(SNAPSHOT_NAME=snap-gone assert_bundle_rebuilt 2>&1) || _gate_rc=$?
assert_eq "stage rejects the same unreadable baseline with the stale-bundle error" \
  "$_gate_rc:$(grep -cF 'ERROR: Stale bundle' <<< "$_gate_out" || true)" "1:1"
main >/dev/null
assert_eq "unreadable source retains completion behavior" \
  "$(jq -c '[.status,.data.sourceSnapshot,.data.snapshot]' <<< "$_BUNDLE_RECORD")" \
  '["complete","snap-gone","snap-unrelated"]'
_BUNDLE_RECORD="$_pr_record"
_SELECTED=snap-rebuilt _ALREADY_UPDATED=true _BUNDLE_WRITES=() COMMIT_CREATED=false
main >/dev/null
assert_eq "rerun start preserves source" "$(jq -r '.data.sourceSnapshot' <<< "${_BUNDLE_WRITES[0]}")" snap-source
assert_eq "rerun completes" "$(jq -r '.status' <<< "$_BUNDLE_RECORD")" complete
assert_eq "rerun completion preserves source" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
assert_eq "rerun records rebuilt shipping snapshot" "$(jq -r '.data.snapshot' <<< "$_BUNDLE_RECORD")" snap-rebuilt
_completed_record="$_BUNDLE_RECORD"
for _SHIPPING_TIME in 2025-12-31T00:00:00Z 2026-01-01T00:00:00Z; do
  _BUNDLE_RECORD="$_pr_record" _rerun_rc=0
  main >"$LABEL_FIX/time-check" 2>&1 || _rerun_rc=$?
  assert_eq "shipping snapshot at $_SHIPPING_TIME stops without completion" \
    "$_rerun_rc:$_BUNDLE_RECORD" "1:$_pr_record"
  assert_eq "time check asks for a snapshot after the source" \
    "$(grep -ic 'snapshot.*after snap-source' "$LABEL_FIX/time-check" || true)" 1
done
_SHIPPING_TIME='' main >/dev/null
assert_eq "unknown creation time still permits completion" "$_BUNDLE_RECORD" "$_completed_record"
unset _SHIPPING_TIME

_SELECTED=snap-source SNAPSHOT_ARG=snap-source main >"$LABEL_FIX/source-rerun"
assert_eq "rerun with --snapshot source keeps the completed shipping record" "$_BUNDLE_RECORD" "$_completed_record"
assert_eq "source rerun reports the retained shipping snapshot" \
  "$(grep -ic 'complete.*snap-rebuilt' "$LABEL_FIX/source-rerun" || true)" 1
_BUNDLE_RECORD="$_completed_record"
_rerun_rc=0
(
  trap 'echo "$_BUNDLE_RECORD" >"$LABEL_FIX/record-after-failure"' EXIT
  find_snapshot() { exit 1; }
  main
) >/dev/null 2>&1 || _rerun_rc=$?
assert_eq "failed rerun preserves the complete record" \
  "$_rerun_rc:$(cat "$LABEL_FIX/record-after-failure")" "1:$_completed_record"
for _prior_record in "$_completed_record" "$_pr_record"; do
  (
    _BUNDLE_RECORD="$_prior_record" _ALREADY_UPDATED=false COMMIT_CREATED=false
    commit_changes() { :; }
    main >/dev/null
    echo "$_BUNDLE_RECORD"
  ) >"$LABEL_FIX/no-commit-record"
  assert_eq "rerun with nothing to commit preserves $(jq -r '.status' <<< "$_prior_record") provenance" \
    "$(cat "$LABEL_FIX/no-commit-record")" "$_prior_record"
done
_ALREADY_UPDATED=false main >/dev/null
assert_eq "new SHA-update commit replaces the baseline" \
  "$(jq -c '[.status,.data.sourceSnapshot,.data.snapshot]' <<< "$_BUNDLE_RECORD")" \
  '["in_progress","snap-rebuilt",null]'
_BUNDLE_RECORD="$_completed_record"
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
main >/dev/null
assert_eq "rerun after --complete retains source" "$(jq -r '.data.sourceSnapshot' <<< "$_BUNDLE_RECORD")" snap-source
handle_step_override 0.25.0 bundleShas in_progress TEST-1 2>/dev/null
main >/dev/null
assert_eq "--refresh → idempotent rerun records unknown source explicitly" \
  "$(jq -c '.data | with_entries(select(.key == "sourceSnapshot"))' <<< "$_BUNDLE_RECORD")" \
  '{"sourceSnapshot":null}'
assert_eq "--refresh → idempotent rerun keeps the rebuilt shipping snapshot" \
  "$(jq -r '.data.snapshot' <<< "$_BUNDLE_RECORD")" snap-rebuilt
SNAPSHOT_NAME=snap-rebuilt
_gate_rc=0
_gate_out=$(assert_bundle_rebuilt 2>&1) || _gate_rc=$?
assert_eq "--refresh → idempotent rerun → rebuilt stage gate passes" "$_gate_rc" 0
assert_eq "stage warns when the pre-rebuild baseline is unavailable" \
  "$(grep -cF 'no bundleShas snapshot recorded' <<< "$_gate_out" || true)" 1

# A failed required provenance write must not report a successful SHA update.
_BUNDLE_RECORD='{}' _ALREADY_UPDATED=false _FAIL_SOURCE_WRITE=true
AUTORELEASE_PUSH_LOG="$LABEL_FIX/push-after-failure"
_write_rc=0
main >"$LABEL_FIX/failed-write" 2>&1 || _write_rc=$?
assert_eq "failed source write stops the PR run" "$_write_rc" 1
assert_eq "failed source write leaves no publication commands in output" \
  "$(grep -cF 'Push PR branch:' "$LABEL_FIX/failed-write" || true)" 0
assert_eq "failed source write queues no publication commands" \
  "$(cat "$AUTORELEASE_PUSH_LOG" 2>/dev/null || true)" ""
_FAIL_SOURCE_WRITE=false _FAIL_READ=true _BUNDLE_RECORD="$_pr_record"
_write_rc=0
main >"$LABEL_FIX/failed-read" 2>&1 || _write_rc=$?
assert_eq "failed tracker read cannot erase the source" "$_write_rc" 1
assert_eq "failed tracker read identifies the step and asks for a retry" \
  "$(grep -ic 'read.*bundleShas.*retry' "$LABEL_FIX/failed-read" || true)" 1
assert_eq "failed read leaves tracker unchanged" "$_BUNDLE_RECORD" "$_pr_record"
_write_rc=0
_FAIL_READ=false _FAIL_COMPLETE_WRITE=true _ALREADY_UPDATED=true main >/dev/null 2>&1 || _write_rc=$?
assert_eq "failed already-updated completion write exits non-zero" "$_write_rc" 1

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
