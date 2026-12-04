#!/usr/bin/env bash
# Tests for bundle-image-update.sh.
# Run: ./scripts/lib/test-bundle-image-update.sh
#
# Sources the real script (main is guarded by BASH_SOURCE != $0, so sourcing runs
# no update). Covers the pure branch-misroute guard assert_expected_branch, which
# is the cross-step safety net keeping the SHA-bump commit off a stray fix branch.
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
echo "=== Bundle Version Label Tests ==="

assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}

LABEL_FIX=$(mktemp -d)
trap 'rm -rf "$LABEL_FIX"' EXIT
printf 'FROM scratch\nLABEL csv-version="0.24.1"\nLABEL version="v0.24.1"\nLABEL release="v0.24.1"\n' >"$LABEL_FIX/stale"
sed 's/0.24.1/0.24.3/g' "$LABEL_FIX/stale" >"$LABEL_FIX/expected"

# Exercise the real main with current SHAs and only the labels needing repair.
# Git is a spy: no branches, index or commits in the caller's repo are changed.
for label_case in sha-only version-bump csv-only version-only release-only unprefixed current missing-version; do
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
    update_config() { :; }; generate_bundle() { :; }; verify_shas() { :; }; print_summary() { :; }
    git() {
      case "$1" in
        rev-parse) [ "$3" = origin/release-0.24 ] ;;
        show)
          case "$2" in
            *:bundle/manifests/*) echo sha256:abc ;;
            *:bundle.Dockerfile.konflux) cat bundle.Dockerfile.konflux ;;
            *) return 1 ;;
          esac
          ;;
        checkout) : ;;
        add) printf '%s\n' "${@:2}" >>staged ;;
        diff) ! { grep -qxF bundle.Dockerfile.konflux staged && ! cmp -s stale bundle.Dockerfile.konflux; } ;;
        commit) echo commit >>commits ;;
        *) return 1 ;;
      esac
    }
    main
  ) >"$LABEL_FIX/output" 2>&1 || LABEL_RC=$?
  if [ "$label_case" = missing-version ]; then
    assert_eq "missing version label does not pass as csv-version" "$LABEL_RC" 1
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
