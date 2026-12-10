#!/usr/bin/env bash
# Update FBC catalog with bundle from Konflux snapshot
#
# Usage: fbc-catalog-update.sh <version> [--snapshot <name>] [--replace <old-version>]
#
# Thin wrapper around the FBC repo's make update-bundle + build-catalogs.
# The FBC repo scripts handle all snapshot queries and template updates.
# Pass the staged or explicit snapshot to `make update-bundle` and forward
# --replace for the REPLACE scenario when set.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/platform.sh"

# Resolve script location before any cd so lib paths work from any clone location
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source jira-tracker.sh early to provide FBC_REPO_DEFAULT before we use it
# below. The include guard makes the later tracker-integration source a no-op.
TRACKER_LIB="${TRACKER_LIB:-$SCRIPT_DIR/lib/jira-tracker.sh}"
# shellcheck source=lib/jira-tracker.sh
[ -f "$TRACKER_LIB" ] && source "$TRACKER_LIB" 2>/dev/null || true
# shellcheck source=lib/git-utils.sh
source "$SCRIPT_DIR/lib/git-utils.sh" 2>/dev/null || true

usage() { echo "Usage: $0 <version> [--snapshot <name>] [--replace <old-version>]" >&2; }

VERSION=""
SNAPSHOT=""
REPLACE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --snapshot) SNAPSHOT="${2:-}"; shift 2 ;;
    --replace)  REPLACE="${2:-}";  shift 2 ;;
    -*)         echo "❌ ERROR: Unknown flag: $1" >&2; usage; exit 1 ;;
    *)          VERSION="$1"; shift ;;
  esac
done
[ -z "$VERSION" ] && { usage; exit 1; }
VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "❌ Expected X.Y.Z after removing the optional leading v, got '$VERSION'." >&2
  exit 1
fi

# FBC_REPO_DEFAULT is the canonical path defined once in lib/jira-tracker.sh.
FBC_REPO="${FBC_REPO:-$FBC_REPO_DEFAULT}"
[ -d "$FBC_REPO" ] || { echo "❌ FBC repo not found at $FBC_REPO" >&2; echo "   Clone: gh repo clone stolostron/submariner-operator-fbc $FBC_REPO" >&2; exit 1; }

# Fail early with a friendly message if not authenticated (make update-bundle
# queries Konflux snapshots). Read-only check — never mutates the cluster.
if ! oc auth can-i get snapshots -n submariner-tenant &>/dev/null; then
  echo "❌ ERROR: Not logged into Konflux cluster" >&2
  echo "   Run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/" >&2
  exit 1
fi

# Tracker integration
TRACKER_LIB="${TRACKER_LIB:-$SCRIPT_DIR/lib/jira-tracker.sh}"
# shellcheck source=/dev/null
[ -f "$TRACKER_LIB" ] && source "$TRACKER_LIB" 2>/dev/null || true
if ! TRACKER=$(find_release_tracker "$VERSION" 2>/dev/null); then
  echo "❌ Could not look up release tracker for $VERSION." >&2
  exit 1
elif [ -z "$TRACKER" ] && [ -z "$SNAPSHOT" ]; then
  echo "⚠️  No release tracker found for $VERSION." >&2
fi
cd "$FBC_REPO"

get_push_snapshot() {
  local json
  if ! json=$(oc get snapshot "$1" -n submariner-tenant -o json) ||
     ! jq -e '.metadata.labels["pac.test.appstudio.openshift.io/event-type"] == "push"' <<< "$json" >/dev/null; then
    echo "❌ Cannot verify that snapshot $1 is a push snapshot." >&2
    return 1
  fi
  printf '%s\n' "$json"
}

# Pre-flight: the stage release pipeline must be Succeeded before we run
# make update-bundle. The bundle URL written by the stage release pipeline
# is what update-bundle pulls from the registry; running it before the
# pipeline succeeds produces a 'not found' error or picks up a stale image.
if [ -n "${TRACKER:-}" ]; then
  if ! _stage_data=$(get_step "$VERSION" "componentStage" "$TRACKER" 2>/dev/null) ||
     ! _stage_rel=$(jq -r '.data.releaseName // empty' <<< "$_stage_data" 2>/dev/null); then
    echo "❌ Could not read componentStage from tracker $TRACKER." >&2
    exit 1
  elif [ -z "$_stage_rel" ]; then
    echo "⚠️  Could not verify stage pipeline from tracker (no releaseName recorded)." >&2
    echo "   Confirm make apply + make watch succeeded for the stage release." >&2
  else
    _stage_prefix="submariner-${VERSION//./-}-stage-"
    _stage_dir="$SCRIPT_DIR/../releases/${VERSION%.*}/stage"
    _latest_yaml=""
    if [ -d "$_stage_dir" ]; then
      # Match create-component-release.sh's prod selection in the release management checkout.
      _latest_yaml=$(find "$_stage_dir" -name "${_stage_prefix}*.yaml" -type f | sort | tail -n 1)
    fi
    _latest_file=${_latest_yaml##*/}
    if [[ "$_stage_rel" != "$_stage_prefix"?* || "$_latest_file" != "$_stage_rel.yaml" ]]; then
      echo "❌ Recorded stage release $_stage_rel does not match the local stage selection for $VERSION." >&2
      if [ -n "$_latest_yaml" ]; then
        echo "   Prod would use local stage release ${_latest_file%.yaml}." >&2
      else
        echo "   Prod found no stage YAML in $_stage_dir." >&2
      fi
      echo "   Update the checkout. If the tracker is stale, confirm the stage succeeded before re-recording it." >&2
      echo "   scripts/autorelease.sh $VERSION --complete componentStage" >&2
      exit 1
    fi
    _stage_release=$(oc get release "$_stage_rel" -n submariner-tenant -o json 2>/dev/null) || _stage_release=""
    _stage_status=$(printf '%s' "$_stage_release" | \
      jq -r '.status.conditions[]? | select(.type == "Released") | .status' 2>/dev/null || true)
    if [ "$_stage_status" != "True" ]; then
      echo "❌ Stage release pipeline not yet Succeeded (status: ${_stage_status:-unknown})" >&2
      echo "   Apply and watch the stage release first:" >&2
      echo "   make apply FILE=<stage-yaml>  &&  make watch NAME=$_stage_rel" >&2
      exit 1
    fi
    # Use the approved stage snapshot so a newer passing build cannot change
    # the bundle cataloged here while componentProd still ships the staged one.
    _stage_snapshot=$(printf '%s' "$_stage_release" | jq -r '.spec.snapshot // empty' 2>/dev/null || true)
    if [ -z "$_stage_snapshot" ]; then
      echo "❌ Could not read spec.snapshot from stage release $_stage_rel" >&2
      exit 1
    fi
    if ! STAGE_NAME="$_stage_rel" STAGE_SNAPSHOT="$_stage_snapshot" yq -e \
        '(.metadata.name == strenv(STAGE_NAME)) and (.spec.snapshot == strenv(STAGE_SNAPSHOT))' "$_latest_yaml" >/dev/null; then
      echo "❌ $_latest_yaml must name release $_stage_rel and snapshot $_stage_snapshot. Update the checkout." >&2
      exit 1
    fi
    # The catalog depends only on the bundle image, and FBC update-bundle accepts
    # only push snapshots, so a stage built from a /retest snapshot is cataloged
    # from a push snapshot with the same bundle.
    _mm_dash="${VERSION%.*}"
    _bundle_image='[.spec.components[] | select(.name == $c)] | select(length == 1) |
      .[0].containerImage | strings | select(test("@sha256:[a-f0-9]{64}$")) | sub(":[^/:@]+@"; "@")'
    if ! _stage_snap_json=$(oc get snapshot "$_stage_snapshot" -n submariner-tenant -o json 2>/dev/null); then
      echo "❌ Could not read stage snapshot $_stage_snapshot. Check cluster access and retry." >&2
      echo "   If the snapshot was garbage-collected, re-stage the release and confirm it succeeded." >&2
      echo "   To re-record the confirmed stage, run scripts/autorelease.sh $VERSION --complete componentStage" >&2
      exit 1
    fi
    if ! _stage_bundle=$(jq -er --arg c "submariner-bundle-${_mm_dash//./-}" "$_bundle_image" \
      <<< "$_stage_snap_json" 2>/dev/null); then
      echo "❌ Could not read the bundle image from stage snapshot $_stage_snapshot" >&2
      exit 1
    fi
    _retry_command="scripts/fbc-catalog-update.sh $VERSION --snapshot <push snapshot>${REPLACE:+ --replace $REPLACE}"
    if [ -n "$SNAPSHOT" ] && [ "$SNAPSHOT" != "$_stage_snapshot" ]; then
      _given_snap_json=$(get_push_snapshot "$SNAPSHOT")
      _given_bundle=$(jq -er --arg c "submariner-bundle-${_mm_dash//./-}" "$_bundle_image" <<< "$_given_snap_json" 2>/dev/null) || _given_bundle=""
      if [ "$_given_bundle" != "$_stage_bundle" ]; then
        echo "❌ Snapshot $SNAPSHOT does not match stage release $_stage_rel snapshot $_stage_snapshot" >&2
        echo "   Pass a push snapshot with the staged bundle $_stage_bundle" >&2
        exit 1
      fi
      echo "✓ Snapshot $SNAPSHOT has the staged bundle from $_stage_snapshot" >&2
    elif [ "$(jq -r '.metadata.labels["pac.test.appstudio.openshift.io/event-type"] // empty' \
        <<< "$_stage_snap_json")" != push ]; then
      echo "❌ Stage snapshot $_stage_snapshot is not a push snapshot; FBC update-bundle needs one." >&2
      echo "   Use a passing push snapshot with the staged bundle $_stage_bundle." >&2
      echo "   $_retry_command" >&2
      echo "   Once the reviewed catalog update is merged and the FBC rebuild succeeds, record the step." >&2
      echo "   scripts/autorelease.sh $VERSION --complete fbcCatalogUpdate" >&2
      exit 1
    else
      SNAPSHOT="$_stage_snapshot"
    fi
    echo "✓ Stage release pipeline succeeded: $_stage_rel" >&2
  fi
fi

if [ -z "$SNAPSHOT" ]; then
  echo "❌ Could not determine a stage snapshot. Pass --snapshot <reviewed component snapshot>." >&2
  exit 1
elif [ -z "$TRACKER" ] || [ -z "$_stage_rel" ]; then
  get_push_snapshot "$SNAPSHOT" >/dev/null
fi

[ -n "${TRACKER:-}" ] && update_step "$VERSION" "fbcCatalogUpdate" "in_progress" '{}' "$TRACKER"

_current_branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$_current_branch" != "main" ]; then
  echo "⚠️  FBC repo is on branch '$_current_branch', not 'main' — switching automatically" >&2
  git checkout main
  _current_branch="main"
fi

# Verify clean working tree
if ! git diff-index --quiet HEAD -- 2>/dev/null; then
  echo "⚠️  FBC repo has uncommitted changes" >&2
  git status --short >&2
fi

MAKE_ARGS=(VERSION="$VERSION" SNAPSHOT="$SNAPSHOT")
[ -n "$REPLACE" ] && MAKE_ARGS+=(REPLACE="$REPLACE")
echo "Running: make update-bundle ${MAKE_ARGS[*]}" >&2
make update-bundle "${MAKE_ARGS[@]}" || {
  rc=$?
  if [ -n "$TRACKER" ] && [ -n "$_stage_rel" ]; then
    echo "   If the snapshot was rejected, pass another passing push snapshot with the staged bundle $_stage_bundle." >&2
    echo "   $_retry_command" >&2
  fi
  exit "$rc"
}

echo "" >&2
echo "Running: make build-catalogs" >&2
make build-catalogs

echo "" >&2

# Resolve fork remote once for both push-log and next-steps output
_gh_user=$(get_gh_user)
_fork=$(fork_remote "$FBC_REPO" "$_gh_user")
_cur_branch=$(git rev-parse --abbrev-ref HEAD)

# Commit if there are changes
if git diff --quiet && git diff --cached --quiet; then
  echo "ℹ️  No changes (catalog already up to date)" >&2
else
  git add catalog-template.yaml catalog-*/
  git commit -s -m "Update FBC catalog for Submariner $VERSION"
  echo "✓ Committed FBC catalog update" >&2

  # Push summary. The rebuild wait (~15-30 min) is surfaced here so it appears
  # in the conductor's Pending Actions trailer alongside the push command.
  # Only emit when a commit was actually created (matches bundle-image-update.sh pattern).
  if [ -n "${AUTORELEASE_PUSH_LOG:-}" ]; then
    printf '\n  cd %s\n  git push %s %s\n  # Wait ~15-30 min for FBC rebuild before re-running\n' \
      "$FBC_REPO" "$_fork" "$_cur_branch" >> "$AUTORELEASE_PUSH_LOG"
  fi
fi

# review level: script stays in_progress. User must push the catalog update and
# wait for the FBC rebuild (~15-30 min), then explicitly mark complete.
if [ -n "${TRACKER:-}" ]; then
  _data=$(snapshot_step_data "$VERSION" "$TRACKER")
fi
echo "" >&2
echo "Next steps:" >&2
echo "  1. Review: git show" >&2
echo "  2. Push: git push $_fork $_cur_branch" >&2
echo "  3. Wait for FBC rebuild (~15-30 min)" >&2
