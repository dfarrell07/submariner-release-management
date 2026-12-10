#!/usr/bin/env bash
# Update bundle component image SHAs from Konflux snapshots
#
# Usage: bundle-image-update.sh [X.Y|X.Y.Z] [--snapshot name]
#
# Arguments:
#   X.Y|X.Y.Z: Target version (auto-detected from branch if omitted).
#               X.Y defaults to X.Y.0.
#   --snapshot: Use specific snapshot instead of auto-detecting latest passing.
#
# What it does:
#   - Navigates to submariner-operator repo (auto-detects or uses default path)
#   - Stops if v<target> is not on all five component repos, unless
#     ALLOW_PRE_TAG_CANDIDATE=true is set (warns)
#   - Queries Konflux for latest passing snapshot (or uses --snapshot arg)
#   - Checks selected operands against the latest build. Later operand rebuilds
#     warn when recording an already rebuilt bundle. Other mismatches require an override.
#   - Extracts 7 component SHAs (8 total with metrics-proxy duplicate)
#   - Updates config/manager/patches/related-images.deployment.config.yaml
#   - Runs make bundle to regenerate manifests
#   - Updates Dockerfile labels to the target version
#   - Verifies all SHAs match snapshot
#   - Creates single commit with all changes
#
# Exit codes:
#   0: Success (all steps completed)
#   1: Failure (prerequisites, validation, or step failed)

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/platform.sh"

# Resolve script location before any cd so lib paths work from any clone location
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/git-utils.sh
source "$SCRIPT_DIR/lib/git-utils.sh" 2>/dev/null || true
# shellcheck source=lib/dockerfile-version.sh
source "$SCRIPT_DIR/lib/dockerfile-version.sh"
# shellcheck source=lib/integration-tests.sh
source "$SCRIPT_DIR/lib/integration-tests.sh"

# ━━━ CONSTANTS ━━━

readonly OPERATOR_REPO="$HOME/go/src/submariner-io/submariner-operator"
readonly CONFIG_FILE="config/manager/patches/related-images.deployment.config.yaml"

# Component mapping: snapshot-component-suffix:related-image-var-name
readonly COMPONENT_MAP=(
  "submariner-operator:submariner-operator"
  "submariner-gateway:submariner-gateway"
  "submariner-route-agent:submariner-routeagent"
  "submariner-globalnet:submariner-globalnet"
  "lighthouse-agent:submariner-lighthouse-agent"
  "lighthouse-coredns:submariner-lighthouse-coredns"
  "nettest:submariner-nettest"
)

# ━━━ GLOBAL VARIABLES ━━━

VERSION_DOT=""
VERSION_DASH=""
CURRENT_VERSION=""
TARGET_VERSION=""
UPDATE_TYPE=""
SNAPSHOT_ARG=""
SNAPSHOT=""
BRANCH=""
PR_BRANCH=""  # named branch for the SHA-bump PR (set in parse_arguments)

# SHA variables (set during extract_shas)
declare -A COMPONENT_SHAS

# ━━━ HELPERS ━━━

die() {
  echo "ERROR: $1"
  [ -n "${2:-}" ] && echo "$2"
  exit 1
}

# shellcheck source=lib/upstream-tags.sh
source "$SCRIPT_DIR/lib/upstream-tags.sh"

# ━━━ STEP 0: PREREQUISITES AND ARGUMENTS ━━━

check_prerequisites() {
  echo "=== Bundle Image Update ==="
  echo ""

  # Check bash version (need 4.0+ for associative arrays)
  local BASH_MAJOR
  BASH_MAJOR=$(bash -c 'echo ${BASH_VERSINFO[0]}' 2>/dev/null)
  if [ -z "$BASH_MAJOR" ]; then
    BASH_MAJOR=$(bash --version 2>/dev/null | head -1 | sed -nE 's/.*version ([0-9]+).*/\1/p')
  fi

  if [ -z "$BASH_MAJOR" ] || [ "$BASH_MAJOR" -lt 4 ]; then
    local BASH_VER
    BASH_VER=$(bash --version 2>/dev/null | head -1 || echo "unknown")
    die "Bash 4.0+ required (current: $BASH_VER)" \
      "Associative arrays needed for component mapping"
  fi

  command -v yq >/dev/null 2>&1 || die "yq is required to read the bundle CSV"

  # Check oc login
  if oc auth can-i get snapshots -n submariner-tenant &>/dev/null; then
    echo "Logged into Konflux cluster"
  else
    die "Not logged into Konflux cluster" \
      "Run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/"
  fi

  # Navigate to submariner-operator repo
  local REPO_NAME
  REPO_NAME=$(basename "$(pwd)" 2>/dev/null)
  if [ "$REPO_NAME" != "submariner-operator" ]; then
    echo "Not in submariner-operator, changing directory..."

    if [ ! -d "$OPERATOR_REPO" ]; then
      die "Repository not found at $OPERATOR_REPO"
    fi

    cd "$OPERATOR_REPO"
    echo "Changed to: $(pwd)"
  fi

  # Fetch remote state so version detection and stale guards use current data.
  # Best-effort: skip on error (airgapped, yubikey-locked) so the script stays
  # usable offline. Use --quiet to avoid noisy "From github.com/..." output.
  echo "Fetching remote state..."
  git fetch origin --quiet 2>/dev/null && echo "Remote fetched" || \
    echo "WARNING: git fetch failed (continuing with local state)"

  BRANCH=$(git rev-parse --abbrev-ref HEAD)

  echo "Prerequisites verified"
  echo ""
}

# Cross-step branch-misroute guard. bundle-image-update commits the SHA bump onto
# whatever branch submariner-operator has checked out (commit_changes) and prints
# `push origin $BRANCH`. If a prior release step (e.g. the cveFixes CVE-fix tooling)
# left the repo parked on its own `fix-*` branch, the bump would silently land there
# instead of release-<X.Y> — the documented cross-step branch hazard (see plan
# "Known bugs"). Assert the checkout is an *intended* bundle branch for this version:
# the release branch, or the Konflux bundle bot branch (Y-stream step 3b). Returns
# non-zero for anything else (a stray fix branch, detached HEAD, or wrong version).
assert_expected_branch() {
  local branch="$1" version_dot="$2" version_dash="$3"
  case "$branch" in
    "release-$version_dot"|"konflux-submariner-bundle-$version_dash") return 0 ;;
  esac
  return 1
}

parse_arguments() {
  local VERSION_ARG=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --snapshot)
        if [ -z "${2:-}" ]; then
          die "--snapshot requires a value" \
            "Usage: bundle-image-update.sh [X.Y|X.Y.Z] [--snapshot name]"
        fi
        SNAPSHOT_ARG="$2"
        shift 2
        ;;
      *)
        if [ -z "$VERSION_ARG" ]; then
          VERSION_ARG="$1"
        else
          die "Unexpected argument: $1" \
            "Usage: bundle-image-update.sh [X.Y|X.Y.Z] [--snapshot name]"
        fi
        shift
        ;;
    esac
  done

  # Extract version from branch if not provided. Only the two branches this script
  # legitimately commits onto are recognized (release + bundle bot); any other
  # branch dies below rather than guessing a version and risking a misrouted commit.
  if [ -z "$VERSION_ARG" ]; then
    case "$BRANCH" in
      release-*)
        VERSION_DOT="${BRANCH#release-}"  # release-0.21 -> 0.21
        ;;
      konflux-submariner-bundle-*)
        # Bot branch: konflux-submariner-bundle-0-24 -> 0.24
        local TEMP="${BRANCH#konflux-submariner-bundle-}"
        VERSION_DOT="${TEMP//-/.}"
        ;;
    esac
    if ! echo "$VERSION_DOT" | grep -qE '^[0-9]+\.[0-9]+$'; then
      die "Cannot auto-detect version from branch: $BRANCH" \
        "Provide version explicitly: bundle-image-update.sh X.Y"
    fi
    echo "Auto-detected version from branch: $VERSION_DOT"
  else
    # Validate format and default to .0 if patch version omitted
    if echo "$VERSION_ARG" | grep -qE '^[0-9]+\.[0-9]+$'; then
      VERSION_ARG="${VERSION_ARG}.0"
      echo "Defaulting to $VERSION_ARG (patch version 0)"
    elif ! echo "$VERSION_ARG" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
      die "Invalid version format: $VERSION_ARG" \
        "Expected: X.Y or X.Y.Z (e.g., 0.23, 0.21.2)"
    fi
    VERSION_DOT=$(echo "$VERSION_ARG" | grep -oE '^[0-9]+\.[0-9]+')
  fi

  VERSION_DASH="${VERSION_DOT//./-}"  # 0.21 -> 0-21

  # If the repo is on a stray branch (left there by a prior release step, e.g.
  # fix-version-labels-0.23), auto-checkout the release branch rather than failing.
  # This is the documented cross-step branch hazard: a prior step leaves the repo
  # parked on its own fix branch and bundleShas would misroute its commit.
  if ! assert_expected_branch "$BRANCH" "$VERSION_DOT" "$VERSION_DASH"; then
    echo "INFO: submariner-operator is on branch '$BRANCH', not release-$VERSION_DOT"
    echo "      Auto-checking out release-$VERSION_DOT (left by a prior release step)"
    if ! restore_clean_ref "release-$VERSION_DOT"; then
      die "Failed to checkout release-$VERSION_DOT" \
        "Commit or stash any local changes first. If the branch is missing, try:
  cd $OPERATOR_REPO && git fetch origin && git checkout release-$VERSION_DOT"
    fi
    BRANCH="release-$VERSION_DOT"
    echo "      Checked out release-$VERSION_DOT"
  fi

  # Read current bundle version
  CURRENT_VERSION=$(grep "^  version:" bundle/manifests/submariner.clusterserviceversion.yaml | head -1 | awk '{print $2}') || true

  if ! echo "$CURRENT_VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    die "Invalid version format in CSV: $CURRENT_VERSION" \
      "Expected: X.Y.Z (e.g., 0.21.1)"
  fi

  # Determine target version and update type
  if [ -z "$VERSION_ARG" ]; then
    TARGET_VERSION="$CURRENT_VERSION"
    UPDATE_TYPE="sha-only"
  elif [ "$VERSION_ARG" = "$CURRENT_VERSION" ]; then
    TARGET_VERSION="$CURRENT_VERSION"
    UPDATE_TYPE="sha-only"
  else
    TARGET_VERSION="$VERSION_ARG"
    UPDATE_TYPE="version-bump"
  fi

  # Named PR branch — unique per version so concurrent or retry runs don't collide
  # and reviewers can identify the branch purpose at a glance (vs committing
  # directly to release-0.X which is the prior-step cross-contamination hazard).
  local DATE_SUFFIX
  DATE_SUFFIX=$(date +%Y%m%d)
  PR_BRANCH="update-bundle-shas-${TARGET_VERSION}-${DATE_SUFFIX}"

  echo "Version: $VERSION_DOT"
  echo "Current bundle version: $CURRENT_VERSION"
  echo "Target bundle version: $TARGET_VERSION"
  echo "Update type: $UPDATE_TYPE"
  echo "PR branch: $PR_BRANCH"
  echo ""
}

# ━━━ STEP 1: QUERY SNAPSHOT AND EXTRACT SHAS ━━━

# _parse_epoch DATE_STRING
# Converts an ISO-8601/RFC-3339 date string to Unix epoch seconds.
# Tries GNU date (-d) first, then BSD date (-j -f), returns 0 on any failure.
# Redirect stderr: both variants print errors for strings they don't understand.
_parse_epoch() {
  date -d "$1" +%s 2>/dev/null || \
  date -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null || \
  echo 0
}

# _get_tag_creation_time REPO TAG
# Returns the git tag's creation timestamp via GitHub API.
# For annotated tags: tagger.date from the tag object (when the tag was signed/pushed).
# For lightweight tags: committer.date from the tagged commit.
# Returns empty on any failure (gh absent, no auth, tag not found, jq missing).
_get_tag_creation_time() {
  local repo="$1" tag="$2"
  local ref_json obj_type obj_url
  ref_json=$(gh api "repos/$repo/git/refs/tags/$tag" 2>/dev/null || true)
  [ -z "$ref_json" ] && return
  obj_type=$(echo "$ref_json" | jq -r '.object.type // empty' 2>/dev/null || true)
  obj_url=$(echo "$ref_json" | jq -r '.object.url // empty' 2>/dev/null || true)
  [ -z "$obj_url" ] && return
  if [ "$obj_type" = "tag" ]; then
    # Annotated tag: follow to the tag object for tagger.date
    gh api "$obj_url" --jq '.tagger.date // empty' 2>/dev/null || true
  else
    # Lightweight tag: the object is the commit itself
    gh api "$obj_url" --jq '.committer.date // empty' 2>/dev/null || true
  fi
}

# _check_stale_snapshot SNAPSHOT CREATION_TIME
# Warns (stderr) when the snapshot predates the upstream git tag creation.
# Using git tag creation time — not GitHub release publishedAt — avoids false
# positives on snapshots built between the tag push and release page publication.
# Warn-only; callers continue regardless. Silently skips when gh is absent or
# date parsing fails (both scenarios return 0, guard condition stays false).
_check_stale_snapshot() {
  local snapshot="$1" creation_time="$2"
  local _tag_time _tag_ep _snap_ep
  _tag_time=$(_get_tag_creation_time \
    "submariner-io/submariner-operator" "v$TARGET_VERSION")
  [ -z "$_tag_time" ] && return
  _tag_ep=$(_parse_epoch "$_tag_time")
  _snap_ep=$(_parse_epoch "$creation_time")
  if [ "$_tag_ep" -gt 0 ] && [ "$_snap_ep" -gt 0 ] && [ "$_snap_ep" -lt "$_tag_ep" ]; then
    local _lag=$(( (_tag_ep - _snap_ep) / 60 ))
    echo "⚠  WARNING: snapshot predates release tag v$TARGET_VERSION by ~${_lag} min" >&2
    echo "   Konflux typically rebuilds 30-90 min after a tag push." >&2
    echo "   Snapshot: $snapshot (created $creation_time)" >&2
    echo "   Tag created: $_tag_time" >&2
    echo "   Wait for a newer snapshot or verify this one reflects the release commit." >&2
  fi
}

# Shared by automatic selection and the --snapshot operand check so both use
# the same branch-build filters. Automatic selection prefers a passing build in
# the recent window; --latest-build returns the newest build, whose operands the
# rebuilt bundle will be paired with whatever its test status.
# Prints only the selected name to stdout; returns non-zero on an unreadable list
# or status so an oc failure cannot silently select an older snapshot.
_select_latest_snapshot() {
  # Read only names and provenance to avoid large JSON responses.
  local SNAPSHOT_NAMES
  SNAPSHOT_NAMES=$(oc get snapshots -n submariner-tenant \
    -l 'pac.test.appstudio.openshift.io/event-type in (push,retest-all-comment,incoming),!submariner.io/manual-assemble' \
    --sort-by=.metadata.creationTimestamp --no-headers \
    -o 'custom-columns=NAME:.metadata.name,EVENT:.metadata.labels.pac\.test\.appstudio\.openshift\.io/event-type,ORIGINAL:.metadata.labels.pac\.test\.appstudio\.openshift\.io/original-prname,PR:.metadata.labels.pac\.test\.appstudio\.openshift\.io/pull-request') || {
    echo "ERROR: Could not query snapshots for version ${VERSION_DOT}" >&2
    return 1
  }
  # A merged push can carry its PR label. A PR comment can run the push
  # pipeline on unmerged code, so retests need an absent PR label (<none>).
  SNAPSHOT_NAMES=$(awk -v prefix="submariner-${VERSION_DASH}-" '
    index($1, prefix) == 1 && ($2 == "push" || $2 == "incoming" ||
      ($2 == "retest-all-comment" && $3 ~ /-on-push$/ && $4 == "<none>")) { print $1 }
  ' <<< "$SNAPSHOT_NAMES")
  if [ -z "$SNAPSHOT_NAMES" ]; then
    echo "ERROR: No snapshots found for version ${VERSION_DOT}" >&2
    return 1
  fi

  if [ "${1:-}" = --latest-build ]; then
    echo "$SNAPSHOT_NAMES" | tail -1
    return 0
  fi

  # Try finding passing snapshot (check recent 20)
  local SNAPSHOT="" SNAP STATUS
  for SNAP in $(echo "$SNAPSHOT_NAMES" | tail -20); do
    STATUS=$(oc get snapshot "$SNAP" -n submariner-tenant \
      -o jsonpath='{.status.conditions[?(@.type=="AppStudioTestSucceeded")].status}' 2>/dev/null) || {
      echo "ERROR: Could not read snapshot status: $SNAP" >&2
      return 1
    }
    if [ "$STATUS" = "True" ]; then
      SNAPSHOT="$SNAP"
    fi
  done

  if [ -z "$SNAPSHOT" ]; then
    echo "WARNING: No passing snapshot found - using latest eligible branch build..." >&2
    SNAPSHOT=$(echo "$SNAPSHOT_NAMES" | tail -1)
    echo "  ⚠️  WARNING: this snapshot's tests did NOT pass (no passing snapshot was found)." >&2
    echo "     Verify its test/EC status in the Konflux UI before pushing the bundle." >&2
    echo "     Failing tests are expected only during initial new-version setup —" >&2
    echo "     during a normal Z-stream update they may signal a real regression." >&2
  fi
  echo "$SNAPSHOT"
}

# Konflux pairs a rebuilt bundle with the latest operands. Pinning older builds
# leaves no matching snapshot to stage, even after the bundle SHA-bump PR merges.
# Pass true when origin's pins already have a shipping rebuild of the recorded source.
check_snapshot_operands() {
  local latest_snapshot snapshot_json latest_json rc=0
  latest_snapshot=$(_select_latest_snapshot --latest-build) || rc=2
  if [ "$rc" -eq 0 ] && [ "$latest_snapshot" = "$SNAPSHOT" ]; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    snapshot_json=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o json) && \
      latest_json=$(oc get snapshot "$latest_snapshot" -n submariner-tenant -o json) || rc=2
  fi

  local pair component pinned_digest latest_digest rebuilt=()
  if [ "$rc" -eq 0 ]; then
    for pair in "${COMPONENT_MAP[@]}"; do
      component="${pair%%:*}-${VERSION_DASH}"
      pinned_digest=$(jq -r --arg name "$component" \
        '.spec.components[] | select(.name == $name) | .containerImage' \
        <<< "$snapshot_json" 2>/dev/null | grep -oE 'sha256:[a-f0-9]+' || true)
      latest_digest=$(jq -r --arg name "$component" \
        '.spec.components[] | select(.name == $name) | .containerImage' \
        <<< "$latest_json" 2>/dev/null | grep -oE 'sha256:[a-f0-9]+' || true)
      if [ -z "$pinned_digest" ] || [ -z "$latest_digest" ]; then
        rc=2
        break
      fi
      [ "$pinned_digest" = "$latest_digest" ] || rebuilt+=("$component")
    done
  fi

  local reason advice
  if [ "$rc" -ne 0 ]; then
    reason="Could not compare operand digests for snapshot $SNAPSHOT with the latest eligible snapshot"
    advice="Restore cluster access and retry with a readable snapshot, or continue unverified."
  elif [ "${#rebuilt[@]}" -gt 0 ]; then
    reason="Operands rebuilt since snapshot $SNAPSHOT (latest eligible: $latest_snapshot): ${rebuilt[*]}"
    if [ "${1:-false}" = true ] && snapshot_created_after "$latest_snapshot" "$SNAPSHOT" 2>/dev/null; then
      echo "⚠️  WARNING: $reason" >&2
      echo "   Recording $SNAPSHOT because its rebuilt bundle already matches the pins on origin." >&2
      return 0
    fi
    advice="Releasing these pins leaves out the rebuilt operands, and a bundle rebuilt with them cannot be staged without manual assembly. Wait for a passing snapshot with the current operands, then retry without --snapshot."
  else
    return 0
  fi
  [ "${ALLOW_REBUILT_OPERANDS:-}" = true ] || \
    die "$reason" "$advice
Set ALLOW_REBUILT_OPERANDS=true only to deliberately override this check."
  echo "⚠️  WARNING: $reason" >&2
  echo "   $advice" >&2
  echo "   Continuing because ALLOW_REBUILT_OPERANDS=true." >&2
}

find_snapshot() {
  echo "Querying Konflux snapshots..."

  if [ -n "$SNAPSHOT_ARG" ]; then
    SNAPSHOT="$SNAPSHOT_ARG"
    # Verify snapshot exists
    local CREATION_TIME
    # `|| true`: oc get on a nonexistent named snapshot exits non-zero, which
    # under set -e would abort before the friendly "Snapshot not found" die below.
    CREATION_TIME=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    if [ -z "$CREATION_TIME" ]; then
      die "Snapshot not found: $SNAPSHOT"
    fi
    echo "Using specified snapshot: $SNAPSHOT (created $CREATION_TIME)"
    # Manual assembly is an explicit escape hatch, never a Konflux build.
    if oc get snapshot "$SNAPSHOT" -n submariner-tenant -o json | \
       jq -e '.metadata.labels // {} | has("submariner.io/manual-assemble")' >/dev/null; then
      echo "⚠️  WARNING: snapshot $SNAPSHOT was assembled by hand (submariner.io/manual-assemble)." >&2
    fi
    # Stale guard applies on the --snapshot path too: an operator may pass a
    # pre-tag snapshot name explicitly (e.g., in conductor-driven automation).
    _check_stale_snapshot "$SNAPSHOT" "$CREATION_TIME"
  else
    SNAPSHOT=$(_select_latest_snapshot) || die "Could not select a snapshot for version ${VERSION_DOT}"

    local CREATION_TIME
    CREATION_TIME=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    [ -z "$CREATION_TIME" ] && die "Snapshot disappeared or oc error: $SNAPSHOT"
    echo "Using snapshot: $SNAPSHOT (created $CREATION_TIME)"

    # Stale-snapshot guard: warn if snapshot predates the upstream git tag.
    # GitHub tag push triggers Konflux rebuilds (typically 30-90 min later).
    # Warn-only: operator may run before rebuild completes, or gh auth may be absent.
    _check_stale_snapshot "$SNAPSHOT" "$CREATION_TIME"
  fi

  echo ""
}

extract_shas() {
  echo "Extracting component SHAs from snapshot..."

  # Fetch the snapshot JSON once and reuse it for every component. A single
  # snapshot is a bounded object that is safe to hold in a variable; the
  # "don't store JSON" caveat applies only to the large snapshot LIST queried
  # in find_snapshot, not to one resolved snapshot.
  local SNAP_JSON
  SNAP_JSON=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o json) || \
    die "Failed to fetch snapshot: $SNAPSHOT"

  local COMPONENT SNAPSHOT_COMPONENT VAR_NAME SHA
  for PAIR in "${COMPONENT_MAP[@]}"; do
    COMPONENT="${PAIR%%:*}"
    VAR_NAME="${PAIR##*:}"
    SNAPSHOT_COMPONENT="${COMPONENT}-${VERSION_DASH}"

    # `|| true`: a missing component yields empty jq output, so grep exits
    # non-zero on no-match; under set -e/pipefail that would abort before the
    # friendly "Failed to extract SHA" die below.
    SHA=$(printf '%s' "$SNAP_JSON" | \
      jq -r ".spec.components[] | select(.name==\"$SNAPSHOT_COMPONENT\") | .containerImage" | \
      grep -oP 'sha256:\K[a-f0-9]+' || true)

    if [ -z "$SHA" ]; then
      die "Failed to extract SHA for component: $SNAPSHOT_COMPONENT"
    fi

    COMPONENT_SHAS["$VAR_NAME"]="sha256:$SHA"
    echo "  $VAR_NAME: ${SHA:0:12}..."
  done

  # Metrics-proxy uses same SHA as nettest
  COMPONENT_SHAS["submariner-metrics-proxy"]="${COMPONENT_SHAS[submariner-nettest]}"
  local SHA_DISPLAY="${COMPONENT_SHAS[submariner-metrics-proxy]#sha256:}"
  echo "  submariner-metrics-proxy: ${SHA_DISPLAY:0:12}... (same as nettest)"

  echo "Extracted 7 component SHAs from snapshot"
}

# Keep mismatched versions and stale images out of the bundle.
check_component_versions() {
  local version="${TARGET_VERSION#v}" snapshot_json rc=0
  snapshot_json=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o json) || rc=2
  if [ "$rc" -eq 0 ]; then
    verify_snapshot_component_versions "$version" "$snapshot_json" "${1:-true}" || rc=$?
  fi
  case "$rc" in
    0) echo "Component Dockerfiles match v$version at the snapshot's revisions" ;;
    1) die "Snapshot $SNAPSHOT has images that do not match v$version" \
         "For a version mismatch, run make update-version-labels VERSION=$version and merge. Wait for a passing build from the tagged release branch, then retry." ;;
    *)
      [ "${ALLOW_UNVERIFIED_COMPONENT_VERSIONS:-}" = true ] || \
        die "Could not compare component versions for snapshot $SNAPSHOT" \
          "Restore GitHub and cluster access and retry, or set ALLOW_UNVERIFIED_COMPONENT_VERSIONS=true to continue unverified."
      echo "⚠️  WARNING: continuing with unverified component versions." >&2
      ;;
  esac
}

# ━━━ STEP 1b: IDEMPOTENCY CHECK ━━━

# Returns 0 (true) if origin/release-X.Y already has all target SHAs and the
# target CSV version and, after bundle setup, matching Dockerfile labels.
# Skips the full generate/commit cycle to avoid timestamp-only noise.
check_origin_already_updated() {
  local ORIGIN_BRANCH="origin/release-${VERSION_DOT}"

  # If fetch failed earlier, origin may be stale — skip check to be safe
  if ! git rev-parse --verify "$ORIGIN_BRANCH" >/dev/null 2>&1; then
    return 1
  fi

  local ORIGIN_CSV ORIGIN_DOCKERFILE VERSION_NO_V="${TARGET_VERSION#v}"
  ORIGIN_CSV=$(git show "${ORIGIN_BRANCH}:bundle/manifests/submariner.clusterserviceversion.yaml" 2>/dev/null) || return 1

  # Bundle setup adds the Dockerfile after the first Y-stream SHA update.
  if git cat-file -e "${ORIGIN_BRANCH}:bundle.Dockerfile.konflux" 2>/dev/null; then
    ORIGIN_DOCKERFILE=$(git show "${ORIGIN_BRANCH}:bundle.Dockerfile.konflux" 2>/dev/null) || return 1
    component_label_matches "$ORIGIN_DOCKERFILE" "$VERSION_NO_V" && \
      grep -qF "csv-version=\"$VERSION_NO_V\"" <<< "$ORIGIN_DOCKERFILE" && \
      grep -qF "release=\"v$VERSION_NO_V\"" <<< "$ORIGIN_DOCKERFILE" || return 1
  fi

  local ORIGIN_VERSION
  ORIGIN_VERSION=$(echo "$ORIGIN_CSV" | grep "^  version:" | head -1 | awk '{print $2}') || return 1
  [ "$ORIGIN_VERSION" = "$VERSION_NO_V" ] || return 1

  # Components can rebuild independently, so compare every pin at its own
  # RELATED_IMAGE name, including metrics-proxy's shared nettest digest.
  local VAR_NAME BUNDLE_SHA
  for VAR_NAME in "${!COMPONENT_SHAS[@]}"; do
    BUNDLE_SHA=$(echo "$ORIGIN_CSV" | grep -A1 "name: RELATED_IMAGE_${VAR_NAME}$" \
      | grep "value:" | grep -o 'sha256:[a-f0-9]*' || true)
    [ "$BUNDLE_SHA" = "${COMPONENT_SHAS[$VAR_NAME]}" ] || return 1
  done

  # relatedImages can share an unnamed nettest entry for nettest and metrics-proxy.
  # Compare image names and digests against the verified RELATED_IMAGE references.
  local related_pins env_pins
  related_pins=$(yq -r '.spec.relatedImages[].image | split("/") | .[-1]' - <<< "$ORIGIN_CSV" | sort -u) || return 1
  env_pins=$(yq -r '.spec.install.spec.deployments[].spec.template.spec.containers[].env[] |
    select(.name | test("^RELATED_IMAGE_")) | .value | split("/") | .[-1]' - <<< "$ORIGIN_CSV" | sort -u) || return 1
  [ "$related_pins" = "$env_pins" ] || return 1

  # The CSV's operator deployment image is independent of its RELATED_IMAGE pin.
  BUNDLE_SHA=$(yq eval '.spec.install.spec.deployments[].spec.template.spec.containers[] |
    select(.name == "submariner-operator") | .image' - <<< "$ORIGIN_CSV" | \
    grep -oE 'sha256:[a-f0-9]+$') || return 1
  [ "$BUNDLE_SHA" = "${COMPONENT_SHAS[submariner-operator]}" ] || return 1

  echo "✓ origin/release-${VERSION_DOT} already has snapshot SHAs and the target bundle version"
  COMMIT_CREATED=false
  return 0
}

# ━━━ STEP 2: UPDATE RELATED IMAGES CONFIG ━━━

update_config() {
  if [ ! -f "$CONFIG_FILE" ]; then
    die "$CONFIG_FILE not found" \
      "Run bundle setup first: /konflux-bundle-setup ${VERSION_DOT}"
  fi

  echo ""
  echo "Updating $CONFIG_FILE..."

  local VAR_NAME
  for VAR_NAME in submariner-operator submariner-gateway submariner-routeagent submariner-globalnet \
                  submariner-lighthouse-agent submariner-lighthouse-coredns submariner-nettest \
                  submariner-metrics-proxy; do
    local NEW_SHA="${COMPONENT_SHAS[$VAR_NAME]}"

    # Replace SHA256 digest while preserving registry.redhat.io URL
    sed -i "/name: RELATED_IMAGE_${VAR_NAME}/,/value:/ s|@sha256:[a-f0-9]*|@${NEW_SHA}|" "$CONFIG_FILE"

    echo "  RELATED_IMAGE_${VAR_NAME}"
  done

  # Update container image field (uses operator SHA)
  sed -i "/path:.*\/containers\/.*\/image$/,/value:/ s|@sha256:[a-f0-9]*|@${COMPONENT_SHAS[submariner-operator]}|" "$CONFIG_FILE"
  echo "  Container image (uses operator SHA)"

  echo ""
  echo "Updated $CONFIG_FILE with 9 SHA references"
}

# ━━━ STEP 3: GENERATE BUNDLE ━━━

generate_bundle() {
  echo ""
  echo "Regenerating bundle..."

  if [ ! -d "bundle" ]; then
    die "bundle/ directory not found" \
      "Run bundle setup first: /konflux-bundle-setup ${VERSION_DOT}"
  fi

  # Remove v prefix if present (Makefile regex requires X.Y.Z format without v)
  local VERSION_NO_V="${TARGET_VERSION#v}"

  # Run make bundle with semantic version (triggers IS_SEMANTIC_VERSION=true in Makefile)
  if make bundle LOCAL_BUILD=1 VERSION="$VERSION_NO_V"; then
    echo "Bundle regenerated successfully"
  else
    die "make bundle failed"
  fi
}

# ━━━ STEP 4: UPDATE DOCKERFILE LABELS ━━━

update_dockerfile_labels() {
  echo ""
  echo "Updating Dockerfile labels..."

  local VERSION_NO_V="${TARGET_VERSION#v}"

  sed -E -i \
    -e "s/csv-version=\"[^\"]*\"/csv-version=\"$VERSION_NO_V\"/" \
    -e "s/(^|[[:space:]])release=\"[^\"]*\"/\\1release=\"v$VERSION_NO_V\"/" \
    -e "s/(^|[[:space:]])version=\"[^\"]*\"/\\1version=\"v$VERSION_NO_V\"/" \
    bundle.Dockerfile.konflux

  # Verify labels updated
  if grep -q "csv-version=\"$VERSION_NO_V\"" bundle.Dockerfile.konflux && \
     grep -q "release=\"v$VERSION_NO_V\"" bundle.Dockerfile.konflux && \
     component_label_matches "$(cat bundle.Dockerfile.konflux)" "$VERSION_NO_V"; then
    echo "  csv-version=\"$VERSION_NO_V\""
    echo "  release=\"v$VERSION_NO_V\""
    echo "  version=\"v$VERSION_NO_V\""
    echo "Dockerfile labels updated"
  else
    die "Failed to update Dockerfile labels"
  fi
}

# ━━━ STEP 5: VERIFY CHANGES ━━━

verify_shas() {
  echo ""
  echo "=== Verifying SHAs match snapshot $SNAPSHOT ==="

  local ERRORS=0

  # Fetch the snapshot JSON once (source of truth) and reuse it per component;
  # a single snapshot is safe to hold in a variable (see extract_shas).
  local SNAP_JSON
  SNAP_JSON=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o json) || \
    die "Failed to fetch snapshot: $SNAPSHOT"

  local PAIR COMPONENT SNAPSHOT_COMPONENT VAR_NAME SNAPSHOT_SHA BUNDLE_SHA
  for PAIR in "${COMPONENT_MAP[@]}"; do
    COMPONENT="${PAIR%%:*}"
    VAR_NAME="${PAIR##*:}"
    SNAPSHOT_COMPONENT="${COMPONENT}-${VERSION_DASH}"

    # Get SHA from snapshot (source of truth). `|| true`: a missing component or
    # SHA-less image makes grep exit non-zero, which under set -e/pipefail would
    # abort before the empty-SHA guard below can report the MISSING via ERRORS.
    SNAPSHOT_SHA=$(printf '%s' "$SNAP_JSON" | \
      jq -r ".spec.components[] | select(.name==\"$SNAPSHOT_COMPONENT\") | .containerImage" | \
      grep -o 'sha256:[a-f0-9]*' || true)

    # Get SHA from bundle CSV (what we generated)
    BUNDLE_SHA=$(grep -A1 "name: RELATED_IMAGE_$VAR_NAME" bundle/manifests/submariner.clusterserviceversion.yaml \
      | grep "value:" | grep -o 'sha256:[a-f0-9]*' || true)

    if [ -z "$SNAPSHOT_SHA" ] || [ -z "$BUNDLE_SHA" ]; then
      echo "FAIL $SNAPSHOT_COMPONENT: MISSING SHA!"
      echo "  Snapshot: ${SNAPSHOT_SHA:-<empty>}"
      echo "  Bundle:   ${BUNDLE_SHA:-<empty>}"
      ((ERRORS++))
    elif [ "$SNAPSHOT_SHA" = "$BUNDLE_SHA" ]; then
      echo "OK   $SNAPSHOT_COMPONENT"
    else
      echo "FAIL $SNAPSHOT_COMPONENT: MISMATCH!"
      echo "  Snapshot: $SNAPSHOT_SHA"
      echo "  Bundle:   $BUNDLE_SHA"
      ((ERRORS++))
    fi
  done

  # Verify metrics-proxy uses nettest SHA
  local NETTEST_SHA METRICS_SHA
  # `|| true` on both: no-match grep exits non-zero and would abort under
  # set -e/pipefail before the empty-SHA guard below can report it via ERRORS.
  NETTEST_SHA=$(printf '%s' "$SNAP_JSON" | \
    jq -r ".spec.components[] | select(.name==\"nettest-${VERSION_DASH}\") | .containerImage" | \
    grep -o 'sha256:[a-f0-9]*' || true)
  METRICS_SHA=$(grep -A1 "name: RELATED_IMAGE_submariner-metrics-proxy" bundle/manifests/submariner.clusterserviceversion.yaml \
    | grep "value:" | grep -o 'sha256:[a-f0-9]*' || true)

  if [ -z "$NETTEST_SHA" ] || [ -z "$METRICS_SHA" ]; then
    echo "FAIL metrics-proxy: MISSING SHA!"
    echo "  Expected (nettest): ${NETTEST_SHA:-<empty>}"
    echo "  Bundle:             ${METRICS_SHA:-<empty>}"
    ((ERRORS++))
  elif [ "$NETTEST_SHA" = "$METRICS_SHA" ]; then
    echo "OK   metrics-proxy (uses nettest SHA)"
  else
    echo "FAIL metrics-proxy: MISMATCH!"
    echo "  Expected (nettest): $NETTEST_SHA"
    echo "  Bundle:             $METRICS_SHA"
    ((ERRORS++))
  fi

  echo ""

  if [ $ERRORS -eq 0 ]; then
    echo "All SHAs verified - bundle matches snapshot!"
  else
    die "VERIFICATION FAILED - $ERRORS mismatches found!" \
      "DO NOT COMMIT. Review and fix SHA mismatches above."
  fi

  echo ""

  # Validate YAML
  echo "Validating YAML..."
  if make yamllint; then
    echo "YAML validation passed"
  else
    die "YAML validation failed"
  fi
}

# ━━━ STEP 6: COMMIT CHANGES ━━━

commit_changes() {
  echo ""
  echo "Creating commit on PR branch: $PR_BRANCH..."

  # Create the PR branch from the current release branch HEAD. Using a named
  # branch (not committing directly to release-0.X) makes the SHA-bump
  # identifiable, allows a proper PR review, and avoids the cross-step
  # contamination risk of landing changes directly on the shared release branch.
  if git rev-parse --verify "$PR_BRANCH" >/dev/null 2>&1; then
    # Branch already exists (retry run) — reset it to current release branch HEAD,
    # carrying any working tree changes (generated bundle files) with us.
    git checkout -B "$PR_BRANCH"
    echo "Re-using existing branch: $PR_BRANCH"
  else
    git checkout -b "$PR_BRANCH"
    echo "Created branch: $PR_BRANCH"
  fi

  # Stage all bundle-related changes
  git add config/manager/patches/related-images.deployment.config.yaml \
          bundle/ \
          config/bundle/kustomization.yaml \
          config/manifests/kustomization.yaml
  if [ -f bundle.Dockerfile.konflux ]; then
    git add bundle.Dockerfile.konflux
  fi

  # Generate commit message based on update type
  local COMMIT_MSG
  if [ "$UPDATE_TYPE" = "version-bump" ]; then
    COMMIT_MSG="Update bundle to $TARGET_VERSION

Updates container image SHAs to match Konflux snapshot.

Snapshot: $SNAPSHOT"
  else
    COMMIT_MSG="Update bundle SHAs to latest

Updates container image SHAs to match Konflux snapshot.

Snapshot: $SNAPSHOT"
  fi

  git diff --quiet --cached && { echo "Nothing staged — bundle already up to date"; return 0; }
  git commit -s -m "$COMMIT_MSG"
  COMMIT_CREATED=true
  echo "Commit created on $PR_BRANCH"
}

COMMIT_CREATED=false

# ━━━ STEP 7: SUMMARY ━━━

print_summary() {
  echo ""
  echo "======================================="
  echo "Bundle Image Update Complete"
  echo "======================================="
  echo ""
  echo "Summary:"
  echo "  Update type: $UPDATE_TYPE"
  echo "  Version: $CURRENT_VERSION -> $TARGET_VERSION"
  echo "  Snapshot: $SNAPSHOT"
  echo "  Base branch: $BRANCH"
  echo "  PR branch: $PR_BRANCH"
  echo ""
  if [ "$COMMIT_CREATED" = true ]; then
    echo "Commit created:"
    git --no-pager log -1 --oneline
    echo ""
    echo "Files modified:"
    git --no-pager diff --stat HEAD~1
  else
    echo "No changes — bundle already up to date"
  fi
  echo ""
  echo "Next steps:"
  echo "  1. Review changes: git show"
  local gh_user fork head_ref
  gh_user=$(get_gh_user)
  fork=$(fork_remote "$OPERATOR_REPO" "$gh_user")
  head_ref="$PR_BRANCH"
  [ -n "$gh_user" ] && head_ref="${gh_user}:${PR_BRANCH}"
  echo "  2. Push PR branch: git push $fork $PR_BRANCH"
  echo "  3. Open PR: PR_URL=\$(gh pr create --base release-$VERSION_DOT --head $head_ref \\"
  echo "       --title 'Update bundle SHAs for $TARGET_VERSION' --body 'Snapshot: $SNAPSHOT' \\"
  echo "       --assignee @me --label ready-to-test)"
  echo "  4. gh pr merge --auto --rebase \"\${PR_URL##*/}\""
  echo "  5. After PR merges, wait for bundle rebuild (~15-30 min)"
  echo "  6. Verify: oc get snapshots -n submariner-tenant | grep submariner-bundle-${VERSION_DASH}"
  echo ""
  # Append to push summary if conductor is running and a commit was actually created
  if [ "$COMMIT_CREATED" = true ] && [ -n "${AUTORELEASE_PUSH_LOG:-}" ]; then
    printf '\n  cd %s\n  git push %s %s\n  PR_URL=$(gh pr create --base release-%s --head %s --title "Update bundle SHAs for %s" --body "Snapshot: %s" --assignee @me --label ready-to-test)\n  gh pr merge --auto --rebase "${PR_URL##*/}"\n' \
      "$OPERATOR_REPO" "$fork" "$PR_BRANCH" \
      "$VERSION_DOT" "$head_ref" "$TARGET_VERSION" "$SNAPSHOT" \
      >> "$AUTORELEASE_PUSH_LOG"
  fi
}

# ━━━ MAIN ━━━

main() {
  check_prerequisites
  parse_arguments "$@"

  # Tracker integration
  TRACKER_LIB="${TRACKER_LIB:-$SCRIPT_DIR/lib/jira-tracker.sh}"
  # shellcheck source=/dev/null
  [ -f "$TRACKER_LIB" ] && source "$TRACKER_LIB" 2>/dev/null || true
  TRACKER=""
  if declare -F find_release_tracker >/dev/null; then
    TRACKER=$(find_release_tracker "$TARGET_VERSION" 2>/dev/null) || \
      die "Could not look up Jira release tracker for $TARGET_VERSION"
  fi
  local check_tag=true
  require_upstream_tag "$TARGET_VERSION" "bundleShas" check_tag || exit 1
  # Keep the pre-rebuild baseline across reruns; data.snapshot remains the
  # shipping snapshot for staleness checks. An explicit --refresh clears it.
  local source_snapshot="" previous_status="" data="{}"
  if [ -n "${TRACKER:-}" ]; then
    local previous_data
    previous_data=$(get_step "$TARGET_VERSION" "bundleShas" "$TRACKER") || {
      echo "ERROR: Could not read bundleShas from Jira tracker $TRACKER. Check Jira access and retry." >&2
      return 1
    }
    previous_status=$(jq -r '.status // empty' <<< "$previous_data") || return 1
    source_snapshot=$(printf '%s' "$previous_data" | jq -r '.data.sourceSnapshot // empty') || return 1
    if [ -n "$source_snapshot" ]; then
      data=$(jq -cn --arg source "$source_snapshot" --arg ver "$TARGET_VERSION" \
        '{sourceSnapshot:$source,version:$ver}') || return 1
    fi
    if [ "$previous_status" != complete ]; then
      update_step "$TARGET_VERSION" "bundleShas" "in_progress" "$data" "$TRACKER" --strict || return 1
    fi
  fi

  # CVE recheck gate
  if [ -n "${TRACKER:-}" ]; then
    local freshness
    freshness=$(check_freshness "$TARGET_VERSION" "cveFixes" "$TRACKER" 2>/dev/null || true)
    [ "$freshness" = "stale" ] && echo "⚠️  CVE fixes may be stale — consider re-running CVE checks" >&2
  fi

  find_snapshot
  extract_shas
  check_component_versions "$check_tag"

  # Mark the step complete when origin already matches, so the conductor
  # advances to componentStage on the next re-run. An explicit null keeps the
  # stage gate from using the shipping snapshot as its own baseline.
  if check_origin_already_updated; then
    local source_digest="" chosen_digest="" bundle_rebuilt=false bundle_matches_source=false time_rc=0
    if [ -n "$source_snapshot" ]; then
      source_digest=$(_bundle_digest "$source_snapshot" "submariner-bundle-$VERSION_DASH")
      chosen_digest=$(_bundle_digest "$SNAPSHOT" "submariner-bundle-$VERSION_DASH")
      if [[ "$SNAPSHOT" = "$source_snapshot" || ( -n "$source_digest" && "$source_digest" = "$chosen_digest" ) ]]; then
        bundle_matches_source=true
        local shipping_snapshot
        shipping_snapshot=$(jq -r 'select(.status == "complete") | .data.snapshot // empty' <<< "$previous_data") || return 1
        if [ -n "$shipping_snapshot" ]; then
          echo "Keeping bundleShas complete with shipping snapshot $shipping_snapshot. $SNAPSHOT still carries the source bundle."
          return 0
        fi
      elif [[ -n "$source_digest" && -n "$chosen_digest" ]]; then
        snapshot_created_after "$SNAPSHOT" "$source_snapshot" 2>/dev/null || time_rc=$?
        [ "$time_rc" -ne 0 ] || bundle_rebuilt=true
      fi
    fi
    check_snapshot_operands "$bundle_rebuilt"
    if [ "$time_rc" -eq 1 ]; then
      echo "ERROR: $SNAPSHOT is no newer than $source_snapshot. Select a snapshot created after $source_snapshot and retry." >&2
      return 1
    fi
    if [ "$bundle_matches_source" = true ]; then
      if [ "$previous_status" = complete ]; then
        update_step "$TARGET_VERSION" "bundleShas" "in_progress" "$data" "$TRACKER" --strict || return 1
      fi
      echo "The bundle digest still matches $source_snapshot. Rerun the bundle SHA update after the rebuild."
      return 0
    fi
    if [ -n "${TRACKER:-}" ]; then
      local idem_data
      idem_data=$(jq -cn --arg snap "${SNAPSHOT:-}" --arg ver "$TARGET_VERSION" \
        --arg source "$source_snapshot" \
        '{snapshot:$snap,version:$ver,sourceSnapshot:(if $source != "" then $source else null end)}') || return 1
      update_step "$TARGET_VERSION" "bundleShas" "complete" "$idem_data" "$TRACKER" --strict || return 1
    fi
    print_summary
    return 0
  fi

  check_snapshot_operands
  if [ ! -f bundle.Dockerfile.konflux ]; then
    if git cat-file -e "origin/release-${VERSION_DOT}:bundle.Dockerfile.konflux" 2>/dev/null; then
      die "bundle.Dockerfile.konflux not found" \
        "Run bundle setup first: /konflux-bundle-setup ${VERSION_DOT}"
    fi
    echo "Skipping bundle version labels: bundle.Dockerfile.konflux is absent"
  fi

  update_config
  generate_bundle
  if [ -f bundle.Dockerfile.konflux ]; then
    update_dockerfile_labels
  fi
  verify_shas
  commit_changes

  # review level: script stays in_progress. User must push/merge the SHA-bump PR,
  # wait for bundle rebuild, then explicitly mark complete. This prevents chaining
  # to componentStage before the bundle rebuild has created a new snapshot.
  if [ -n "${TRACKER:-}" ] && { [ "$COMMIT_CREATED" = true ] || [[ "$previous_status" != complete && -z "$source_snapshot" ]]; }; then
    data=$(jq -n --arg snap "${SNAPSHOT:-}" --arg ver "$TARGET_VERSION" \
      '{sourceSnapshot:$snap,version:$ver}' | jq -c .) || return 1
    update_step "$TARGET_VERSION" "bundleShas" "in_progress" "$data" "$TRACKER" --strict || return 1
  fi
  print_summary
}

# Guard so tests can source helpers (assert_expected_branch) without running an update.
if [ "${BASH_SOURCE[0]:-}" = "${0:-}" ]; then
  main "$@"
fi
