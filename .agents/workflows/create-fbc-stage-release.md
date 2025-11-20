# Create FBC Stage Releases

**When:** After FBC catalog updated (Step 11) and FBC snapshots rebuilt

**Prerequisites:**
- Step 10: Component stage release completed (bundle now in registry.redhat.io)
- Step 11: FBC catalog updated with bundle SHA from registry.redhat.io
- FBC snapshots rebuilt (automatic after catalog update, takes ~15-30 min)

## Process

Create Release CRs for each OCP version using FBC snapshots built after Step 11.

**Repo:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-XX/stage/`

**Note:** FBC releases omit `spec.data.releaseNotes` (inherited from ReleasePlan).

## Bundle SHA Verification

**CRITICAL:** FBC catalog must reference same bundle as component release.

**Placeholders to replace:**
- `0.X` = Y-stream version with dot (e.g., `0.21` for all 0.21.x releases)
- `0.X.Y` = Full version with dots (e.g., `0.21.2`)
- `0-X` = Y-stream version with dash (e.g., `0-21` for component names)
- `0-X-Y` = Full version with dashes (e.g., `0-21-2` for YAML names)

```bash
# 1. Get component snapshot name from Step 8 stage YAML
COMP_SNAPSHOT=$(grep "snapshot:" releases/0.X/stage/submariner-0-X-Y-stage-*.yaml 2>/dev/null | awk '{print $2}')
# Example: releases/0.21/stage/submariner-0-21-2-stage-*.yaml

if [ -z "$COMP_SNAPSHOT" ]; then
  echo "✗ ERROR: Failed to find component snapshot in Step 8 stage YAML"
  echo "Check that releases/0.X/stage/submariner-0-X-Y-stage-*.yaml exists"
  exit 1
fi

# Validate we got exactly one snapshot (not multiple)
SNAPSHOT_COUNT=$(echo "$COMP_SNAPSHOT" | wc -l)
if [ "$SNAPSHOT_COUNT" != "1" ]; then
  echo "✗ ERROR: Found multiple snapshots in Step 8 stage YAMLs"
  echo "Expected exactly 1, found $SNAPSHOT_COUNT:"
  echo "$COMP_SNAPSHOT"
  exit 1
fi

echo "Component snapshot: $COMP_SNAPSHOT"

# 2. Extract bundle SHA from component snapshot
COMP_BUNDLE_SHA=$(oc get snapshot $COMP_SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="submariner-bundle-0-X")].containerImage}' 2>/dev/null | grep -oP 'sha256:\K[a-f0-9]+')
# Example: submariner-bundle-0-21

if [ -z "$COMP_BUNDLE_SHA" ]; then
  echo "✗ ERROR: Failed to extract bundle SHA from snapshot $COMP_SNAPSHOT"
  echo "Check that snapshot exists and has component submariner-bundle-0-X"
  exit 1
fi
echo "Component bundle SHA: $COMP_BUNDLE_SHA"

# 3. Check FBC catalog bundle SHA across ALL OCP versions (requires FBC repo: ~/konflux/submariner-operator-fbc)
cd ~/konflux/submariner-operator-fbc
# Verify all 5 OCP catalogs have the bundle file
CATALOG_LINES=$(grep "^image:" catalog-4-{16,17,18,19,20}/bundles/bundle-v0.X.Y.yaml 2>/dev/null | head -5)
# Example: catalog-4-20/bundles/bundle-v0.21.2.yaml
if [ -n "$CATALOG_LINES" ]; then
  CATALOG_COUNT=$(echo "$CATALOG_LINES" | wc -l)
else
  CATALOG_COUNT=0
fi
if [ "$CATALOG_COUNT" != "5" ]; then
  echo "✗ ERROR: Expected 5 catalogs with bundle, found $CATALOG_COUNT"
  echo "Missing catalogs - Step 11 may be incomplete"
  exit 1
fi

# Verify all catalogs have same bundle SHA
UNIQUE_SHAS=$(echo "$CATALOG_LINES" | grep -oP 'sha256:[a-f0-9]+' | sort -u | wc -l)
if [ "$UNIQUE_SHAS" != "1" ]; then
  echo "✗ ERROR: Catalogs have different bundle SHAs"
  echo "$CATALOG_LINES"
  exit 1
fi
FBC_CATALOG_SHA=$(grep "^image:" catalog-4-20/bundles/bundle-v0.X.Y.yaml 2>/dev/null | head -1 | grep -oP 'sha256:\K[a-f0-9]+')

if [ -z "$FBC_CATALOG_SHA" ]; then
  echo "✗ ERROR: Failed to extract bundle SHA from FBC catalog"
  echo "Check that catalog-4-20/bundles/bundle-v0.X.Y.yaml exists"
  exit 1
fi
echo "FBC catalog SHA (all 5 versions): $FBC_CATALOG_SHA"

# 4. Verify component and catalog SHAs match
if [ "$COMP_BUNDLE_SHA" = "$FBC_CATALOG_SHA" ]; then
  echo "✓ Bundle SHAs match - FBC catalog is correct"
else
  echo "✗ MISMATCH - FBC catalog needs update (Step 11)"
  echo "  Component: $COMP_BUNDLE_SHA"
  echo "  FBC catalog: $FBC_CATALOG_SHA"
  exit 1
fi

# 5. Get catalog update timestamp for later comparison
CATALOG_UPDATE_TIME=$(git log -1 --format="%aI" catalog-4-20/bundles/bundle-v0.X.Y.yaml)
echo "Catalog updated: $CATALOG_UPDATE_TIME"

# 6. Verify component SHAs match across all three sources
echo ""
echo "=== Verifying Component SHAs Across Sources ==="

# Extract component SHAs from snapshot
cd ~/konflux/submariner-release-management
declare -A SNAPSHOT_SHAS
for COMP in submariner-operator-0-X submariner-gateway-0-X submariner-globalnet-0-X submariner-route-agent-0-X lighthouse-agent-0-X lighthouse-coredns-0-X nettest-0-X; do
  # Example: submariner-operator-0-21, submariner-gateway-0-21, etc.
  IMG=$(oc get snapshot $COMP_SNAPSHOT -n submariner-tenant -o jsonpath="{.spec.components[?(@.name==\"${COMP}\")].containerImage}")
  SHA=$(echo "$IMG" | grep -oP 'sha256:\K[a-f0-9]+')
  SNAPSHOT_SHAS[$COMP]=$SHA
  echo "Snapshot ${COMP}: ${SHA:0:12}..."
done

# Extract component SHAs from operator repo source (GitHub)
cd ~/konflux/submariner-release-management
echo ""
echo "Fetching operator repo CSV from GitHub..."
OPERATOR_CSV=$(curl -sf https://raw.githubusercontent.com/submariner-io/submariner-operator/release-0.X/bundle/manifests/submariner.clusterserviceversion.yaml)
# Example: release-0.21 (Y-stream branch, not patch version)

if [ $? -ne 0 ] || [ -z "$OPERATOR_CSV" ]; then
  echo "✗ ERROR: Failed to fetch operator repo CSV from GitHub"
  echo "Check that release-0.X branch exists in submariner-operator repo"
  exit 1
fi

# Extract component SHAs from FBC catalog bundle
cd ~/konflux/submariner-operator-fbc
FBC_BUNDLE_YAML="catalog-4-20/bundles/bundle-v0.X.Y.yaml"

# Compare SHAs for each component
echo ""
COMPONENT_MISMATCH=false
for COMP in submariner-operator submariner-gateway submariner-globalnet submariner-route-agent lighthouse-agent lighthouse-coredns nettest; do
  SNAP_SHA=${SNAPSHOT_SHAS[${COMP}-0-X]}

  # Get SHA from operator repo (map component names to CSV names)
  case $COMP in
    submariner-operator) CSV_NAME="submariner-operator" ;;
    submariner-gateway) CSV_NAME="submariner-gateway" ;;
    submariner-globalnet) CSV_NAME="submariner-globalnet" ;;
    submariner-route-agent) CSV_NAME="submariner-routeagent" ;;
    lighthouse-agent) CSV_NAME="submariner-lighthouse-agent" ;;
    lighthouse-coredns) CSV_NAME="submariner-lighthouse-coredns" ;;
    nettest) CSV_NAME="submariner-nettest" ;;
  esac

  OPERATOR_SHA=$(echo "$OPERATOR_CSV" | awk '/relatedImages:/,/selector:/' | grep -B 1 "name: ${CSV_NAME}" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')
  FBC_SHA=$(awk '/relatedImages:/,/schema:/' "$FBC_BUNDLE_YAML" | grep -B 1 "name: ${CSV_NAME}" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')

  # Check if SHAs were extracted successfully
  if [ -z "$SNAP_SHA" ]; then
    echo "${COMP}: ✗ ERROR: Failed to extract SHA from snapshot"
    COMPONENT_MISMATCH=true
    continue
  elif [ -z "$OPERATOR_SHA" ]; then
    echo "${COMP}: ✗ ERROR: Failed to extract SHA from operator repo CSV"
    COMPONENT_MISMATCH=true
    continue
  elif [ -z "$FBC_SHA" ]; then
    echo "${COMP}: ✗ ERROR: Failed to extract SHA from FBC catalog"
    COMPONENT_MISMATCH=true
    continue
  fi

  echo -n "${COMP}: "

  if [ "$SNAP_SHA" != "$OPERATOR_SHA" ]; then
    echo "✗ Snapshot≠Operator (Snapshot:${SNAP_SHA:0:12} Operator:${OPERATOR_SHA:0:12})"
    COMPONENT_MISMATCH=true
  elif [ "$SNAP_SHA" != "$FBC_SHA" ]; then
    echo "✗ FBC catalog outdated (Snapshot:${SNAP_SHA:0:12} FBC:${FBC_SHA:0:12})"
    COMPONENT_MISMATCH=true
  else
    echo "✓ ${SNAP_SHA:0:12}"
  fi
done

if [ "$COMPONENT_MISMATCH" = "true" ]; then
  echo ""
  echo "✗ COMPONENT SHA MISMATCH DETECTED"
  echo "FBC catalog has wrong component SHAs - Step 11 must be completed/fixed"
  exit 1
fi

echo ""
echo "✓ All 7 component SHAs verified across 3 sources"
```

If bundle SHAs don't match, **STOP** and complete Step 11 first. FBC catalog must be updated with correct bundle SHA before proceeding.

Return to release management repo for snapshot verification:
```bash
cd ~/konflux/submariner-release-management
```

## Creating Release YAMLs

Look up recent passing FBC snapshots (built automatically after Step 11):

```bash
# Get catalog update timestamp for snapshot age comparison
cd ~/konflux/submariner-operator-fbc
CATALOG_UPDATE_TIME=$(git log -1 --format="%aI" catalog-4-20/bundles/bundle-v0.X.Y.yaml 2>/dev/null)

if [ -z "$CATALOG_UPDATE_TIME" ]; then
  echo "✗ ERROR: Failed to get catalog update timestamp"
  echo "Check that catalog-4-20/bundles/bundle-v0.X.Y.yaml exists in git history"
  exit 1
fi

echo "Catalog updated: $CATALOG_UPDATE_TIME"
cd ~/konflux/submariner-release-management

# Find recent FBC snapshots (within last ~5 days)
oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc" | tail -10

# For each OCP version (4-16, 4-17, 4-18, 4-19, 4-20), verify most recent snapshot:
SNAPSHOTS_OK=true
for VERSION in 16 17 18 19 20; do
  echo "=== OCP 4-${VERSION} ==="
  SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-${VERSION}" | tail -1 | awk '{print $1}')

  if [ -z "$SNAPSHOT" ]; then
    echo "✗ ERROR: No snapshot found for 4-${VERSION}"
    SNAPSHOTS_OK=false
    continue
  fi

  echo "Snapshot: $SNAPSHOT"

  # Check creation time vs catalog update (both in ISO 8601 format)
  SNAPSHOT_TIME=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)

  if [ -z "$SNAPSHOT_TIME" ]; then
    echo "✗ ERROR: Failed to get snapshot creation timestamp"
    SNAPSHOTS_OK=false
  else
    echo "Snapshot created: $SNAPSHOT_TIME"
    echo "Catalog updated:  $CATALOG_UPDATE_TIME"

    # Convert to seconds since epoch for proper comparison (handles timezones correctly)
    SNAPSHOT_SEC=$(date -d "$SNAPSHOT_TIME" +%s 2>/dev/null)
    CATALOG_SEC=$(date -d "$CATALOG_UPDATE_TIME" +%s 2>/dev/null)

    if [ -z "$SNAPSHOT_SEC" ] || [ -z "$CATALOG_SEC" ]; then
      echo "✗ ERROR: Failed to parse timestamps"
      SNAPSHOTS_OK=false
    elif [ "$SNAPSHOT_SEC" -lt "$CATALOG_SEC" ]; then
      echo "✗ ERROR: Snapshot older than catalog update"
      SNAPSHOTS_OK=false
    else
      echo "✓ Snapshot is newer than catalog"
    fi
  fi

  # Verify all tests passed
  TEST_STATUS=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}')

  if [ -z "$TEST_STATUS" ]; then
    echo "✗ ERROR: No test status found"
    SNAPSHOTS_OK=false
  else
    # Validate JSON and check for failed tests
    FAILED_TESTS=$(echo "$TEST_STATUS" | jq -r '.[] | select(.status != "TestPassed") | .scenario' 2>/dev/null)
    JQ_EXIT=$?

    if [ $JQ_EXIT -ne 0 ]; then
      echo "✗ ERROR: Invalid test status JSON"
      SNAPSHOTS_OK=false
    elif [ -n "$FAILED_TESTS" ]; then
      echo "✗ ERROR: Tests failed:"
      echo "$TEST_STATUS" | jq -r '.[] | "\(.scenario): \(.status)"'
      SNAPSHOTS_OK=false
    else
      echo "✓ All tests passed"
    fi
  fi

  echo ""
done

if [ "$SNAPSHOTS_OK" != "true" ]; then
  echo "✗ ERRORS FOUND - resolve issues above before proceeding"
  echo "If snapshots are old, wait ~15-30 min for new snapshots to build after catalog merge"
  exit 1
fi

echo "✓ All FBC snapshots verified and ready for release"
```

Agent creates YAML for each OCP version (4-16 through 4-20) with passing snapshot:

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-XX-stage-YYYYMMDD-01
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-stage-4-XX
  snapshot: submariner-fbc-4-XX-xxxxx  # From snapshot verification above
```

Replace `4-XX` with OCP version (4-16, 4-17, 4-18, 4-19, 4-20), `YYYYMMDD` with today's date,
`xxxxx` with verified snapshot name for that version (from verification output above).

Save to: `releases/fbc/4-XX/stage/submariner-fbc-4-XX-stage-YYYYMMDD-01.yaml`

## Commit

```bash
git add releases/fbc/
git commit -s -m "Add FBC stage releases"
```

User reviews commit, then pushes.

## Done When

FBC stage YAMLs created, committed, and pushed. Ready for Step 13 to apply to cluster.

```bash
# Verify files pushed to remote (expect: 4-16 through 4-20)
git ls-tree -r --name-only origin/main releases/fbc/*/stage/*.yaml
```
