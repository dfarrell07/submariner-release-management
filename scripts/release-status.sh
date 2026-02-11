#!/bin/bash
# Check Submariner release status across all workflow steps

set -euo pipefail

# Parse arguments
VERSION="${1:-}"

if [ "$VERSION" = "help" ] || [ -z "$VERSION" ]; then
  echo "Usage: scripts/release-status.sh <version>"
  echo ""
  echo "Examples:"
  echo "  scripts/release-status.sh 0.22.1    Check Z-stream release"
  echo "  scripts/release-status.sh 0.22      Check Y-stream release"
  exit 0
fi

# Validate format
if ! echo "$VERSION" | grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
  echo "Error: Invalid version format"
  echo "Expected: X.Y or X.Y.Z (e.g., 0.22 or 0.22.1)"
  exit 1
fi

# Extract version components
MAJOR_MINOR=$(echo "$VERSION" | grep -oE '^[0-9]+\.[0-9]+')
MAJOR_MINOR_DASH=$(echo "$MAJOR_MINOR" | tr '.' '-')
FULL_VERSION_DASH=$(echo "$VERSION" | tr '.' '-')

# Detect stream type
# Y-stream: X.Y or X.Y.0 (initial release)
# Z-stream: X.Y.Z where Z>0 (patch releases)
IS_ZSTREAM=false
if echo "$VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[1-9][0-9]*$'; then
  IS_ZSTREAM=true
fi

# OCP versions currently supported (4-16 through 4-21)
OCP_VERSIONS="16 17 18 19 20 21"

# Step Metadata: number|name|phase|stream|workflow|check-numbers
# stream: Y=Y-stream only, Z=Z-stream only, B=both
# check-numbers: optional, for multi-step checks (e.g., "12-13")
declare -a RELEASE_STEPS=(
  # Phase 1: Upstream Preparation (Y-stream only)
  "1|Upstream Release Branch|upstream-prep|Y|create-release-branch.md|"
  "2|Konflux ReleasePlans|upstream-prep|Y|configure-downstream.md|"

  # Phase 2: Component Preparation
  "3|Component Tekton Config|component-prep|Y|fix-tekton-prs.md|"
  "3b|Bundle Tekton Config|component-prep|Y|fix-tekton-bundle.md|"
  "4|Enterprise Contract|component-prep|B|fix-ec-violations.md|"
  "5|CVE Scanning|component-prep|B|scan-cves.md|"
  "5b|Version Labels|component-prep|Z|update-version-labels.md|"

  # Phase 3: Upstream Release
  "6|Upstream Release|upstream-release|B|cut-upstream-release.md|"
  "7|Bundle SHAs|upstream-release|B|update-bundle-shas.md|"

  # Phase 4: Component Stage
  "8_10|Component Stage Release|component-stage|B|create-release.md|8-10"
  "10b|Check Stage Build|component-stage|B|check-component-release.md|"

  # Phase 5: FBC Stage
  "11|FBC Catalog Update|fbc-stage|B|update-fbc-stage.md|"
  "12_13|FBC Stage Releases|fbc-stage|B|create-fbc-stage-release.md|12-13"
  "13b|Check FBC Stage|fbc-stage|B|check-fbc-releases.md|"
  "14|QE Approval|fbc-stage|B|share-with-qe.md|"

  # Phase 6: Component Prod
  "15_16|Component Prod Release|component-prod|B|create-prod-release.md|15-16"
  "16b|Check Prod Build|component-prod|B|check-component-release.md|"

  # Phase 7: FBC Prod
  "17_18|FBC Prod Releases|fbc-prod|B|create-fbc-prod-release.md|17-18"
  "18b|Check FBC Prod|fbc-prod|B|check-fbc-releases.md|"
  "19|Share Prod with QE|fbc-prod|B|share-with-qe.md|"
  "20|Update FBC Templates|fbc-prod|B|update-fbc-templates-prod.md|"
)

# Phase display names (for section headers)
declare -A PHASE_NAMES=(
  ["upstream-prep"]="BRANCH & CONFIGURATION SETUP"
  ["component-prep"]="CI/CD & QUALITY CHECKS"
  ["upstream-release"]="UPSTREAM & BUILD PREPARATION"
  ["component-stage"]="STAGE RELEASE"
  ["fbc-stage"]="FBC STAGE RELEASE"
  ["component-prod"]="PRODUCTION RELEASE"
  ["fbc-prod"]="FBC PRODUCTION RELEASE"
)

# Helper function: Extract metadata field from step definition
# Args: $1=step_definition $2=field_index (1=num, 2=name, 3=phase, 4=stream, 5=workflow, 6=check-numbers)
get_step_field() {
  echo "$1" | cut -d'|' -f"$2"
}

# Helper function: Check if step applies to current release stream
# Args: $1=stream_code (Y/Z/B) $2=is_zstream_bool
step_applies_to_stream() {
  local stream=$1
  local is_z=$2

  case "$stream" in
    B) return 0 ;;  # Both streams
    Y) [ "$is_z" = "false" ] && return 0 ;;
    Z) [ "$is_z" = "true" ] && return 0 ;;
  esac
  return 1
}

# Helper function: Detect if release is completed, in-progress, or not-started
# Returns: "complete" | "in-progress" | "not-started"
#
# Uses component prod YAML existence as completion signal (permanent record).
# NOTE: Cannot rely on cluster state (Release CRs deleted after completion)
# NOTE: Cannot use FBC YAMLs (filenames don't contain Submariner version)
detect_release_state() {
  # Check for component prod YAML (permanent record, has version in filename)
  local prod_yaml=$(find "releases/$MAJOR_MINOR/prod/" -name "*$FULL_VERSION_DASH-prod-*.yaml" 2>/dev/null | head -1)
  if [ -n "$prod_yaml" ]; then
    echo "complete"
    return
  fi

  # Check for component stage YAML (release started but not complete)
  local stage_yaml=$(find "releases/$MAJOR_MINOR/stage/" -name "*$FULL_VERSION_DASH-stage-*.yaml" 2>/dev/null | head -1)
  if [ -n "$stage_yaml" ]; then
    echo "in-progress"
    return
  fi

  echo "not-started"
}

# Helper function: Infer which OCP versions were in scope for this release
# Uses date heuristic to find FBC YAMLs created around component release time
# Args:
#   $1 - Environment type ("stage" or "prod")
# Returns: space-separated list (e.g., "16 17 18 19 20")
#
# This handles the case where new OCP versions are added over time.
# E.g., 0.22.0 released with OCP 4-16 through 4-20, then 4-21 support added later
#
# NOTE: FBC YAML filenames don't contain Submariner version (catalogs are cumulative),
# so we use date-matching to find FBC YAMLs created near the component release.
get_release_ocp_scope() {
  local env=$1
  local versions=""

  # Find component YAML to get release date
  local component_yaml=$(find "releases/$MAJOR_MINOR/$env/" -name "*$FULL_VERSION_DASH-$env-*.yaml" 2>/dev/null | head -1)
  [ -z "$component_yaml" ] && return  # No component YAML, can't determine scope

  # Extract date from component filename: submariner-0-22-0-stage-20251203-01.yaml → 20251203
  local component_date_str=$(basename "$component_yaml" | grep -oP '\d{8}')
  local component_epoch=$(date -d "$component_date_str" +%s 2>/dev/null || echo 0)

  [ "$component_epoch" -eq 0 ] && return  # Invalid date, can't determine scope

  # Find FBC YAMLs created within ±3 days of component release
  for ocp_version in $OCP_VERSIONS; do
    for yaml in releases/fbc/4-$ocp_version/$env/*.yaml; do
      [ ! -f "$yaml" ] && continue

      # Extract date from FBC filename: submariner-fbc-4-16-stage-20251204-01.yaml → 20251204
      local fbc_date_str=$(basename "$yaml" | grep -oP '\d{8}')
      local fbc_epoch=$(date -d "$fbc_date_str" +%s 2>/dev/null || echo 0)

      [ "$fbc_epoch" -eq 0 ] && continue

      # Calculate date difference (absolute value)
      local date_diff=$((fbc_epoch - component_epoch))
      local date_diff_abs=${date_diff#-}

      # Check if within ±3 days (259200 seconds = 3 * 24 * 60 * 60)
      if [ "$date_diff_abs" -lt 259200 ]; then
        versions="$versions $ocp_version"
        break  # Found match for this OCP version, move to next
      fi
    done
  done

  echo "$versions" | xargs  # Trim whitespace
}

# Helper function: Extract date from component release YAML filename
# Args: $1 = env ("stage" or "prod")
# Returns: YYYYMMDD date string or empty
# Uses globals: MAJOR_MINOR, FULL_VERSION_DASH
get_component_yaml_date() {
  local env=$1
  local yaml_file=$(find "releases/$MAJOR_MINOR/$env/" -name "submariner-$FULL_VERSION_DASH-$env-*.yaml" 2>/dev/null | tail -1)

  if [ -z "$yaml_file" ]; then
    echo ""
    return
  fi

  # Extract date from filename: submariner-0-22-0-stage-20251203-01.yaml → 20251203
  basename "$yaml_file" | grep -oP '\d{8}' | head -1
}

# Helper function: Find FBC YAML closest to component release date
# Args:
#   $1 = OCP version (e.g., "16" for 4-16)
#   $2 = env ("stage" or "prod")
#   $3 = target date (YYYYMMDD)
# Returns: YAML filename or empty
#
# Matches FBC YAMLs by date proximity (within ±3 days) since FBC filenames
# don't contain Submariner version (catalogs are cumulative across versions).
find_fbc_yaml_by_date() {
  local ocp_version=$1
  local env=$2
  local target_date=$3

  if [ -z "$target_date" ]; then
    echo ""
    return
  fi

  # Convert target date to epoch for math
  local target_epoch=$(date -d "$target_date" +%s 2>/dev/null || echo 0)
  if [ "$target_epoch" -eq 0 ]; then
    echo ""
    return
  fi

  local best_yaml=""
  local best_diff=999999

  # Search all YAMLs in directory
  for yaml in releases/fbc/4-$ocp_version/$env/*.yaml; do
    [ ! -f "$yaml" ] && continue

    # Extract date from filename
    local yaml_date=$(basename "$yaml" | grep -oP '\d{8}' | head -1)
    [ -z "$yaml_date" ] && continue

    local yaml_epoch=$(date -d "$yaml_date" +%s 2>/dev/null || echo 0)
    [ "$yaml_epoch" -eq 0 ] && continue

    # Calculate absolute difference
    local diff=$((yaml_epoch - target_epoch))
    local abs_diff=${diff#-}  # Remove negative sign

    # Within 3 days (259200 seconds) and closer than previous best?
    if [ "$abs_diff" -lt 259200 ] && [ "$abs_diff" -lt "$best_diff" ]; then
      best_yaml="$yaml"
      best_diff="$abs_diff"
    fi
  done

  echo "$best_yaml"
}

# Helper function: Calculate missing OCP versions
# Args:
#   $1 - Current scope (space-separated OCP versions, e.g., "16 17 18 19 20")
# Returns: space-separated list of missing versions compared to OCP_VERSIONS
#
# Example: If OCP_VERSIONS="16 17 18 19 20 21" and scope="16 17 18 19 20", returns "21"
get_missing_ocp_versions() {
  local scope=$1
  comm -13 <(echo "$scope" | tr ' ' '\n' | sort) <(echo "$OCP_VERSIONS" | tr ' ' '\n' | sort) | tr '\n' ' ' | xargs
}

# Helper function: Report FBC scope with context about OCP versions
# Args:
#   $1 - Environment (stage/prod)
#   $2 - YAML count
#   $3 - Scope (space-separated OCP versions)
#   $4 - Step number for "Next" messages
# Uses global: RELEASE_STATE, OCP_VERSIONS
report_fbc_scope() {
  local env=$1
  local yaml_count=$2
  local scope=$3
  local step_num=$4
  local current_total=$(echo "$OCP_VERSIONS" | wc -w)

  if [ "$yaml_count" -lt "$current_total" ]; then
    if [ "$RELEASE_STATE" = "complete" ]; then
      # For completed releases, show what was released at the time
      echo "📄 FBC $env YAMLs: $yaml_count at release time (OCP 4-$scope)"
      # Calculate missing versions
      local missing_versions=$(get_missing_ocp_versions "$scope")
      [ -n "$missing_versions" ] && echo "   ℹ️  OCP 4-$missing_versions support added after this release"
    else
      # For in-progress releases, incomplete scope is a blocker
      echo "⚠️  Incomplete: $yaml_count/$current_total FBC $env YAMLs"
      echo "   ⮕ Next: Create missing FBC $env releases (Step $step_num)"
    fi
  else
    echo "✅ All $yaml_count FBC $env YAMLs"
  fi
}

# Helper function: Check component release status on cluster
# Args:
#   $1 - Release name from YAML
#   $2 - Environment type ("stage" or "prod") for error messages
# Uses global: RELEASE_STATE for conditional reporting
#
# Note: Release CRs are created in submariner-tenant namespace but get archived
# after completion (visible in Konflux UI but not via 'oc get'). For completed
# prod releases, we verify via registry.redhat.io instead.
check_component_release_status() {
  local release_name=$1
  local env=$2
  local status
  local reason
  local env_type

  if [ -z "$release_name" ]; then
    return 1
  fi

  # Extract just "stage" or "prod" from env parameter (may include step numbers)
  env_type=$(echo "$env" | grep -oE '^(stage|prod)' || echo "")

  # Check submariner-tenant namespace (where Release CRs are created per ReleasePlanAdmission origin)
  status=$(oc get release "$release_name" -n submariner-tenant \
    -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
  reason=$(oc get release "$release_name" -n submariner-tenant \
    -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

  if [ -z "$status" ]; then
    # Release CR not found - may be archived or not yet applied
    # For completed prod releases, verify via production registry
    if [ "$RELEASE_STATE" = "complete" ] && [ "$env_type" = "prod" ]; then
      # For completed prod releases, check production registry as source of truth
      local bundle_version
      bundle_version=$(skopeo inspect "docker://registry.redhat.io/rhacm2/submariner-operator-bundle:v$VERSION" 2>/dev/null | \
        jq -r '.Labels.version // empty' 2>/dev/null || true)

      if [ "$bundle_version" = "v$VERSION" ]; then
        echo "   ✅ Released to production (verified in registry)"
      else
        echo "   ⚠️  Not found on cluster or registry"
      fi
    else
      # For in-progress or stage releases, missing CR is a blocker
      echo "   ⚠️  Not found on cluster"
      if [ "$RELEASE_STATE" != "complete" ]; then
        echo "   ⮕ Next: Apply $env release"
      fi
    fi
  elif [ "$status" = "True" ] && [ "$reason" = "Succeeded" ]; then
    echo "   ✅ Release succeeded"
  elif [ "$reason" = "Progressing" ]; then
    echo "   🔄 Release in progress"
  else
    echo "   ❌ Release failed: $reason"
    echo "   ⮕ Next: Debug failure"
  fi
}

# Helper function: Check if a version label in a Dockerfile matches expected value
# Args:
#   $1 - GitHub repo name (e.g., "submariner-operator")
#   $2 - Dockerfile path in repo
#   $3 - Label name to check ("version", "csv-version", etc.)
#   $4 - Expected value
check_version_label() {
  local repo=$1
  local file=$2
  local label_name=$3
  local expected=$4
  local CONTENT
  local ACTUAL

  CONTENT=$(gh api "repos/submariner-io/$repo/contents/$file?ref=$BRANCH" --jq '.content' 2>/dev/null | base64 -d 2>/dev/null || true)
  if [ -z "$CONTENT" ]; then
    echo "   ⚠️  Cannot fetch $repo/$file" >&2
    return
  fi

  # Bundle files use LABEL directives, others use bare version= lines
  if [ "$file" = "bundle.Dockerfile.konflux" ]; then
    # Extract from LABEL lines with quoted values: LABEL version="v0.22.0"
    ACTUAL=$(echo "$CONTENT" | grep "^LABEL $label_name=" | sed -n 's/.*="\([^"]*\)"/\1/p' | head -1 || true)
  else
    # Extract from version= lines (not ldflags): version="v0.22.0"
    ACTUAL=$(echo "$CONTENT" | grep '^ *version=' | grep -v ldflags | grep -oP 'v[0-9.]+' | head -1 || true)
  fi

  if [ "$ACTUAL" != "$expected" ]; then
    INCORRECT+=("$repo/$file ($label_name: $ACTUAL)")
  fi
}

# Helper function: Detect current release phase based on workflow state
# Returns one of: upstream-prep, component-prep, upstream-release, component-stage,
#                 fbc-stage, qe-approval, component-prod, fbc-prod, complete
#
# Uses globals (set by step check functions):
#   RELEASE_STATE, IS_ZSTREAM, VERSION, MAJOR_MINOR_DASH, SNAPSHOT
#   Y-stream: BRANCH_CHECK, STAGE_PLAN, MISSING_TEKTON
#   Build: TAG_EXISTS, WRONG_COUNT, IMAGE_VERSION
#   Stage: STAGE_YAML, FBC_STAGE_YAML_COUNT, FBC_SUCCEEDED
#   Prod: PROD_YAML, FBC_PROD_YAML_COUNT, FBC_PROD_SUCCEEDED
detect_current_phase() {
  # Use release state detection FIRST (most reliable signal)
  # Completed releases have prod YAML, so they return "complete" immediately
  # This prevents false phase detection based on missing/cleaned-up resources
  if [ "$RELEASE_STATE" = "complete" ]; then
    echo "complete"
    return
  fi

  # Not-started releases have no YAMLs
  if [ "$RELEASE_STATE" = "not-started" ]; then
    echo "not-started"
    return
  fi

  # For in-progress releases, check blockers in workflow order
  # Y-stream blockers first (early exit pattern)
  if [ "$IS_ZSTREAM" = "false" ]; then
    [ -z "$BRANCH_CHECK" ] && echo "upstream-prep" && return
    [ -z "$STAGE_PLAN" ] && echo "upstream-prep" && return
    [ "$MISSING_TEKTON" -gt 0 ] && echo "component-prep" && return
  fi

  # Common blockers (apply to both Y and Z streams)
  [ -z "$TAG_EXISTS" ] && echo "upstream-release" && return
  [ "$WRONG_COUNT" -gt 0 ] && echo "upstream-release" && return
  [ -z "$SNAPSHOT" ] && echo "upstream-release" && return

  # Reuse IMAGE_VERSION from test verification if available, otherwise fetch
  local IMAGE_VERSION_LOCAL="${IMAGE_VERSION:-}"
  if [ "${IMAGE_VERSION_FETCHED:-false}" != "true" ]; then
    local IMAGE
    IMAGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
      -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)
    if [ -n "$IMAGE" ]; then
      IMAGE_VERSION_LOCAL=$(skopeo inspect "docker://$IMAGE" 2>/dev/null | jq -r '.Labels.version' 2>/dev/null || true)
    fi
  fi

  [ -n "$IMAGE_VERSION_LOCAL" ] && [ "$IMAGE_VERSION_LOCAL" != "v$VERSION" ] && echo "upstream-release" && return

  # Stage blockers
  [ -z "$STAGE_YAML" ] && echo "component-stage" && return
  [ "$FBC_STAGE_YAML_COUNT" -eq 0 ] && echo "fbc-stage" && return
  [ "$FBC_SUCCEEDED" -lt "$FBC_STAGE_YAML_COUNT" ] && echo "fbc-stage" && return

  # QE approval checkpoint
  [ -z "$PROD_YAML" ] && echo "qe-approval" && return

  # Prod blockers (should not reach here if RELEASE_STATE = "complete")
  [ "$FBC_PROD_YAML_COUNT" -eq 0 ] && echo "component-prod" && return
  [ "$FBC_PROD_SUCCEEDED" -lt "$FBC_PROD_YAML_COUNT" ] && echo "fbc-prod" && return

  # All in-progress conditions met (should match "complete" state)
  echo "complete"
}

# Helper function: Check FBC release status across OCP versions in scope
# Args:
#   $1 = environment (stage/prod)
#   $2 = full_version_dash
#   $3 = scope (space-separated OCP versions, e.g., "16 17 18 19 20") [optional, defaults to all]
# Sets globals: FBC_NOT_APPLIED, FBC_IN_PROGRESS, FBC_SUCCEEDED, FBC_RELEASE_FAILED (for stage)
#              FBC_PROD_NOT_APPLIED, FBC_PROD_IN_PROGRESS, FBC_PROD_SUCCEEDED, FBC_PROD_FAILED (for prod)
check_fbc_release_status() {
  local env=$1
  local version_dash=$2
  local scope="${3:-$OCP_VERSIONS}"  # Default to all if not specified

  # Initialize counters based on environment
  if [ "$env" = "stage" ]; then
    FBC_NOT_APPLIED=0
    FBC_IN_PROGRESS=0
    FBC_SUCCEEDED=0
    FBC_RELEASE_FAILED=0
  else
    FBC_PROD_NOT_APPLIED=0
    FBC_PROD_IN_PROGRESS=0
    FBC_PROD_SUCCEEDED=0
    FBC_PROD_FAILED=0
  fi

  # Loop through OCP versions in scope
  for OCP_VERSION in $scope; do
    local FBC_RELEASE
    FBC_RELEASE=$(oc get release -n submariner-tenant --no-headers 2>/dev/null \
      | grep "submariner-fbc-4-$OCP_VERSION-$env.*$version_dash" | tail -1 | awk '{print $1}' || true)

    if [ -z "$FBC_RELEASE" ]; then
      if [ "$env" = "stage" ]; then
        FBC_NOT_APPLIED=$((FBC_NOT_APPLIED + 1))
      else
        FBC_PROD_NOT_APPLIED=$((FBC_PROD_NOT_APPLIED + 1))
      fi
    else
      local FBC_STATUS FBC_REASON
      FBC_STATUS=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
      FBC_REASON=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

      if [ "$FBC_STATUS" = "True" ] && [ "$FBC_REASON" = "Succeeded" ]; then
        if [ "$env" = "stage" ]; then
          FBC_SUCCEEDED=$((FBC_SUCCEEDED + 1))
        else
          FBC_PROD_SUCCEEDED=$((FBC_PROD_SUCCEEDED + 1))
        fi
      elif [ "$FBC_REASON" = "Progressing" ]; then
        if [ "$env" = "stage" ]; then
          FBC_IN_PROGRESS=$((FBC_IN_PROGRESS + 1))
        else
          FBC_PROD_IN_PROGRESS=$((FBC_PROD_IN_PROGRESS + 1))
        fi
      else
        if [ "$env" = "stage" ]; then
          FBC_RELEASE_FAILED=$((FBC_RELEASE_FAILED + 1))
        else
          FBC_PROD_FAILED=$((FBC_PROD_FAILED + 1))
        fi
      fi
    fi
  done
}

# ============================================================================
# Check Functions (one per workflow step)
# ============================================================================

# Step 1: Release Branch
check_step_1() {
  BRANCH_CHECK=$(git ls-remote --heads https://github.com/submariner-io/submariner-operator refs/heads/release-$MAJOR_MINOR 2>/dev/null | grep -o "refs/heads/release-$MAJOR_MINOR" || true)

  if [ -n "$BRANCH_CHECK" ]; then
    echo "✅ release-$MAJOR_MINOR branch exists"
  else
    echo "❌ release-$MAJOR_MINOR branch not found"
    echo "   ⮕ Next: Create upstream release branches (Step 1)"
  fi
}

# Step 2: Konflux ReleasePlans
check_step_2() {
  STAGE_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-stage-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)
  PROD_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-prod-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)

  if [ -n "$STAGE_PLAN" ] && [ -n "$PROD_PLAN" ]; then
    echo "✅ ReleasePlans deployed"
  elif [ -n "$STAGE_PLAN" ] || [ -n "$PROD_PLAN" ]; then
    echo "⚠️  Partial: $([ -n "$STAGE_PLAN" ] && echo "stage" || echo "prod") only"
    echo "   ⮕ Next: Complete downstream configuration (Step 2)"
  else
    echo "❌ ReleasePlans not found"
    echo "   ⮕ Next: Configure downstream release (Step 2)"
  fi
}

# Step 3: Component Tekton Config
check_step_3() {
  MISSING_TEKTON=0
  MISSING_REPOS=()

  for repo in submariner-operator submariner lighthouse shipyard subctl; do
    TEKTON_COUNT=$(gh api "repos/submariner-io/$repo/contents/.tekton?ref=release-$MAJOR_MINOR" --jq 'length' 2>/dev/null || echo "0")

    if [ "$TEKTON_COUNT" = "0" ] || ! echo "$TEKTON_COUNT" | grep -qE '^[0-9]+$'; then
      MISSING_REPOS+=("$repo")
      MISSING_TEKTON=$((MISSING_TEKTON + 1))
    fi
  done

  if [ "$MISSING_TEKTON" -eq 0 ]; then
    echo "✅ All 5 repos configured"
  else
    echo "❌ Missing Tekton configs: $MISSING_TEKTON/5"
    for repo in "${MISSING_REPOS[@]}"; do
      echo "   - $repo"
    done
    echo "   ⮕ Next: Fix Tekton config PRs (Step 3)"
  fi
}

# Step 3b: Bundle Tekton Config
check_step_3b() {
  # Reuse snapshot from global scope (fetched before step checks)
  if [ -n "$SNAPSHOT" ]; then
    BUNDLE_IN_SNAPSHOT=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
      -o jsonpath="{.spec.components[?(@.name==\"submariner-bundle-$MAJOR_MINOR_DASH\")].name}" 2>/dev/null || true)

    if [ -n "$BUNDLE_IN_SNAPSHOT" ]; then
      TEST_STATUS=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
        -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

      if [ -n "$TEST_STATUS" ]; then
        EC_PASSED=$(echo "$TEST_STATUS" | jq -r '.[] | select(.scenario | contains("enterprise-contract")) | select(.status == "TestPassed") | .status' 2>/dev/null || true)

        if [ -n "$EC_PASSED" ]; then
          echo "✅ Bundle configured and passing EC"
        else
          echo "⚠️  Bundle in snapshot but EC tests failing"
          echo "   ⮕ Next: Fix bundle EC violations (Step 4)"
        fi
      else
        echo "⚠️  Bundle in snapshot, no test status"
      fi
    else
      echo "❌ Bundle not in snapshot"
      echo "   ⮕ Next: Fix bundle Tekton config (Step 3b)"
    fi
  else
    echo "⏭️  Skipped (no component snapshot)"
  fi
}

# Step 4: Enterprise Contract Validation
check_step_4() {
  if [ -z "$SNAPSHOT" ]; then
    echo "⏭️  Skipped (no snapshot)"
  else
    TEST_STATUS=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
      -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

    if [ -n "$TEST_STATUS" ]; then
      EC_FAILED=$(echo "$TEST_STATUS" | jq -r '.[] | select(.scenario | contains("enterprise-contract")) | select(.status != "TestPassed") | "\(.scenario): \(.status)"' 2>/dev/null || true)

      if [ -z "$EC_FAILED" ]; then
        echo "✅ All EC validations passed"
      else
        echo "❌ EC violations detected:"
        echo "$EC_FAILED" | while IFS= read -r line; do
          echo "   - $line"
        done
        echo "   ⮕ Next: Fix EC violations (Step 4)"
      fi
    else
      echo "⚠️  No test status available"
    fi
  fi
}

# Step 5: CVE Scanning
check_step_5() {
  if [ -z "$SNAPSHOT" ]; then
    echo "⏭️  Skipped (no snapshot)"
  else
    echo "ℹ️  CVE scanning requires manual review"
    echo "   - Upstream: grype scan on release-$MAJOR_MINOR (7 repos)"
    echo "   - Downstream: Clair reports from snapshot $SNAPSHOT"
    echo "   ⮕ Next: Run CVE scans and triage results (Step 5)"
  fi
}

# Step 5b: Version Labels
check_step_5b() {
  local BRANCH="release-$MAJOR_MINOR"
  INCORRECT=()

  # Check all Dockerfiles
  check_version_label "submariner-operator" "package/Dockerfile.submariner-operator.konflux" "version" "v$VERSION"
  check_version_label "submariner-operator" "bundle.Dockerfile.konflux" "csv-version" "$VERSION"
  check_version_label "submariner-operator" "bundle.Dockerfile.konflux" "release" "v$VERSION"
  check_version_label "submariner-operator" "bundle.Dockerfile.konflux" "version" "v$VERSION"
  check_version_label "submariner" "package/Dockerfile.submariner-gateway.konflux" "version" "v$VERSION"
  check_version_label "submariner" "package/Dockerfile.submariner-globalnet.konflux" "version" "v$VERSION"
  check_version_label "submariner" "package/Dockerfile.submariner-route-agent.konflux" "version" "v$VERSION"
  check_version_label "lighthouse" "package/Dockerfile.lighthouse-agent.konflux" "version" "v$VERSION"
  check_version_label "lighthouse" "package/Dockerfile.lighthouse-coredns.konflux" "version" "v$VERSION"
  check_version_label "shipyard" "package/Dockerfile.nettest.konflux" "version" "v$VERSION"
  check_version_label "subctl" "package/Dockerfile.subctl.konflux" "version" "v$VERSION"

  WRONG_COUNT=${#INCORRECT[@]}
  if [ "$WRONG_COUNT" -eq 0 ]; then
    echo "✅ All 9 Dockerfiles (11 version labels) correct"
  else
    echo "❌ $WRONG_COUNT version label(s) need update:"
    for f in "${INCORRECT[@]}"; do
      echo "   - $f"
    done
    echo "   ⮕ Next: Update version labels (Step 5b)"
  fi
}

# Step 6: Upstream Release
check_step_6() {
  TAG_EXISTS=$(gh api repos/submariner-io/submariner-operator/tags \
    --jq ".[] | select(.name == \"v$VERSION\") | .name" 2>/dev/null || true)

  if [ -n "$TAG_EXISTS" ]; then
    # Get tag object URL, fetch tag details, extract date
    TAG_DATE=$(gh api "repos/submariner-io/submariner-operator/git/refs/tags/v$VERSION" \
      --jq '.object.url' 2>/dev/null | xargs gh api 2>/dev/null | jq -r '.tagger.date // .committer.date' || true)
    if [ -n "$TAG_DATE" ]; then
      FORMATTED_DATE=$(date -d "$TAG_DATE" +'%Y-%m-%d %H:%M UTC' 2>/dev/null || echo "$TAG_DATE")
      echo "✅ v$VERSION tag exists (created $FORMATTED_DATE)"
    else
      echo "✅ v$VERSION tag exists"
    fi
  else
    echo "❌ v$VERSION tag not found"
    echo "   ⮕ Next: Create upstream release (Step 6)"
  fi
}

# Step 7: Component Snapshots and Bundle SHAs
check_step_7() {
  # Reuse snapshot from global scope (fetched before step checks)
  if [ -z "$SNAPSHOT" ]; then
    echo "❌ No component snapshots found"
    echo "   ⮕ Next: Fix version labels, wait for rebuild"
  else
    SNAPSHOT_AGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    if [ -n "$SNAPSHOT_AGE" ]; then
      FORMATTED_AGE=$(date -d "$SNAPSHOT_AGE" +'%Y-%m-%d %H:%M' 2>/dev/null || echo "$SNAPSHOT_AGE")
      echo "📸 Latest: $SNAPSHOT ($FORMATTED_AGE)"
    else
      echo "📸 Latest: $SNAPSHOT"
    fi

    TEST_STATUS=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
      -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

    if [ -n "$TEST_STATUS" ]; then
      ALL_PASSED=$(echo "$TEST_STATUS" | jq -r '.[] | select(.status == "TestPassed") | .status' 2>/dev/null | wc -l || echo 0)
      TOTAL_TESTS=$(echo "$TEST_STATUS" | jq '. | length' 2>/dev/null || echo 0)

      if [ "$ALL_PASSED" -eq "$TOTAL_TESTS" ] && [ "$TOTAL_TESTS" -gt 0 ]; then
        echo "   ✅ All tests passed ($ALL_PASSED/$TOTAL_TESTS)"

        IMAGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
          -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)

        if [ -n "$IMAGE" ]; then
          IMAGE_VERSION=$(skopeo inspect "docker://$IMAGE" 2>/dev/null | jq -r '.Labels.version' 2>/dev/null || true)
          IMAGE_VERSION_FETCHED=true
          if [ "$IMAGE_VERSION" = "v$VERSION" ]; then
            echo "   ✅ Image labels: v$VERSION"
          else
            echo "   ⚠️  Image labels: $IMAGE_VERSION (expected v$VERSION)"
            echo "      Snapshot built before label update - needs rebuild"
            echo "   ⮕ Next: Wait for rebuild after version label PRs merge (~15-30 min)"
          fi
        fi
      else
        echo "   ❌ Tests: $ALL_PASSED/$TOTAL_TESTS passed"
        echo "   ⮕ Next: Fix test failures"
      fi
    else
      echo "   ⚠️  No test status available"
    fi
  fi

  echo ""
  echo "[Step 7] Bundle SHAs"

  # For completed releases: check bundle against snapshot in release YAML
  # For pre-release: check bundle against latest snapshot
  RELEASE_SNAPSHOT=""
  STAGE_YAML=$(find "releases/$MAJOR_MINOR/stage/" -name "submariner-$FULL_VERSION_DASH-stage-*.yaml" 2>/dev/null | tail -1 || true)
  if [ -n "$STAGE_YAML" ]; then
    RELEASE_SNAPSHOT=$(awk '/^  snapshot:/ {print $2}' "$STAGE_YAML" 2>/dev/null || true)
  fi

  # Use release snapshot if exists, otherwise latest
  CHECK_SNAPSHOT="${RELEASE_SNAPSHOT:-$SNAPSHOT}"

  if [ -n "$CHECK_SNAPSHOT" ]; then
    SNAPSHOT_TIME=$(oc get snapshot "$CHECK_SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)

    if [ -n "$SNAPSHOT_TIME" ]; then
      SNAPSHOT_EPOCH=$(date -d "$SNAPSHOT_TIME" +%s 2>/dev/null || echo 0)

      # Get bundle CSV last commit time
      BUNDLE_CSV_DATE=$(gh api "repos/submariner-io/submariner-operator/commits?path=bundle/manifests/submariner.clusterserviceversion.yaml&sha=release-$MAJOR_MINOR" \
        --jq '.[0].commit.committer.date' 2>/dev/null || true)

      if [ -n "$BUNDLE_CSV_DATE" ] && [ "$SNAPSHOT_EPOCH" -gt 0 ]; then
        BUNDLE_EPOCH=$(date -d "$BUNDLE_CSV_DATE" +%s 2>/dev/null || echo 0)

        # Bundle should be updated AFTER snapshot (or close enough - within 1 hour before for clock skew)
        TIME_DIFF=$((BUNDLE_EPOCH - SNAPSHOT_EPOCH))
        if [ "$TIME_DIFF" -gt -3600 ]; then
          FORMATTED_BUNDLE_DATE=$(date -d "$BUNDLE_CSV_DATE" +'%Y-%m-%d %H:%M' 2>/dev/null || echo "$BUNDLE_CSV_DATE")
          if [ -n "$RELEASE_SNAPSHOT" ]; then
            echo "✅ Bundle matches release ($FORMATTED_BUNDLE_DATE)"
          else
            echo "✅ Bundle updated ($FORMATTED_BUNDLE_DATE)"
          fi
        else
          FORMATTED_BUNDLE_DATE=$(date -d "$BUNDLE_CSV_DATE" +'%Y-%m-%d' 2>/dev/null || echo "$BUNDLE_CSV_DATE")
          echo "❌ Bundle outdated ($FORMATTED_BUNDLE_DATE, older than snapshot)"
          echo "   ⮕ Next: Update bundle SHAs (Step 7)"
        fi
      else
        echo "⚠️  Cannot verify bundle age"
      fi
    else
      echo "⚠️  Cannot get snapshot timestamp"
    fi
  else
    echo "⏭️  Skipped (no snapshot)"
  fi
}

# Step 8-10: Component Stage Release
check_step_8_10() {
  STAGE_YAML=$(find "releases/$MAJOR_MINOR/stage/" -name "submariner-$FULL_VERSION_DASH-stage-*.yaml" 2>/dev/null | tail -1 || true)

  if [ -z "$STAGE_YAML" ]; then
    echo "❌ No stage release YAML"
    echo "   ⮕ Next: Create stage release (Step 8)"
  else
    echo "📄 Stage YAML: $(basename "$STAGE_YAML")"

    # Check if release notes present (Step 9)
    if grep -q "releaseNotes:" "$STAGE_YAML" 2>/dev/null; then
      echo "   ✅ Release notes present"
    else
      echo "   ⚠️  No release notes"
      echo "   ⮕ Next: Add release notes (Step 9)"
    fi

    # Check if applied to cluster (Step 10)
    RELEASE_NAME=$(awk '/^  name:/ {print $2}' "$STAGE_YAML" 2>/dev/null || true)
    check_component_release_status "$RELEASE_NAME" "stage (Step 10)"
  fi
}

# Step 10b: Check Stage Build
check_step_10b() {
  echo "⏭️  Skipped (status in Step 8-10)"
}

# Step 11: FBC Catalog Update
check_step_11() {
  # State-aware snapshot selection:
  # - Complete: Use historical snapshots (from YAMLs matched by date)
  # - In-progress: Use latest snapshots (current cluster state)
  FBC_MISSING=0
  FBC_FAILED=0

  # Get component YAML date for historical matching (completed releases only)
  local COMPONENT_DATE=""
  if [ "$RELEASE_STATE" = "complete" ]; then
    COMPONENT_DATE=$(get_component_yaml_date "stage")
  fi

  for OCP_VERSION in $OCP_VERSIONS; do
    FBC_SNAPSHOT=""

    # State-aware snapshot selection
    if [ "$RELEASE_STATE" = "complete" ] && [ -n "$COMPONENT_DATE" ]; then
      # For completed releases: match FBC YAML by date proximity to component release
      FBC_YAML=$(find_fbc_yaml_by_date "$OCP_VERSION" "stage" "$COMPONENT_DATE")

      if [ -n "$FBC_YAML" ]; then
        FBC_SNAPSHOT=$(awk '/^  snapshot:/ {print $2}' "$FBC_YAML" 2>/dev/null || true)
      fi
    else
      # For in-progress or not-started: use latest snapshot (current verification)
      FBC_SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
        | grep "^submariner-fbc-4-$OCP_VERSION" | tail -1 | awk '{print $1}' || true)
    fi

    if [ -z "$FBC_SNAPSHOT" ]; then
      if [ "$FBC_MISSING" -eq 0 ]; then
        echo "❌ Missing FBC snapshots:"
      fi
      echo "   - OCP 4.$OCP_VERSION"
      FBC_MISSING=$((FBC_MISSING + 1))
    else
      # Check test status
      FBC_TEST_STATUS=$(oc get snapshot "$FBC_SNAPSHOT" -n submariner-tenant \
        -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

      if [ -n "$FBC_TEST_STATUS" ]; then
        FBC_ALL_PASSED=$(echo "$FBC_TEST_STATUS" | jq -r '.[] | select(.status == "TestPassed") | .status' 2>/dev/null | wc -l || echo 0)
        FBC_TOTAL=$(echo "$FBC_TEST_STATUS" | jq '. | length' 2>/dev/null || echo 0)

        if [ "$FBC_ALL_PASSED" -ne "$FBC_TOTAL" ] || [ "$FBC_TOTAL" -eq 0 ]; then
          if [ "$FBC_FAILED" -eq 0 ]; then
            echo "❌ FBC snapshots with test failures:"
          fi
          echo "   - OCP 4.$OCP_VERSION: $FBC_ALL_PASSED/$FBC_TOTAL passed"
          FBC_FAILED=$((FBC_FAILED + 1))
        fi
      fi
    fi
  done

  # State-aware reporting
  if [ "$RELEASE_STATE" = "complete" ]; then
    # Completed releases: show historical verification results
    if [ "$FBC_MISSING" -eq 0 ] && [ "$FBC_FAILED" -eq 0 ]; then
      echo "✅ All FBC stage releases succeeded (verified in catalog)"
    else
      echo "⚠️  FBC stage snapshots incomplete at release time"
      if [ "$FBC_MISSING" -gt 0 ] || [ "$FBC_FAILED" -gt 0 ]; then
        echo "   ℹ️  Note: Current FBC snapshots may differ (release is complete)"
      fi
    fi
  else
    # In-progress or not-started: show current verification with actionable next steps
    if [ "$FBC_MISSING" -eq 0 ] && [ "$FBC_FAILED" -eq 0 ]; then
      echo "✅ All FBC snapshots ready (OCP 4.16-4.21)"
    else
      if [ "$FBC_FAILED" -gt 0 ]; then
        echo "   ⮕ Next: Fix FBC tests and wait for rebuild"
      else
        echo "   ⮕ Next: Update FBC catalog (Step 11)"
      fi
    fi
  fi
}

# Step 12-13: FBC Stage Releases
check_step_12_13() {
  # FBC releases follow component releases - check if component release exists first
  STAGE_YAML=$(find "releases/$MAJOR_MINOR/stage/" -name "submariner-$FULL_VERSION_DASH-stage-*.yaml" 2>/dev/null | tail -1 || true)

  if [ -z "$STAGE_YAML" ]; then
    echo "ℹ️  Not released via Konflux (no component release)"
    echo "   FBC releases follow component releases"
    # Initialize counters for summary section
    FBC_NOT_APPLIED=0
    FBC_IN_PROGRESS=0
    FBC_SUCCEEDED=0
    FBC_RELEASE_FAILED=0
    return
  fi

  # Get OCP version scope for this release (inferred from YAMLs created near component release)
  SCOPE_STAGE=$(get_release_ocp_scope "stage")
  FBC_STAGE_YAML_COUNT=$(echo "$SCOPE_STAGE" | wc -w)

  CURRENT_TOTAL=6  # Current supported OCP versions (4-16 through 4-21)

  if [ "$FBC_STAGE_YAML_COUNT" -eq 0 ]; then
    echo "❌ No FBC stage YAMLs"
    echo "   ⮕ Next: Create FBC stage releases (Step 12)"
    # Initialize counters for summary section
    FBC_NOT_APPLIED=0
    FBC_IN_PROGRESS=0
    FBC_SUCCEEDED=0
    FBC_RELEASE_FAILED=0
    return
  fi

  # Report scope with context about OCP versions
  report_fbc_scope "stage" "$FBC_STAGE_YAML_COUNT" "$SCOPE_STAGE" "12"

  # Check cluster status using helper function (only check versions in scope)
  check_fbc_release_status "stage" "$FULL_VERSION_DASH" "$SCOPE_STAGE"

  # Report status (conditional based on release state)
  if [ "$RELEASE_STATE" = "complete" ]; then
    # For completed releases, only show actual state without "Next" suggestions
    if [ "$FBC_SUCCEEDED" -gt 0 ]; then
      echo "   ✅ Releases succeeded: $FBC_SUCCEEDED/$FBC_STAGE_YAML_COUNT"
    elif [ "$FBC_NOT_APPLIED" -gt 0 ]; then
      echo "   ℹ️  Not on cluster: $FBC_NOT_APPLIED/$FBC_STAGE_YAML_COUNT (may be deleted)"
    fi
  else
    # For in-progress releases, report blockers with "Next" steps
    if [ "$FBC_SUCCEEDED" -eq "$FBC_STAGE_YAML_COUNT" ]; then
      echo "   ✅ All releases succeeded ($FBC_SUCCEEDED/$FBC_STAGE_YAML_COUNT)"
    elif [ "$FBC_NOT_APPLIED" -gt 0 ]; then
      echo "   ⏳ Not applied: $FBC_NOT_APPLIED/$FBC_STAGE_YAML_COUNT"
      echo "   ⮕ Next: Apply FBC stage releases (Step 13)"
    elif [ "$FBC_IN_PROGRESS" -gt 0 ]; then
      echo "   🔄 In progress: $FBC_IN_PROGRESS/$FBC_STAGE_YAML_COUNT"
    elif [ "$FBC_RELEASE_FAILED" -gt 0 ]; then
      echo "   ❌ Failed: $FBC_RELEASE_FAILED/$FBC_STAGE_YAML_COUNT"
      echo "   ⮕ Next: Debug failures (Step 13b)"
    fi
  fi
}

# Step 13b: Check FBC Stage
check_step_13b() {
  echo "⏭️  Skipped (status in Step 12-13)"
}

# Step 14: QE Approval
check_step_14() {
  echo "⏸️  Manual checkpoint"
  echo "   ⮕ Next: Share with QE, wait for approval"
}

# Step 15-16: Component Prod Release
check_step_15_16() {
  PROD_YAML=$(find "releases/$MAJOR_MINOR/prod/" -name "submariner-$FULL_VERSION_DASH-prod-*.yaml" 2>/dev/null | tail -1 || true)

  if [ -z "$PROD_YAML" ]; then
    echo "❌ No prod release YAML"
    echo "   ⮕ Next: Create prod release (Step 15)"
  else
    echo "📄 Prod YAML: $(basename "$PROD_YAML")"

    # Check if applied to cluster (Step 16)
    PROD_RELEASE_NAME=$(awk '/^  name:/ {print $2}' "$PROD_YAML" 2>/dev/null || true)
    check_component_release_status "$PROD_RELEASE_NAME" "prod (Step 16)"
  fi
}

# Step 16b: Check Prod Build
check_step_16b() {
  echo "⏭️  Skipped (status in Step 15-16)"
}

# Step 17-18: FBC Prod Releases
check_step_17_18() {
  # FBC releases follow component releases - check if component release exists first
  PROD_YAML=$(find "releases/$MAJOR_MINOR/prod/" -name "submariner-$FULL_VERSION_DASH-prod-*.yaml" 2>/dev/null | tail -1 || true)

  if [ -z "$PROD_YAML" ]; then
    echo "ℹ️  Not released via Konflux (no component release)"
    echo "   FBC releases follow component releases"
    # Initialize counters for summary section
    FBC_PROD_NOT_APPLIED=0
    FBC_PROD_IN_PROGRESS=0
    FBC_PROD_SUCCEEDED=0
    FBC_PROD_FAILED=0
    return
  fi

  # Get OCP version scope for this release (inferred from YAMLs created near component release)
  SCOPE_PROD=$(get_release_ocp_scope "prod")
  FBC_PROD_YAML_COUNT=$(echo "$SCOPE_PROD" | wc -w)

  CURRENT_TOTAL=6  # Current supported OCP versions (4-16 through 4-21)

  if [ "$FBC_PROD_YAML_COUNT" -eq 0 ]; then
    echo "❌ No FBC prod YAMLs"
    echo "   ⮕ Next: Create FBC prod releases (Step 17)"
    # Initialize counters for summary section
    FBC_PROD_NOT_APPLIED=0
    FBC_PROD_IN_PROGRESS=0
    FBC_PROD_SUCCEEDED=0
    FBC_PROD_FAILED=0
    return
  fi

  # Report scope with context about OCP versions
  report_fbc_scope "prod" "$FBC_PROD_YAML_COUNT" "$SCOPE_PROD" "17"

  # Check cluster status using helper function (only check versions in scope)
  check_fbc_release_status "prod" "$FULL_VERSION_DASH" "$SCOPE_PROD"

  # Report status (conditional based on release state)
  if [ "$RELEASE_STATE" = "complete" ]; then
    # For completed releases, only show actual state without "Next" suggestions
    if [ "$FBC_PROD_SUCCEEDED" -gt 0 ]; then
      echo "   ✅ Releases succeeded: $FBC_PROD_SUCCEEDED/$FBC_PROD_YAML_COUNT"
      [ "$FBC_PROD_SUCCEEDED" -eq "$FBC_PROD_YAML_COUNT" ] && echo "   🎉 Release complete!"
    elif [ "$FBC_PROD_NOT_APPLIED" -gt 0 ]; then
      echo "   ℹ️  Not on cluster: $FBC_PROD_NOT_APPLIED/$FBC_PROD_YAML_COUNT (may be deleted)"
    fi
  else
    # For in-progress releases, report blockers with "Next" steps
    if [ "$FBC_PROD_SUCCEEDED" -eq "$FBC_PROD_YAML_COUNT" ]; then
      echo "   ✅ All releases succeeded ($FBC_PROD_SUCCEEDED/$FBC_PROD_YAML_COUNT)"
      echo "   🎉 Release complete!"
    elif [ "$FBC_PROD_NOT_APPLIED" -gt 0 ]; then
      echo "   ⏳ Not applied: $FBC_PROD_NOT_APPLIED/$FBC_PROD_YAML_COUNT"
      echo "   ⮕ Next: Apply FBC prod releases (Step 18)"
    elif [ "$FBC_PROD_IN_PROGRESS" -gt 0 ]; then
      echo "   🔄 In progress: $FBC_PROD_IN_PROGRESS/$FBC_PROD_YAML_COUNT"
    elif [ "$FBC_PROD_FAILED" -gt 0 ]; then
      echo "   ❌ Failed: $FBC_PROD_FAILED/$FBC_PROD_YAML_COUNT"
      echo "   ⮕ Next: Debug failures (Step 18b)"
    fi
  fi
}

# Step 18b: Check FBC Prod
check_step_18b() {
  echo "⏭️  Skipped (status in Step 17-18)"
}

# Step 19: Share Prod with QE
check_step_19() {
  echo "ℹ️  Manual step - share prod URLs with QE"
}

# Step 20: Update FBC Templates
check_step_20() {
  echo "ℹ️  Optional - update FBC templates with prod URLs"
}

# ============================================================================
# Main Execution
# ============================================================================

# Header
echo "=== Submariner $VERSION Release Status ==="
echo ""

# Fetch latest component snapshot once for Steps 3b-7 (optimization)
SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
  | grep "^submariner-$MAJOR_MINOR_DASH" | tail -1 | awk '{print $1}' || true)

# Initialize variables that may not be set if steps are skipped
WRONG_COUNT=0

# Detect release state (complete/in-progress/not-started) for conditional reporting
RELEASE_STATE=$(detect_release_state)

# Main loop: Iterate through steps
CURRENT_PHASE=""

for step_def in "${RELEASE_STEPS[@]}"; do
  step_num=$(get_step_field "$step_def" 1)
  step_name=$(get_step_field "$step_def" 2)
  step_phase=$(get_step_field "$step_def" 3)
  step_stream=$(get_step_field "$step_def" 4)
  step_check_nums=$(get_step_field "$step_def" 6)

  # Print phase header when phase changes
  if [ "$step_phase" != "$CURRENT_PHASE" ]; then
    CURRENT_PHASE="$step_phase"
    echo "━━━ ${PHASE_NAMES[$step_phase]} ━━━"
    echo ""
  fi

  # Print step header
  display_num="$step_num"
  [ -n "$step_check_nums" ] && display_num="$step_check_nums"
  echo "[Step $display_num] $step_name"

  # Check if step applies to current stream
  if ! step_applies_to_stream "$step_stream" "$IS_ZSTREAM"; then
    stream_name=$([ "$step_stream" = "Y" ] && echo "Y-stream" || echo "Z-stream")
    echo "⏭️  N/A ($stream_name only)"
    echo ""
    continue
  fi

  # Call check function
  check_step_${step_num}

  echo ""
done

# Summary
echo "━━━ SUMMARY ━━━"
echo ""

if [ "$IS_ZSTREAM" = "true" ]; then
  BASE_VERSION=$(echo "$VERSION" | grep -oE '^[0-9]+\.[0-9]+')
  echo "Release Type: Z-stream ($BASE_VERSION → $VERSION)"
else
  # Y-stream: handle both X.Y and X.Y.0 formats
  if echo "$VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    # Already has patch version (X.Y.0)
    echo "Release Type: Y-stream ($VERSION)"
  else
    # Just X.Y format
    echo "Release Type: Y-stream ($VERSION.0)"
  fi
fi

# Determine current phase and next steps
CURRENT_PHASE=$(detect_current_phase)

case "$CURRENT_PHASE" in
  not-started)
    echo "Current Phase: Not Started"
    echo "Status: No release artifacts found for $VERSION"
    echo ""
    echo "ℹ️  This version was not released via Konflux"
    echo ""
    echo "NEXT STEPS:"
    if [ "$IS_ZSTREAM" = "false" ]; then
      echo "1. [Step 1] Create release-$MAJOR_MINOR branches (for Y-stream $VERSION.0)"
      echo "2. [Step 2] Configure Konflux ReleasePlans"
    else
      echo "1. [Step 5b] Update version labels in Dockerfiles"
      echo "2. [Step 6] Cut upstream release tag v$VERSION"
    fi
    ;;

  upstream-prep)
    if [ -z "$BRANCH_CHECK" ]; then
      echo "Current Phase: Branch Setup"
      echo "Blocking: Release branch not created"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 1] Create release-$MAJOR_MINOR branches in all repos"
    elif [ -z "$STAGE_PLAN" ]; then
      echo "Current Phase: Downstream Configuration"
      echo "Blocking: ReleasePlans not configured"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 2] Configure Konflux ReleasePlans"
    fi
    ;;

  component-prep)
    echo "Current Phase: Tekton Configuration"
    echo "Blocking: Component Tekton configs not set up"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 3] Fix Tekton config PRs for components"
    ;;

  upstream-release)
    if [ -z "$TAG_EXISTS" ]; then
      echo "Current Phase: Upstream Release"
      echo "Blocking: Upstream tag not created"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 6] Create upstream release (cut tag v$VERSION)"
    elif [ "$WRONG_COUNT" -gt 0 ]; then
      echo "Current Phase: Build Preparation"
      echo "Blocking: Version labels not updated"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 5b] Update $WRONG_COUNT Dockerfile version labels"
      echo "2. [Wait] Snapshot rebuild (~15-30 min after PRs merge)"
      echo "3. [Step 7] Update bundle SHAs"
    elif [ -z "$SNAPSHOT" ]; then
      echo "Current Phase: Build Preparation"
      echo "Blocking: No snapshots found"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Check] Verify builds are running"
      echo "2. [Wait] Wait for first snapshot (~15-30 min)"
    else
      # Reuse IMAGE_VERSION from test verification if available, otherwise fetch
      if [ "${IMAGE_VERSION_FETCHED:-false}" != "true" ]; then
        IMAGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
          -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)
        if [ -n "$IMAGE" ]; then
          IMAGE_VERSION=$(skopeo inspect "docker://$IMAGE" 2>/dev/null | jq -r '.Labels.version' 2>/dev/null || true)
        fi
      fi

      echo "Current Phase: Build Preparation"
      echo "Blocking: Waiting for snapshot rebuild"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Wait] Snapshot rebuild in progress"
      echo "2. [Step 7] Update bundle SHAs after rebuild"
    fi
    ;;

  component-stage)
    echo "Current Phase: Stage Preparation"
    echo "Blocking: Ready for stage release"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 7] Update bundle SHAs with latest snapshot"
    echo "2. [Step 8] Create stage release YAML"
    ;;

  fbc-stage)
    if [ "$FBC_STAGE_YAML_COUNT" -eq 0 ]; then
      echo "Current Phase: Stage Release"
      echo "Blocking: Component stage in progress or complete"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 11] Update FBC catalog with stage bundle"
      echo "2. [Step 12] Create FBC stage releases (6 OCP versions)"
    else
      echo "Current Phase: Stage Release"
      echo "Blocking: FBC stage releases incomplete"
      echo ""
      echo "NEXT STEPS:"
      echo "1. [Step 13] Apply/monitor FBC stage releases"
      echo "2. [Step 14] Share with QE for approval"
    fi
    ;;

  qe-approval)
    echo "Current Phase: QE Approval"
    echo "Blocking: Awaiting QE approval"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 14] Share stage with QE"
    echo "2. [Step 15] Create prod release after QE approval"
    ;;

  component-prod)
    echo "Current Phase: Production Release"
    echo "Blocking: Component prod in progress or complete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 17] Create FBC prod releases (6 OCP versions)"
    echo "2. [Step 18] Apply FBC prod releases"
    ;;

  fbc-prod)
    echo "Current Phase: Production Release"
    echo "Blocking: FBC prod releases incomplete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 18] Apply/monitor FBC prod releases"
    echo "2. [Step 19] Share with QE when complete"
    ;;

  complete)
    echo "Current Phase: Complete"
    echo "Status: ✅ Release $VERSION deployed to production"
    echo ""

    # Show what was released (use prod scope, fall back to stage if no prod YAMLs)
    PROD_SCOPE=$(get_release_ocp_scope "prod")
    PROD_COUNT=$(echo "$PROD_SCOPE" | wc -w)

    # If no prod FBC YAMLs, check stage (release might have completed before FBC was added)
    if [ "$PROD_COUNT" -eq 0 ]; then
      STAGE_SCOPE=$(get_release_ocp_scope "stage")
      STAGE_COUNT=$(echo "$STAGE_SCOPE" | wc -w)
      if [ "$STAGE_COUNT" -gt 0 ]; then
        echo "RELEASED:"
        echo "- Component: submariner-$VERSION"
        echo "- FBC catalogs: $STAGE_COUNT stage only (OCP 4-$STAGE_SCOPE)"
        echo ""
        echo "ℹ️  No prod FBC releases found (release may predate FBC workflow)"
      else
        echo "RELEASED:"
        echo "- Component: submariner-$VERSION"
        echo "- FBC catalogs: None found"
      fi
    else
      echo "RELEASED:"
      echo "- Component: submariner-$VERSION"
      echo "- FBC catalogs: $PROD_COUNT (OCP 4-$PROD_SCOPE)"

      # Note if OCP versions were added since this release
      CURRENT_TOTAL=6
      if [ "$PROD_COUNT" -lt "$CURRENT_TOTAL" ]; then
        MISSING_VERSIONS=$(get_missing_ocp_versions "$PROD_SCOPE")
        if [ -n "$MISSING_VERSIONS" ]; then
          echo ""
          echo "ℹ️  OCP 4-$MISSING_VERSIONS support added after this release"
        fi
      fi
    fi
    ;;

  *)
    echo "Current Phase: Unknown"
    echo "Status: Unable to determine release phase"
    ;;
esac
