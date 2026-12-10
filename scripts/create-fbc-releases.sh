#!/usr/bin/env bash
# Create FBC releases for all OCP versions (stage or prod)
#
# Usage: create-fbc-releases.sh <version> [stage|prod]
#
# Arguments:
#   version: Submariner version (e.g., 0.22.1 or 0.22)
#   stage|prod: Release type (default: stage) - matches create-component-release.sh
#
# Exit codes:
#   0: Success (releases created and committed)
#   1: Failure (prerequisites, validation, or commit failed)

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/platform.sh"

# shellcheck source=lib/fbc-scope.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/fbc-scope.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Global variables (set by parse_arguments)
VERSION=""
RELEASE_TYPE="stage"
OCP_FILTER=""
GIT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPTS_DIR=""

# Global variables (set by verify_release)
declare -A SNAPSHOTS

# Global variables (set by generate_yamls)
declare -a CREATED_FILES

# ============================================================================
# Prerequisites Check
# ============================================================================

check_prerequisites() {
  local MISSING_TOOLS=()

  command -v oc &>/dev/null || MISSING_TOOLS+=("oc")
  command -v jq &>/dev/null || MISSING_TOOLS+=("jq")
  command -v yq &>/dev/null || MISSING_TOOLS+=("yq")
  command -v curl &>/dev/null || MISSING_TOOLS+=("curl")
  command -v git &>/dev/null || MISSING_TOOLS+=("git")

  if [ "${#MISSING_TOOLS[@]}" -gt 0 ]; then
    echo "❌ ERROR: Missing required tools: ${MISSING_TOOLS[*]}"
    echo ""
    echo "Installation instructions:"
    for tool in "${MISSING_TOOLS[@]}"; do
      case "$tool" in
        oc) echo "  oc: https://docs.openshift.com/container-platform/latest/cli_reference/openshift_cli/getting-started-cli.html" ;;
        jq) echo "  jq: https://jqlang.github.io/jq/download/" ;;
        curl) echo "  curl: included in most systems" ;;
        git) echo "  git: https://git-scm.com/downloads" ;;
      esac
    done
    exit 1
  fi

  # Check bash version
  local BASH_MAJOR
  BASH_MAJOR=$(bash -c 'echo ${BASH_VERSINFO[0]}' 2>/dev/null)
  if [ -z "$BASH_MAJOR" ]; then
    BASH_MAJOR=$(bash --version 2>/dev/null | head -1 | sed -nE 's/.*version ([0-9]+).*/\1/p')
  fi

  if [ -z "$BASH_MAJOR" ] || [ "$BASH_MAJOR" -lt 4 ]; then
    local BASH_VER
    BASH_VER=$(bash --version 2>/dev/null | head -1 || echo "unknown")
    echo "❌ ERROR: bash 4.0+ required (current: $BASH_VER)"
    echo "This script uses associative arrays (declare -A) which require bash 4.0+."
    echo ""
    echo "macOS users: brew install bash"
    exit 1
  fi

  # Check oc authentication. Prod reuses the stage snapshots (read from the
  # stage YAMLs) and makes no cluster calls, so it needs no login — only
  # stage queries Konflux. (Requires RELEASE_TYPE, so parse_arguments runs first.)
  if [ "$RELEASE_TYPE" != "prod" ]; then
    if oc whoami &>/dev/null; then
      :  # Already authenticated
    else
      echo ""
      echo "============================================"
      echo "ERROR: Not authenticated with Konflux"
      echo "============================================"
      echo "This script requires oc authentication."
      echo "Run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/"
      echo ""
      exit 1
    fi
  fi

  echo "✓ Prerequisites verified: bash 4.0+, oc, jq, yq, curl, git"
  if oc whoami &>/dev/null; then
    echo "✓ Authenticated with Konflux as: $(oc whoami)"
  fi
}

# ============================================================================
# Argument Parsing
# ============================================================================

parse_arguments() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      stage|prod) RELEASE_TYPE="$1"; shift ;;
      --ocp)
        [ "$#" -ge 2 ] || { echo "--ocp requires major.minor" >&2; exit 1; }
        OCP_FILTER=$(ocp_normalize "$2"); shift 2 ;;
      *)
        if [[ -z "$VERSION" && "$1" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
          VERSION="$1"; shift
        else echo "Unexpected argument: $1" >&2; exit 1; fi ;;
    esac
  done
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+$ ]] && VERSION="$VERSION.0"

  if [ -z "$VERSION" ]; then
    echo "❌ ERROR: Version required"
    echo "Usage: $0 <version> [stage|prod]"
    echo "Example: $0 0.22.1 stage"
    exit 1
  fi

  # Validate version format
  if [[ "$VERSION" =~ ^[0-9]+\.[0-9]+ ]]; then
    :  # Version format is valid
  else
    echo "❌ ERROR: Invalid version format: $VERSION"
    echo "Expected: 0.Y or 0.Y.Z (e.g., 0.22 or 0.22.1)"
    exit 1
  fi

  echo ""
  echo "============================================"
  echo "FBC $RELEASE_TYPE Release Creation"
  echo "============================================"
  echo "Version: $VERSION"
  echo "Release type: $RELEASE_TYPE"
  echo ""

  # Resolve repository-owned helpers from this script, independent of caller cwd.
  SCRIPTS_DIR="$GIT_ROOT/scripts"

  # Verify this is the correct repository by checking for required scripts
  if [ -x "$SCRIPTS_DIR/verify-fbc-release.sh" ] && \
     [ -x "$SCRIPTS_DIR/generate-fbc-release.sh" ]; then
    :  # Scripts exist
  else
    echo "❌ ERROR: Required helper scripts not found"
    echo "This skill requires the submariner-release-management repository"
    echo "Looked in: $SCRIPTS_DIR"
    exit 1
  fi

  echo "Repository root: $GIT_ROOT"
  echo ""

  # Check we are on the main branch (FBC release YAMLs must land on main)
  _current_branch=$(git -C "$GIT_ROOT" rev-parse --abbrev-ref HEAD)
  if [ "$_current_branch" != "main" ]; then
    echo "❌ This repo is on branch '$_current_branch', not 'main'" >&2
    echo "   Fix: git checkout main && git pull" >&2
    exit 1
  fi

  # Check git status (working tree should be clean)
  if git -C "$GIT_ROOT" diff-index --quiet HEAD -- 2>/dev/null; then
    :  # Working tree is clean
  else
    echo "⚠️  WARNING: Working tree has uncommitted changes"
    echo "Proceeding anyway - you can review changes before pushing"
    echo ""
  fi
}

# ============================================================================
# Verify Release Readiness
# ============================================================================

verify_release() {
  # Prod reuses the EXACT snapshots QE validated in stage. Re-deriving the latest
  # snapshot here (as stage does) could pick up a catalog rebuilt during the
  # multi-day QE gate — a build QE never tested — and silently ship it. Mirror
  # the documented invariant (create-fbc-prod-release.md: "same snapshot as
  # stage") and component-prod, which reads spec.snapshot from the stage YAML.
  if [ "$RELEASE_TYPE" = "prod" ]; then
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Reusing stage snapshots for prod release"
    echo "(same snapshots as stage - already QE-verified)"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    local STAGE_DIR OCP_VERSION STAGE_YAML SNAPSHOT COUNT=0
    local VERSION_DASH="${VERSION//./-}"
    for STAGE_DIR in "$GIT_ROOT"/releases/fbc/*-*/stage; do
      [ -d "$STAGE_DIR" ] || continue
      OCP_VERSION=$(basename "$(dirname "$STAGE_DIR")")  # 4-XX
      [ -z "$OCP_FILTER" ] || [ "$OCP_FILTER" = "$OCP_VERSION" ] || continue
      # Latest stage YAML for this version and OCP version — filtering by VERSION_DASH
      # prevents silently picking up a stage YAML from a prior Z-stream cycle when
      # multiple releases have accumulated in the same per-OCP directory.
      STAGE_YAML=$(find "$STAGE_DIR" -name "submariner-fbc-${OCP_VERSION}-${VERSION_DASH}-stage-*.yaml" -type f | sort | tail -1)
      [ -z "$STAGE_YAML" ] && continue
      # A duplicate key would silently change which snapshot is read.
      if ! (cd "$GIT_ROOT" && yamllint "$STAGE_YAML"); then
        echo "❌ ERROR: Stage YAML fails yamllint: $STAGE_YAML" >&2
        exit 1
      fi
      # Parse the Release object, not a similarly named annotation or comment.
      if ! SNAPSHOT=$(yq -o=json '.' "$STAGE_YAML" | jq -er \
        --arg name "$(basename "$STAGE_YAML" .yaml)" \
        --arg plan "submariner-fbc-release-plan-stage-${OCP_VERSION}" \
        --arg prefix "submariner-fbc-${OCP_VERSION}-" '
          select(.kind == "Release" and .apiVersion == "appstudio.redhat.com/v1alpha1"
            and .metadata.name == $name and .metadata.namespace == "submariner-tenant"
            and .spec.releasePlan == $plan) | .spec.snapshot
          | select(type == "string" and startswith($prefix) and test("^[a-z0-9-]+$"))'); then
        echo "❌ ERROR: Invalid stage Release identity or snapshot: $STAGE_YAML" >&2
        exit 1
      fi
      SNAPSHOTS["$OCP_VERSION"]="$SNAPSHOT"
      # Warn if the stage YAML is more than 90 days old — it may be from a
      # previous release cycle silently picked up by the 'latest YAML' logic.
      local _stage_date _stage_epoch _now_epoch _age_days
      _stage_date=$(basename "$STAGE_YAML" .yaml | grep -oE '[0-9]{8}' | head -1) || _stage_date=""
      if [ -n "$_stage_date" ]; then
        _stage_epoch=$(date -d "$_stage_date" +%s 2>/dev/null || echo 0)
        _now_epoch=$(date +%s)
        _age_days=$(( (_now_epoch - _stage_epoch) / 86400 ))
        if [ "$_age_days" -gt 90 ]; then
          echo "  ⚠ ${OCP_VERSION}: stage YAML is ${_age_days} days old — may be from a" >&2
          echo "    previous release cycle ($(basename "$STAGE_YAML"))." >&2
          echo "    Verify this is the correct artifact before applying." >&2
        fi
      fi
      echo "  ${OCP_VERSION}: reusing $SNAPSHOT (from $(basename "$STAGE_YAML"))"
      COUNT=$((COUNT + 1))
    done
    if [ "$COUNT" -eq 0 ]; then
      echo "❌ ERROR: No FBC stage YAMLs found under releases/fbc/*/stage/" >&2
      echo "Run stage creation first: $0 $VERSION stage" >&2
      exit 1
    fi
    echo ""
    return 0
  fi

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "Verifying FBC snapshots and component SHAs"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  # Call combined verification script (batched queries + parallel extraction)
  local COMBINED_JSON
  local VERIFY_EXIT=0
  COMBINED_JSON=$(env "FBC_OCP_VERSIONS=${OCP_FILTER:-$FBC_OCP_VERSIONS}" "$SCRIPTS_DIR/verify-fbc-release.sh" "$VERSION" 2>&1) || VERIFY_EXIT=$?

  if [ $VERIFY_EXIT -ne 0 ]; then
    echo "$COMBINED_JSON"
    echo ""
    echo "❌ Verification failed"
    exit 1
  fi

  # Extract JSON (single line) and diagnostic output (everything else)
  local COMBINED_RESULT
  COMBINED_RESULT=$(echo "$COMBINED_JSON" | tail -1)

  # Show diagnostic output from script (all lines except JSON)
  echo "$COMBINED_JSON" | head -n -1

  # Parse JSON to verify status
  local STATUS
  STATUS=$(echo "$COMBINED_RESULT" | jq -r '.status' 2>/dev/null || echo "invalid")
  if [ "$STATUS" != "pass" ]; then
    echo "❌ Verification failed (invalid JSON output)"
    exit 1
  fi

  # Extract applicable OCP versions and snapshot names dynamically
  local APPLICABLE
  APPLICABLE=$(echo "$COMBINED_RESULT" | jq -r '.applicable_versions[]')
  for VERSION_NUM in $APPLICABLE; do
    local SNAPSHOT
    SNAPSHOT=$(echo "$COMBINED_RESULT" | jq -r ".snapshots[\"${VERSION_NUM}\"]")
    SNAPSHOTS["${VERSION_NUM}"]="$SNAPSHOT"
  done

  echo ""
}

# ============================================================================
# Generate Release YAMLs
# ============================================================================

generate_yamls() {
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "Generating Release YAMLs"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  # Get release date
  local RELEASE_DATE
  RELEASE_DATE=$(date +%Y%m%d)

  # Change to git root so generate script can use relative paths
  cd "$GIT_ROOT" || exit 1

  local COUNT=0
  for VERSION_NUM in $(echo "${!SNAPSHOTS[@]}" | tr ' ' '\n' | sort -t- -k1,1n -k2,2n); do
    local OCP_VERSION="${VERSION_NUM}"
    local SNAPSHOT="${SNAPSHOTS[$OCP_VERSION]}"

    if [ -z "$SNAPSHOT" ] || [ "$SNAPSHOT" = "null" ]; then
      continue
    fi

    echo "Generating ${OCP_VERSION} release..."

    # Call generate-fbc-release.sh using absolute path.
    # Split declaration from assignment and use `|| GENERATE_EXIT=$?`: under
    # set -e a bare `VAR=$(cmd)` on its own line aborts the script on cmd
    # failure before the `if` handler runs, swallowing the diagnostic below.
    local YAML_FILE GENERATE_EXIT=0
    YAML_FILE=$("$SCRIPTS_DIR/generate-fbc-release.sh" "$OCP_VERSION" "$VERSION" "$SNAPSHOT" "$RELEASE_TYPE" "$RELEASE_DATE") || GENERATE_EXIT=$?

    if [ "$GENERATE_EXIT" -ne 0 ]; then
      echo "❌ Failed to generate YAML for ${OCP_VERSION}"
      exit 1
    fi

    echo "  ✓ Created: $YAML_FILE"
    CREATED_FILES+=("$YAML_FILE")
    COUNT=$((COUNT + 1))
  done

  echo ""
  echo "✓ Created $COUNT FBC ${RELEASE_TYPE} Release YAMLs"
}

# ============================================================================
# Validate YAMLs
# ============================================================================

validate_yamls() {
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "Validating Release YAMLs"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  local VALIDATION_FAILED=0
  # Prod reuses stage-verified snapshots, so the local checks are enough and
  # prod needs no oc login.
  local _target="validate-file-remote"
  [ "$RELEASE_TYPE" = "prod" ] && _target="validate-file"

  local YAML_FILE OUTPUT
  for YAML_FILE in "${CREATED_FILES[@]}"; do
    echo "Validating $(basename "$YAML_FILE")..."

    if OUTPUT=$(make -C "$GIT_ROOT" "$_target" FILE="$YAML_FILE" 2>&1); then
      echo "  ✓ Validation passed"
    else
      printf '%s\n' "$OUTPUT"
      echo "  ✗ Validation failed"
      printf 'Re-run with: make -C %q %s FILE=%q\n' "$GIT_ROOT" "$_target" "$YAML_FILE"
      VALIDATION_FAILED=$((VALIDATION_FAILED + 1))
    fi
  done

  if [ $VALIDATION_FAILED -gt 0 ]; then
    echo ""
    echo "❌ $VALIDATION_FAILED YAML(s) failed validation"
    exit 1
  fi

  echo ""
  echo "✓ All YAMLs passed validation"
}

# ============================================================================
# Commit Changes
# ============================================================================

commit_changes() {
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "Creating commit"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  # Stage all created files using absolute path
  git add -- "${CREATED_FILES[@]}" || {
    echo "❌ ERROR: Failed to stage files"
    exit 1
  }

  # Show what's being committed
  echo "Files to commit:"
  git status --short | grep "^A" | sed 's/^A  /  /' || true
  echo ""

  # Create commit message. The body reflects what actually ran: stage verifies
  # snapshots/SHAs against Konflux; prod reuses the stage-verified snapshots
  # (no re-derivation), so it lists that provenance instead.
  local COMMIT_MSG
  local OCP_LIST
  OCP_LIST=$(echo "${!SNAPSHOTS[@]}" | tr ' ' '\n' | sort -t- -k1,1n -k2,2n | xargs)
  if [ "$RELEASE_TYPE" = "prod" ]; then
    COMMIT_MSG="Add FBC prod releases for $VERSION

Generated ${#CREATED_FILES[@]} Release CRs (${OCP_LIST}) with:
- Reused QE-verified stage snapshots (identical to stage releases)
- Validated with make validate-file (local only)"
  else
    COMMIT_MSG="Add FBC ${RELEASE_TYPE} releases for $VERSION

Generated ${#CREATED_FILES[@]} Release CRs (${OCP_LIST}) with:
- Verified GitHub catalog consistency
- Verified FBC snapshots (push events, tests passed)
- Verified component SHAs across all sources
- Validated with make validate-file-remote"
  fi

  # Create commit
  git commit --only -s -m "$COMMIT_MSG" -- "${CREATED_FILES[@]}" || {
    echo "❌ ERROR: Failed to create commit"
    exit 1
  }

  local COMMIT_HASH
  COMMIT_HASH=$(git rev-parse --short HEAD)

  echo "✓ Commit created: $COMMIT_HASH"
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "SUCCESS - FBC ${RELEASE_TYPE} releases created"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""
  echo "Next steps:"
  echo ""
  echo "1. Review changes:"
  echo "   git show"
  echo ""
  echo "2. Push commit:"
  local _gh_user _fork _branch
  _gh_user=$(get_gh_user)
  _fork=$(fork_remote "$GIT_ROOT" "$_gh_user")
  _branch=$(git rev-parse --abbrev-ref HEAD)
  echo "   git push $_fork $_branch"
  # Append to push summary if conductor is running. This is a release-YAML step,
  # so emit the full apply/watch trailer for every OCP version (not just git
  # push) — apply/watch are the load-bearing next actions.
  if [ -n "${AUTORELEASE_PUSH_LOG:-}" ]; then
    {
      printf '\n  cd %s\n  git push %s %s\n' "$GIT_ROOT" "$_fork" "$_branch"
      # make apply already runs make validate-file-remote — omit it here.
      for YAML_FILE in "${CREATED_FILES[@]}"; do
        printf '  make apply FILE=%s\n  make watch NAME=%s\n' \
          "$YAML_FILE" "$(basename "$YAML_FILE" .yaml)"
      done
    } >> "$AUTORELEASE_PUSH_LOG"
  fi
  echo ""
  echo "3. Apply releases to cluster:"
  for YAML_FILE in "${CREATED_FILES[@]}"; do
    local YAML_NAME
    YAML_NAME=$(basename "$YAML_FILE" .yaml)
    echo "   make apply FILE=$YAML_FILE"
    echo "   make watch NAME=$YAML_NAME"
  done
  echo ""
  echo "To undo this commit:"
  echo "   git reset HEAD~1"
  echo ""
}

# ============================================================================
# Main Execution
# ============================================================================

main() {
  parse_arguments "$@"
  check_prerequisites

  # Tracker integration
  TRACKER_LIB="${TRACKER_LIB:-$SCRIPTS_DIR/lib/jira-tracker.sh}"
  # shellcheck source=lib/jira-tracker.sh
  [ -f "$TRACKER_LIB" ] && source "$TRACKER_LIB" 2>/dev/null || true
  # shellcheck source=lib/git-utils.sh
  [ -f "$SCRIPTS_DIR/lib/git-utils.sh" ] && source "$SCRIPTS_DIR/lib/git-utils.sh" 2>/dev/null || true
  TRACKER=$(find_release_tracker "$VERSION" 2>/dev/null || true)
  STEP_KEY=$( [ "$RELEASE_TYPE" = "prod" ] && echo "fbcProdReleases" || echo "fbcStageReleases" )
  [ -n "${TRACKER:-}" ] && update_step "$VERSION" "$STEP_KEY" "in_progress" '{}' "$TRACKER"

  # QE gate check for prod releases. get_step returns non-zero on a tracker
  # READ failure and empty output when the step is genuinely absent, so keep
  # the two apart — a Jira blip must not masquerade as "QE not signed off".
  # Either way we only generate/commit the YAML (a human still applies it in
  # Step 18), so this is an explicit advisory, not a hard stop.
  if [ "$RELEASE_TYPE" = "prod" ] && [ -n "${TRACKER:-}" ]; then
    local qe_data qe_rc=0
    qe_data=$(get_step "$VERSION" "qeValidation" "$TRACKER") || qe_rc=$?
    local qe_status=""
    [ "$qe_rc" -eq 0 ] && qe_status=$(printf '%s' "$qe_data" | jq -r '.status // empty' 2>/dev/null || true)

    if [ "$qe_rc" -ne 0 ]; then
      echo "⚠️  Could not read QE validation status (tracker read failed)." >&2
      echo "    Generating the prod release YAML anyway — confirm QE sign-off" >&2
      echo "    before applying it in Step 18." >&2
    elif [ "$qe_status" != "complete" ]; then
      echo "⚠️  QE validation is not marked complete in the tracker." >&2
      echo "    Generating the prod release YAML anyway — do NOT apply it (Step 18)" >&2
      echo "    until QE signs off, or mark the qeValidation subtask complete." >&2
    fi
  fi

  verify_release
  generate_yamls
  validate_yamls
  commit_changes

  # review level: script stays in_progress. User must apply the Release CRs and wait
  # for the builds to complete, then explicitly mark complete.
  if [ -n "${TRACKER:-}" ]; then
    local ocp_count="${#CREATED_FILES[@]}"
    local data
    # shellcheck disable=SC2034
    data=$(jq -n --arg count "$ocp_count" '{ocpVersionCount:($count|tonumber)}' | jq -c .) || data="{}"
  fi
}

# Run main only when executed directly; sourcing exposes path resolution and
# functions to the offline test harness without starting a release flow.
if [ "${BASH_SOURCE[0]:-}" = "${0:-}" ]; then
  main "$@"
fi
