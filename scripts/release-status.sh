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

# Detect stream type (Z-stream has patch version: X.Y.Z, Y-stream is X.Y)
IS_ZSTREAM=false
if echo "$VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  IS_ZSTREAM=true
fi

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
  "8|Create Stage Release|component-stage|B|create-release.md|"
  "9|Add Release Notes|component-stage|B|add-release-notes.md|"
  "10|Apply Stage Release|component-stage|B|apply-component-release.md|"
  "10b|Check Stage Build|component-stage|B|check-component-release.md|"

  # Phase 5: FBC Stage
  "11|FBC Catalog Update|fbc-stage|B|update-fbc-stage.md|"
  "12|Create FBC Stage|fbc-stage|B|create-fbc-stage-release.md|12-13"
  "13|Apply FBC Stage|fbc-stage|B|apply-fbc-releases.md|12-13"
  "13b|Check FBC Stage|fbc-stage|B|check-fbc-releases.md|"
  "14|QE Approval|fbc-stage|B|share-with-qe.md|"

  # Phase 6: Component Prod
  "15|Create Prod Release|component-prod|B|create-prod-release.md|"
  "16|Apply Prod Release|component-prod|B|apply-component-release.md|"
  "16b|Check Prod Build|component-prod|B|check-component-release.md|"

  # Phase 7: FBC Prod
  "17|Create FBC Prod|fbc-prod|B|create-fbc-prod-release.md|17-18"
  "18|Apply FBC Prod|fbc-prod|B|apply-fbc-releases.md|17-18"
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

# Helper function: Check component release status on cluster
# Args:
#   $1 - Release name from YAML
#   $2 - Environment type ("stage" or "prod") for error messages
check_component_release_status() {
  local release_name=$1
  local env=$2
  local status
  local reason

  if [ -z "$release_name" ]; then
    return 1
  fi

  status=$(oc get release "$release_name" -n submariner-tenant \
    -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
  reason=$(oc get release "$release_name" -n submariner-tenant \
    -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

  if [ -z "$status" ]; then
    echo "   ⏳ Not applied to cluster"
    echo "   ⮕ Next: Apply $env release"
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

# ============================================================================
# Check Functions (one per workflow step)
# ============================================================================

# Step 1: Release Branch
check_step_1() {
  if [ "$IS_ZSTREAM" = "true" ]; then
    echo "⏭️  N/A (Y-stream only)"
  else
    BRANCH_CHECK=$(git ls-remote --heads https://github.com/submariner-io/submariner-operator refs/heads/release-$MAJOR_MINOR 2>/dev/null | grep -o "refs/heads/release-$MAJOR_MINOR" || true)

    if [ -n "$BRANCH_CHECK" ]; then
      echo "✅ release-$MAJOR_MINOR branch exists"
    else
      echo "❌ release-$MAJOR_MINOR branch not found"
      echo "   ⮕ Next: Create upstream release branches (Step 1)"
    fi
  fi
}

# Step 2: Konflux ReleasePlans
check_step_2() {
  if [ "$IS_ZSTREAM" = "true" ]; then
    echo "⏭️  N/A (Y-stream only)"
  else
    STAGE_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-stage-0-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)
    PROD_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-prod-0-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)

    if [ -n "$STAGE_PLAN" ] && [ -n "$PROD_PLAN" ]; then
      echo "✅ ReleasePlans deployed"
    elif [ -n "$STAGE_PLAN" ] || [ -n "$PROD_PLAN" ]; then
      echo "⚠️  Partial: $([ -n "$STAGE_PLAN" ] && echo "stage" || echo "prod") only"
      echo "   ⮕ Next: Complete downstream configuration (Step 2)"
    else
      echo "❌ ReleasePlans not found"
      echo "   ⮕ Next: Configure downstream release (Step 2)"
    fi
  fi
}

# Step 3: Component Tekton Config
check_step_3() {
  if [ "$IS_ZSTREAM" = "true" ]; then
    echo "⏭️  N/A (Y-stream only)"
  else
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
  fi
}

# Step 3b: Bundle Tekton Config
check_step_3b() {
  if [ "$IS_ZSTREAM" = "true" ]; then
    echo "⏭️  N/A (Y-stream only)"
  else
    # Reuse snapshot from global scope (fetched before step checks)
    if [ -n "$SNAPSHOT" ]; then
      BUNDLE_IN_SNAPSHOT=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
        -o jsonpath="{.spec.components[?(@.name==\"submariner-bundle-0-$MAJOR_MINOR_DASH\")].name}" 2>/dev/null || true)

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
  SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
    | grep "^submariner-0-$MAJOR_MINOR_DASH" | tail -1 | awk '{print $1}' || true)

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
          -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-0-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)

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

  if [ -n "$SNAPSHOT" ]; then
    SNAPSHOT_TIME=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)

    if [ -n "$SNAPSHOT_TIME" ]; then
      SNAPSHOT_EPOCH=$(date -d "$SNAPSHOT_TIME" +%s 2>/dev/null || echo 0)

      # Get bundle CSV last commit time
      BUNDLE_CSV_DATE=$(gh api "repos/submariner-io/submariner-operator/commits?path=bundle/manifests/submariner.clusterserviceversion.yaml&sha=release-$MAJOR_MINOR" \
        --jq '.[0].commit.committer.date' 2>/dev/null || true)

      if [ -n "$BUNDLE_CSV_DATE" ] && [ "$SNAPSHOT_EPOCH" -gt 0 ]; then
        BUNDLE_EPOCH=$(date -d "$BUNDLE_CSV_DATE" +%s 2>/dev/null || echo 0)

        # Bundle should be updated AFTER snapshot
        if [ "$BUNDLE_EPOCH" -gt "$SNAPSHOT_EPOCH" ]; then
          FORMATTED_BUNDLE_DATE=$(date -d "$BUNDLE_CSV_DATE" +'%Y-%m-%d %H:%M' 2>/dev/null || echo "$BUNDLE_CSV_DATE")
          echo "✅ Bundle updated ($FORMATTED_BUNDLE_DATE)"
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
  # Status already displayed in check_step_8_10 via check_component_release_status
  # This step is implicit in the combined 8-10 check
  :
}

# Step 11: FBC Catalog Update
check_step_11() {
  FBC_MISSING=0
  FBC_FAILED=0
  for OCP_VERSION in 16 17 18 19 20 21; do
    FBC_SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
      | grep "^submariner-fbc-4-$OCP_VERSION" | tail -1 | awk '{print $1}' || true)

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

  if [ "$FBC_MISSING" -eq 0 ] && [ "$FBC_FAILED" -eq 0 ]; then
    echo "✅ All 6 FBC snapshots ready (OCP 4.16-4.21)"
  else
    echo "   ⮕ Next: Update FBC catalog (Step 11)"
  fi
}

# Step 12-13: FBC Stage Releases
check_step_12_13() {
  FBC_STAGE_YAML_COUNT=$(find releases/fbc/4-*/stage/ -name "*-$FULL_VERSION_DASH-*" 2>/dev/null | wc -l || echo 0)

  if [ "$FBC_STAGE_YAML_COUNT" -eq 0 ]; then
    echo "❌ No FBC stage YAMLs"
    echo "   ⮕ Next: Create FBC stage releases (Step 12)"
  elif [ "$FBC_STAGE_YAML_COUNT" -lt 6 ]; then
    echo "⚠️  Incomplete: $FBC_STAGE_YAML_COUNT/6 FBC stage YAMLs"
    echo "   ⮕ Next: Create missing FBC stage releases (Step 12)"
  else
    echo "📄 FBC Stage YAMLs: 6/6"
  fi

  # Check cluster status (initialize counters even if no YAMLs, for summary section)
  FBC_NOT_APPLIED=0
  FBC_IN_PROGRESS=0
  FBC_SUCCEEDED=0
  FBC_RELEASE_FAILED=0

  if [ "$FBC_STAGE_YAML_COUNT" -eq 6 ]; then

    for OCP_VERSION in 16 17 18 19 20 21; do
      FBC_RELEASE=$(oc get release -n submariner-tenant --no-headers 2>/dev/null \
        | grep "submariner-fbc-4-$OCP_VERSION-stage.*$FULL_VERSION_DASH" | tail -1 | awk '{print $1}' || true)

      if [ -z "$FBC_RELEASE" ]; then
        FBC_NOT_APPLIED=$((FBC_NOT_APPLIED + 1))
      else
        FBC_STATUS=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
          -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
        FBC_REASON=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
          -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

        if [ "$FBC_STATUS" = "True" ] && [ "$FBC_REASON" = "Succeeded" ]; then
          FBC_SUCCEEDED=$((FBC_SUCCEEDED + 1))
        elif [ "$FBC_REASON" = "Progressing" ]; then
          FBC_IN_PROGRESS=$((FBC_IN_PROGRESS + 1))
        else
          FBC_RELEASE_FAILED=$((FBC_RELEASE_FAILED + 1))
        fi
      fi
    done

    if [ "$FBC_SUCCEEDED" -eq 6 ]; then
      echo "   ✅ All releases succeeded (6/6)"
    elif [ "$FBC_NOT_APPLIED" -gt 0 ]; then
      echo "   ⏳ Not applied: $FBC_NOT_APPLIED/6"
      echo "   ⮕ Next: Apply FBC stage releases (Step 13)"
    elif [ "$FBC_IN_PROGRESS" -gt 0 ]; then
      echo "   🔄 In progress: $FBC_IN_PROGRESS/6"
    elif [ "$FBC_RELEASE_FAILED" -gt 0 ]; then
      echo "   ❌ Failed: $FBC_RELEASE_FAILED/6"
      echo "   ⮕ Next: Debug failures (Step 13b)"
    fi
  fi
}

# Step 13b: Check FBC Stage
check_step_13b() {
  # Status already displayed in check_step_12_13
  # This step is implicit in the combined 12-13 check
  :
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
  # Status already displayed in check_step_15_16 via check_component_release_status
  # This step is implicit in the combined 15-16 check
  :
}

# Step 17-18: FBC Prod Releases
check_step_17_18() {
  FBC_PROD_YAML_COUNT=$(find releases/fbc/4-*/prod/ -name "*-$FULL_VERSION_DASH-*" 2>/dev/null | wc -l || echo 0)

  if [ "$FBC_PROD_YAML_COUNT" -eq 0 ]; then
    echo "❌ No FBC prod YAMLs"
    echo "   ⮕ Next: Create FBC prod releases (Step 17)"
  elif [ "$FBC_PROD_YAML_COUNT" -lt 6 ]; then
    echo "⚠️  Incomplete: $FBC_PROD_YAML_COUNT/6 FBC prod YAMLs"
    echo "   ⮕ Next: Create missing FBC prod releases (Step 17)"
  else
    echo "📄 FBC Prod YAMLs: 6/6"
  fi

  # Check cluster status (initialize counters even if no YAMLs, for summary section)
  FBC_PROD_NOT_APPLIED=0
  FBC_PROD_IN_PROGRESS=0
  FBC_PROD_SUCCEEDED=0
  FBC_PROD_FAILED=0

  if [ "$FBC_PROD_YAML_COUNT" -eq 6 ]; then

    for OCP_VERSION in 16 17 18 19 20 21; do
      FBC_PROD_RELEASE=$(oc get release -n submariner-tenant --no-headers 2>/dev/null \
        | grep "submariner-fbc-4-$OCP_VERSION-prod.*$FULL_VERSION_DASH" | tail -1 | awk '{print $1}' || true)

      if [ -z "$FBC_PROD_RELEASE" ]; then
        FBC_PROD_NOT_APPLIED=$((FBC_PROD_NOT_APPLIED + 1))
      else
        FBC_PROD_STATUS=$(oc get release "$FBC_PROD_RELEASE" -n submariner-tenant \
          -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
        FBC_PROD_REASON=$(oc get release "$FBC_PROD_RELEASE" -n submariner-tenant \
          -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

        if [ "$FBC_PROD_STATUS" = "True" ] && [ "$FBC_PROD_REASON" = "Succeeded" ]; then
          FBC_PROD_SUCCEEDED=$((FBC_PROD_SUCCEEDED + 1))
        elif [ "$FBC_PROD_REASON" = "Progressing" ]; then
          FBC_PROD_IN_PROGRESS=$((FBC_PROD_IN_PROGRESS + 1))
        else
          FBC_PROD_FAILED=$((FBC_PROD_FAILED + 1))
        fi
      fi
    done

    if [ "$FBC_PROD_SUCCEEDED" -eq 6 ]; then
      echo "   ✅ All releases succeeded (6/6)"
      echo "   🎉 Release complete!"
    elif [ "$FBC_PROD_NOT_APPLIED" -gt 0 ]; then
      echo "   ⏳ Not applied: $FBC_PROD_NOT_APPLIED/6"
      echo "   ⮕ Next: Apply FBC prod releases (Step 18)"
    elif [ "$FBC_PROD_IN_PROGRESS" -gt 0 ]; then
      echo "   🔄 In progress: $FBC_PROD_IN_PROGRESS/6"
    elif [ "$FBC_PROD_FAILED" -gt 0 ]; then
      echo "   ❌ Failed: $FBC_PROD_FAILED/6"
      echo "   ⮕ Next: Debug failures (Step 18b)"
    fi
  fi
}

# Step 18b: Check FBC Prod
check_step_18b() {
  # Status already displayed in check_step_17_18
  # This step is implicit in the combined 17-18 check
  :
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

# Check 1: Release Branch (Step 1)
echo "━━━ BRANCH & CONFIGURATION SETUP ━━━"
echo ""
echo "[Step 1] Upstream Release Branch"

if [ "$IS_ZSTREAM" = "true" ]; then
  echo "⏭️  N/A (Y-stream only)"
else
  BRANCH_CHECK=$(git ls-remote --heads https://github.com/submariner-io/submariner-operator refs/heads/release-$MAJOR_MINOR 2>/dev/null | grep -o "refs/heads/release-$MAJOR_MINOR" || true)

  if [ -n "$BRANCH_CHECK" ]; then
    echo "✅ release-$MAJOR_MINOR branch exists"
  else
    echo "❌ release-$MAJOR_MINOR branch not found"
    echo "   ⮕ Next: Create upstream release branches (Step 1)"
  fi
fi
echo ""

# Check 2: Konflux ReleasePlans (Step 2)
echo "[Step 2] Konflux ReleasePlans"

if [ "$IS_ZSTREAM" = "true" ]; then
  echo "⏭️  N/A (Y-stream only)"
else
  STAGE_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-stage-0-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)
  PROD_PLAN=$(oc get releaseplans -n submariner-tenant --no-headers 2>/dev/null | grep -E "submariner-release-plan-prod-0-$MAJOR_MINOR_DASH\s" | awk '{print $1}' || true)

  if [ -n "$STAGE_PLAN" ] && [ -n "$PROD_PLAN" ]; then
    echo "✅ ReleasePlans deployed"
  elif [ -n "$STAGE_PLAN" ] || [ -n "$PROD_PLAN" ]; then
    echo "⚠️  Partial: $([ -n "$STAGE_PLAN" ] && echo "stage" || echo "prod") only"
    echo "   ⮕ Next: Complete downstream configuration (Step 2)"
  else
    echo "❌ ReleasePlans not found"
    echo "   ⮕ Next: Configure downstream release (Step 2)"
  fi
fi
echo ""

# Check 3: Component Tekton Config (Step 3)
echo "[Step 3] Component Tekton Config"

if [ "$IS_ZSTREAM" = "true" ]; then
  echo "⏭️  N/A (Y-stream only)"
else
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
fi
echo ""

# Fetch latest component snapshot once for Steps 3b-5
SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
  | grep "^submariner-0-$MAJOR_MINOR_DASH" | tail -1 | awk '{print $1}' || true)

# Check 3b: Bundle Tekton Config (Step 3b)
echo "[Step 3b] Bundle Tekton Config"

if [ "$IS_ZSTREAM" = "true" ]; then
  echo "⏭️  N/A (Y-stream only)"
else

  if [ -n "$SNAPSHOT" ]; then
    BUNDLE_IN_SNAPSHOT=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant \
      -o jsonpath="{.spec.components[?(@.name==\"submariner-bundle-0-$MAJOR_MINOR_DASH\")].name}" 2>/dev/null || true)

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
fi
echo ""

# Check 4-5: CI/CD & Quality Checks
echo "━━━ CI/CD & QUALITY CHECKS ━━━"
echo ""
echo "[Step 4] Enterprise Contract Validation"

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
echo ""

# Check 5: CVE Scanning
echo "[Step 5] CVE Scanning"

if [ -z "$SNAPSHOT" ]; then
  echo "⏭️  Skipped (no snapshot)"
else
  echo "ℹ️  CVE scanning requires manual review"
  echo "   - Upstream: grype scan on release-$MAJOR_MINOR (7 repos)"
  echo "   - Downstream: Clair reports from snapshot $SNAPSHOT"
  echo "   ⮕ Next: Run CVE scans and triage results (Step 5)"
fi
echo ""

# Check 6: Upstream Tags
echo "━━━ UPSTREAM & BUILD PREPARATION ━━━"
echo ""
echo "[Step 6] Upstream Release"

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
echo ""

# Check 2: Version Labels
echo "[Step 5b] Version Labels"

BRANCH="release-$MAJOR_MINOR"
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
echo ""

# Check 3: Component Snapshots
echo "[Step 7] Component Snapshots"

SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
  | grep "^submariner-0-$MAJOR_MINOR_DASH" | tail -1 | awk '{print $1}' || true)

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
        -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-0-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)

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

# Check 4: Bundle SHAs (Step 7)
echo "[Step 7] Bundle SHAs"

if [ -n "$SNAPSHOT" ]; then
  SNAPSHOT_TIME=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)

  if [ -n "$SNAPSHOT_TIME" ]; then
    SNAPSHOT_EPOCH=$(date -d "$SNAPSHOT_TIME" +%s 2>/dev/null || echo 0)

    # Get bundle CSV last commit time
    BUNDLE_CSV_DATE=$(gh api "repos/submariner-io/submariner-operator/commits?path=bundle/manifests/submariner.clusterserviceversion.yaml&sha=release-$MAJOR_MINOR" \
      --jq '.[0].commit.committer.date' 2>/dev/null || true)

    if [ -n "$BUNDLE_CSV_DATE" ] && [ "$SNAPSHOT_EPOCH" -gt 0 ]; then
      BUNDLE_EPOCH=$(date -d "$BUNDLE_CSV_DATE" +%s 2>/dev/null || echo 0)

      # Bundle should be updated AFTER snapshot
      if [ "$BUNDLE_EPOCH" -gt "$SNAPSHOT_EPOCH" ]; then
        FORMATTED_BUNDLE_DATE=$(date -d "$BUNDLE_CSV_DATE" +'%Y-%m-%d %H:%M' 2>/dev/null || echo "$BUNDLE_CSV_DATE")
        echo "✅ Bundle updated ($FORMATTED_BUNDLE_DATE)"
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
echo ""

# Check 5: Component Stage Release (Steps 8-10)
echo "━━━ STAGE RELEASE ━━━"
echo ""
echo "[Step 8-10] Component Stage Release"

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
echo ""

# Check 6: FBC Catalog Update (Step 11)
echo "[Step 11] FBC Catalog Update"

FBC_MISSING=0
FBC_FAILED=0
for OCP_VERSION in 16 17 18 19 20 21; do
  FBC_SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null \
    | grep "^submariner-fbc-4-$OCP_VERSION" | tail -1 | awk '{print $1}' || true)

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

if [ "$FBC_MISSING" -eq 0 ] && [ "$FBC_FAILED" -eq 0 ]; then
  echo "✅ All 6 FBC snapshots ready (OCP 4.16-4.21)"
else
  echo "   ⮕ Next: Update FBC catalog (Step 11)"
fi
echo ""

# Check 7: FBC Stage Releases (Steps 12-13)
echo "[Step 12-13] FBC Stage Releases"

FBC_STAGE_YAML_COUNT=$(find releases/fbc/4-*/stage/ -name "*-$FULL_VERSION_DASH-*" 2>/dev/null | wc -l || echo 0)

if [ "$FBC_STAGE_YAML_COUNT" -eq 0 ]; then
  echo "❌ No FBC stage YAMLs"
  echo "   ⮕ Next: Create FBC stage releases (Step 12)"
elif [ "$FBC_STAGE_YAML_COUNT" -lt 6 ]; then
  echo "⚠️  Incomplete: $FBC_STAGE_YAML_COUNT/6 FBC stage YAMLs"
  echo "   ⮕ Next: Create missing FBC stage releases (Step 12)"
else
  echo "📄 FBC Stage YAMLs: 6/6"
fi

# Check cluster status (initialize counters even if no YAMLs, for summary section)
FBC_NOT_APPLIED=0
FBC_IN_PROGRESS=0
FBC_SUCCEEDED=0
FBC_RELEASE_FAILED=0

if [ "$FBC_STAGE_YAML_COUNT" -eq 6 ]; then

  for OCP_VERSION in 16 17 18 19 20 21; do
    FBC_RELEASE=$(oc get release -n submariner-tenant --no-headers 2>/dev/null \
      | grep "submariner-fbc-4-$OCP_VERSION-stage.*$FULL_VERSION_DASH" | tail -1 | awk '{print $1}' || true)

    if [ -z "$FBC_RELEASE" ]; then
      FBC_NOT_APPLIED=$((FBC_NOT_APPLIED + 1))
    else
      FBC_STATUS=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
      FBC_REASON=$(oc get release "$FBC_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

      if [ "$FBC_STATUS" = "True" ] && [ "$FBC_REASON" = "Succeeded" ]; then
        FBC_SUCCEEDED=$((FBC_SUCCEEDED + 1))
      elif [ "$FBC_REASON" = "Progressing" ]; then
        FBC_IN_PROGRESS=$((FBC_IN_PROGRESS + 1))
      else
        FBC_RELEASE_FAILED=$((FBC_RELEASE_FAILED + 1))
      fi
    fi
  done

  if [ "$FBC_SUCCEEDED" -eq 6 ]; then
    echo "   ✅ All releases succeeded (6/6)"
  elif [ "$FBC_NOT_APPLIED" -gt 0 ]; then
    echo "   ⏳ Not applied: $FBC_NOT_APPLIED/6"
    echo "   ⮕ Next: Apply FBC stage releases (Step 13)"
  elif [ "$FBC_IN_PROGRESS" -gt 0 ]; then
    echo "   🔄 In progress: $FBC_IN_PROGRESS/6"
  elif [ "$FBC_RELEASE_FAILED" -gt 0 ]; then
    echo "   ❌ Failed: $FBC_RELEASE_FAILED/6"
    echo "   ⮕ Next: Debug failures (Step 13b)"
  fi
fi
echo ""

# Check 8: QE Approval (Step 14)
echo "[Step 14] QE Approval"
echo "⏸️  Manual checkpoint"
echo "   ⮕ Next: Share with QE, wait for approval"
echo ""

# Check 9: Component Prod Release (Steps 15-16)
echo "━━━ PRODUCTION RELEASE ━━━"
echo ""
echo "[Step 15-16] Component Prod Release"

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
echo ""

# Check 10: FBC Prod Releases (Steps 17-18)
echo "[Step 17-18] FBC Prod Releases"

FBC_PROD_YAML_COUNT=$(find releases/fbc/4-*/prod/ -name "*-$FULL_VERSION_DASH-*" 2>/dev/null | wc -l || echo 0)

if [ "$FBC_PROD_YAML_COUNT" -eq 0 ]; then
  echo "❌ No FBC prod YAMLs"
  echo "   ⮕ Next: Create FBC prod releases (Step 17)"
elif [ "$FBC_PROD_YAML_COUNT" -lt 6 ]; then
  echo "⚠️  Incomplete: $FBC_PROD_YAML_COUNT/6 FBC prod YAMLs"
  echo "   ⮕ Next: Create missing FBC prod releases (Step 17)"
else
  echo "📄 FBC Prod YAMLs: 6/6"
fi

# Check cluster status (initialize counters even if no YAMLs, for summary section)
FBC_PROD_NOT_APPLIED=0
FBC_PROD_IN_PROGRESS=0
FBC_PROD_SUCCEEDED=0
FBC_PROD_FAILED=0

if [ "$FBC_PROD_YAML_COUNT" -eq 6 ]; then

  for OCP_VERSION in 16 17 18 19 20 21; do
    FBC_PROD_RELEASE=$(oc get release -n submariner-tenant --no-headers 2>/dev/null \
      | grep "submariner-fbc-4-$OCP_VERSION-prod.*$FULL_VERSION_DASH" | tail -1 | awk '{print $1}' || true)

    if [ -z "$FBC_PROD_RELEASE" ]; then
      FBC_PROD_NOT_APPLIED=$((FBC_PROD_NOT_APPLIED + 1))
    else
      FBC_PROD_STATUS=$(oc get release "$FBC_PROD_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || true)
      FBC_PROD_REASON=$(oc get release "$FBC_PROD_RELEASE" -n submariner-tenant \
        -o jsonpath='{.status.conditions[?(@.type=="Released")].reason}' 2>/dev/null || true)

      if [ "$FBC_PROD_STATUS" = "True" ] && [ "$FBC_PROD_REASON" = "Succeeded" ]; then
        FBC_PROD_SUCCEEDED=$((FBC_PROD_SUCCEEDED + 1))
      elif [ "$FBC_PROD_REASON" = "Progressing" ]; then
        FBC_PROD_IN_PROGRESS=$((FBC_PROD_IN_PROGRESS + 1))
      else
        FBC_PROD_FAILED=$((FBC_PROD_FAILED + 1))
      fi
    fi
  done

  if [ "$FBC_PROD_SUCCEEDED" -eq 6 ]; then
    echo "   ✅ All releases succeeded (6/6)"
    echo "   🎉 Release complete!"
  elif [ "$FBC_PROD_NOT_APPLIED" -gt 0 ]; then
    echo "   ⏳ Not applied: $FBC_PROD_NOT_APPLIED/6"
    echo "   ⮕ Next: Apply FBC prod releases (Step 18)"
  elif [ "$FBC_PROD_IN_PROGRESS" -gt 0 ]; then
    echo "   🔄 In progress: $FBC_PROD_IN_PROGRESS/6"
  elif [ "$FBC_PROD_FAILED" -gt 0 ]; then
    echo "   ❌ Failed: $FBC_PROD_FAILED/6"
    echo "   ⮕ Next: Debug failures (Step 18b)"
  fi
fi
echo ""

# Summary
echo "━━━ SUMMARY ━━━"
echo ""

if [ "$IS_ZSTREAM" = "true" ]; then
  BASE_VERSION=$(echo "$VERSION" | grep -oE '^[0-9]+\.[0-9]+')
  echo "Release Type: Z-stream ($BASE_VERSION → $VERSION)"
else
  echo "Release Type: Y-stream ($VERSION.0)"
fi

# Determine current phase and next steps
# For Y-stream only: check if blocked at early stages (reuse values from Steps 1-3)
if [ "$IS_ZSTREAM" = "false" ]; then
  if [ -z "$BRANCH_CHECK" ]; then
    echo "Current Phase: Branch Setup"
    echo "Blocking: Release branch not created"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 1] Create release-$MAJOR_MINOR branches in all repos"
    exit 0
  fi

  if [ -z "$STAGE_PLAN" ]; then
    echo "Current Phase: Downstream Configuration"
    echo "Blocking: ReleasePlans not configured"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 2] Configure Konflux ReleasePlans"
    exit 0
  fi

  # Reuse MISSING_TEKTON from Step 3 (already set for Y-stream releases)
  if [ "$MISSING_TEKTON" -gt 0 ]; then
    echo "Current Phase: Tekton Configuration"
    echo "Blocking: Component Tekton configs not set up"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 3] Fix Tekton config PRs for components"
    exit 0
  fi
fi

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
      -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-0-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)
    if [ -n "$IMAGE" ]; then
      IMAGE_VERSION=$(skopeo inspect "docker://$IMAGE" 2>/dev/null | jq -r '.Labels.version' 2>/dev/null || true)
    fi
  fi

  if [ -n "$IMAGE_VERSION" ] && [ "$IMAGE_VERSION" != "v$VERSION" ]; then
    echo "Current Phase: Build Preparation"
    echo "Blocking: Waiting for snapshot rebuild"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Wait] Snapshot rebuild in progress"
    echo "2. [Step 7] Update bundle SHAs after rebuild"

  elif [ -z "$STAGE_YAML" ]; then
    echo "Current Phase: Stage Preparation"
    echo "Blocking: Ready for stage release"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 7] Update bundle SHAs with latest snapshot"
    echo "2. [Step 8] Create stage release YAML"

  elif [ -n "$STAGE_YAML" ] && [ "$FBC_STAGE_YAML_COUNT" -eq 0 ]; then
    echo "Current Phase: Stage Release"
    echo "Blocking: Component stage in progress or complete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 11] Update FBC catalog with stage bundle"
    echo "2. [Step 12] Create FBC stage releases (6 OCP versions)"

  elif [ "$FBC_STAGE_YAML_COUNT" -gt 0 ] && [ "$FBC_SUCCEEDED" -lt 6 ]; then
    echo "Current Phase: Stage Release"
    echo "Blocking: FBC stage releases incomplete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 13] Apply/monitor FBC stage releases"
    echo "2. [Step 14] Share with QE for approval"

  elif [ -z "$PROD_YAML" ]; then
    echo "Current Phase: QE Approval"
    echo "Blocking: Awaiting QE approval"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 14] Share stage with QE"
    echo "2. [Step 15] Create prod release after QE approval"

  elif [ -n "$PROD_YAML" ] && [ "$FBC_PROD_YAML_COUNT" -eq 0 ]; then
    echo "Current Phase: Production Release"
    echo "Blocking: Component prod in progress or complete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 17] Create FBC prod releases (6 OCP versions)"
    echo "2. [Step 18] Apply FBC prod releases"

  elif [ "$FBC_PROD_SUCCEEDED" -eq 6 ]; then
    echo "Current Phase: Complete"
    echo "Status: ✅ Release $VERSION fully deployed to production"
    echo ""
    echo "OPTIONAL FOLLOW-UP:"
    echo "1. [Step 19] Share prod URLs with QE"
    echo "2. [Step 20] Update FBC templates with prod bundle URLs"

  else
    echo "Current Phase: Production Release"
    echo "Blocking: FBC prod releases incomplete"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 18] Apply/monitor FBC prod releases"
    echo "2. [Step 19] Share with QE when complete"
  fi
fi
