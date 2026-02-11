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

# Header
echo "=== Submariner $VERSION Release Status ==="
echo ""

# Check 1: Upstream Tags
echo "━━━ UPSTREAM & BUILD PREPARATION ━━━"
echo ""
echo "[Step 6] Upstream Release"

TAG_EXISTS=$(gh api repos/submariner-io/submariner-operator/tags \
  --jq ".[] | select(.name == \"v$VERSION\") | .name" 2>/dev/null || true)

if [ -n "$TAG_EXISTS" ]; then
  # Get tag object URL, fetch tag details, extract date
  TAG_DATE=$(gh api repos/submariner-io/submariner-operator/git/refs/tags/v$VERSION \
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
declare -a INCORRECT

check_version_label() {
  local repo=$1
  local file=$2
  local label_name=$3
  local expected=$4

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
if [ $WRONG_COUNT -eq 0 ]; then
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
  SNAPSHOT_AGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
  if [ -n "$SNAPSHOT_AGE" ]; then
    FORMATTED_AGE=$(date -d "$SNAPSHOT_AGE" +'%Y-%m-%d %H:%M' 2>/dev/null || echo "$SNAPSHOT_AGE")
    echo "📸 Latest: $SNAPSHOT ($FORMATTED_AGE)"
  else
    echo "📸 Latest: $SNAPSHOT"
  fi

  TEST_STATUS=$(oc get snapshot $SNAPSHOT -n submariner-tenant \
    -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

  if [ -n "$TEST_STATUS" ]; then
    ALL_PASSED=$(echo "$TEST_STATUS" | jq -r '.[] | select(.status == "TestPassed") | .status' 2>/dev/null | wc -l || echo 0)
    TOTAL_TESTS=$(echo "$TEST_STATUS" | jq '. | length' 2>/dev/null || echo 0)

    if [ "$ALL_PASSED" -eq "$TOTAL_TESTS" ] && [ "$TOTAL_TESTS" -gt 0 ] 2>/dev/null; then
      echo "   ✅ All tests passed ($ALL_PASSED/$TOTAL_TESTS)"

      IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant \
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

# Summary
echo "━━━ SUMMARY ━━━"
echo ""

if echo "$VERSION" | grep -qE '\.[0-9]+$'; then
  BASE_VERSION=$(echo "$VERSION" | grep -oE '^[0-9]+\.[0-9]+')
  echo "Release Type: Z-stream ($BASE_VERSION → $VERSION)"
else
  echo "Release Type: Y-stream ($VERSION.0)"
fi

if [ -z "$TAG_EXISTS" ]; then
  echo "Current Phase: Upstream Release"
  echo "Blocking: Upstream tag not created"
  echo ""
  echo "NEXT STEPS:"
  echo "1. [Step 6] Create upstream release (cut tag v$VERSION)"
elif [ $WRONG_COUNT -gt 0 ]; then
  echo "Current Phase: Build Preparation"
  echo "Blocking: Version labels not updated"
  echo ""
  echo "NEXT STEPS:"
  echo "1. [Step 5b] Update $WRONG_COUNT Dockerfile version labels"
  echo "2. [Wait] Snapshot rebuild (~15-30 min after PRs merge)"
  echo "3. [Step 7] Update bundle SHAs"
elif [ -n "$SNAPSHOT" ]; then
  # Reuse IMAGE_VERSION from test verification (line 147) if available, otherwise fetch
  if [ "${IMAGE_VERSION_FETCHED:-false}" != "true" ]; then
    IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant \
      -o jsonpath="{.spec.components[?(@.name==\"lighthouse-agent-0-$MAJOR_MINOR_DASH\")].containerImage}" 2>/dev/null || true)
    if [ -n "$IMAGE" ]; then
      IMAGE_VERSION=$(skopeo inspect "docker://$IMAGE" 2>/dev/null | jq -r '.Labels.version' 2>/dev/null || true)
    fi
  fi

  if [ "$IMAGE_VERSION" != "v$VERSION" ]; then
    echo "Current Phase: Build Preparation"
    echo "Blocking: Waiting for snapshot rebuild"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Wait] Snapshot rebuild in progress"
    echo "2. [Step 7] Update bundle SHAs after rebuild"
  else
    echo "Current Phase: Bundle Update"
    echo "Blocking: Ready for bundle SHA update"
    echo ""
    echo "NEXT STEPS:"
    echo "1. [Step 7] Update bundle SHAs with latest snapshot"
    echo "2. [Step 8] Create stage release YAML"
  fi
else
  echo "Current Phase: Build Preparation"
  echo "Blocking: No snapshots found"
  echo ""
  echo "NEXT STEPS:"
  echo "1. [Check] Verify builds are running"
  echo "2. [Wait] Wait for first snapshot (~15-30 min)"
fi
