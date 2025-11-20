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

# 2. Verify bundle SHA (snapshot vs FBC catalog across all 5 OCP versions)
COMP_BUNDLE_SHA=$(oc get snapshot $COMP_SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="submariner-bundle-0-X")].containerImage}' | grep -oP 'sha256:\K[a-f0-9]+')
[ -z "$COMP_BUNDLE_SHA" ] && { echo "✗ ERROR: No bundle SHA in snapshot"; exit 1; }

cd ~/konflux/submariner-operator-fbc
BUNDLE_SHAS=$(grep "^image:" catalog-4-{16,17,18,19,20}/bundles/bundle-v0.X.Y.yaml 2>/dev/null | grep -oP 'sha256:\K[a-f0-9]+' | sort -u)
SHA_COUNT=$(echo "$BUNDLE_SHAS" | grep -c . || echo 0)
[ "$SHA_COUNT" != "1" ] && { echo "✗ ERROR: FBC catalogs have $SHA_COUNT unique SHAs (expected 1 across all 5 versions)"; exit 1; }

if [ "$COMP_BUNDLE_SHA" != "$BUNDLE_SHAS" ]; then
  echo "✗ BUNDLE SHA MISMATCH:"
  echo "  Snapshot:    $COMP_BUNDLE_SHA"
  echo "  FBC catalog: $BUNDLE_SHAS"
  exit 1
fi
echo "✓ Bundle SHA verified across all sources: ${COMP_BUNDLE_SHA:0:12}"

# 3. Get catalog update timestamp for snapshot age verification
CATALOG_UPDATE_TIME=$(git log -1 --format="%aI" catalog-4-20/bundles/bundle-v0.X.Y.yaml)

# 4. Verify component SHAs (7 components × 3 sources: snapshot, operator repo, FBC catalog)
echo "=== Component SHA Verification ==="

# Extract from snapshot
cd ~/konflux/submariner-release-management
declare -A SNAP
for C in submariner-operator-0-X submariner-gateway-0-X submariner-globalnet-0-X submariner-route-agent-0-X lighthouse-agent-0-X lighthouse-coredns-0-X nettest-0-X; do
  SNAP[$C]=$(oc get snapshot $COMP_SNAPSHOT -n submariner-tenant -o jsonpath="{.spec.components[?(@.name==\"$C\")].containerImage}" | grep -oP 'sha256:\K[a-f0-9]+')
done

# Extract from operator repo (GitHub - source of truth)
OP_CSV=$(curl -sf https://raw.githubusercontent.com/submariner-io/submariner-operator/release-0.X/bundle/manifests/submariner.clusterserviceversion.yaml)
[ -z "$OP_CSV" ] && { echo "✗ ERROR: Failed to fetch operator CSV from GitHub"; exit 1; }

# Compare all 7 components across 3 sources
cd ~/konflux/submariner-operator-fbc
MISMATCH=false
for C in submariner-operator submariner-gateway submariner-globalnet submariner-route-agent lighthouse-agent lighthouse-coredns nettest; do
  # Map component name to CSV name (most add "submariner-" prefix, route-agent loses dash)
  case $C in submariner-route-agent) CSV=submariner-routeagent;; lighthouse-*|nettest) CSV=submariner-$C;; *) CSV=$C;; esac

  OP_SHA=$(echo "$OP_CSV" | awk '/relatedImages:/,/selector:/' | grep -B1 "name: $CSV" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')
  FBC_SHA=$(awk '/relatedImages:/,/schema:/' catalog-4-20/bundles/bundle-v0.X.Y.yaml | grep -B1 "name: $CSV" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')
  SNAP_SHA=${SNAP[${C}-0-X]}

  if [ -z "$SNAP_SHA" ] || [ -z "$OP_SHA" ] || [ -z "$FBC_SHA" ]; then
    echo "$C: ✗ SHA extraction failed"
    MISMATCH=true
  elif [ "$SNAP_SHA" != "$OP_SHA" ] || [ "$SNAP_SHA" != "$FBC_SHA" ]; then
    echo "$C: ✗ SHA mismatch (Snap:${SNAP_SHA:0:12} Op:${OP_SHA:0:12} FBC:${FBC_SHA:0:12})"
    MISMATCH=true
  else
    echo "$C: ✓ ${SNAP_SHA:0:12}"
  fi
done

[ "$MISMATCH" = "true" ] && { echo "✗ Component SHA mismatch - check Step 11"; exit 1; }
echo "✓ All 7 components verified across 3 sources"
```

If bundle SHAs don't match, **STOP** and complete Step 11 first. FBC catalog must be updated with correct bundle SHA before proceeding.

Return to release management repo for snapshot verification:
```bash
cd ~/konflux/submariner-release-management
```

## Creating Release YAMLs

Look up recent passing FBC snapshots (built automatically after Step 11):

```bash
# Verify FBC snapshots (built after catalog update) are ready for release
cd ~/konflux/submariner-operator-fbc
CATALOG_UPDATE_TIME=$(git log -1 --format="%aI" catalog-4-20/bundles/bundle-v0.X.Y.yaml)
C_SEC=$(date -d "$CATALOG_UPDATE_TIME" +%s 2>/dev/null)
[ -z "$C_SEC" ] && { echo "✗ ERROR: Invalid catalog timestamp"; exit 1; }

cd ~/konflux/submariner-release-management
echo "=== FBC Snapshot Verification (catalog updated: $CATALOG_UPDATE_TIME) ==="

# Verify snapshot for each OCP version (4-16 through 4-20)
ERRORS=0
for V in 16 17 18 19 20; do
  S=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-$V" | tail -1 | awk '{print $1}')
  [ -z "$S" ] && { echo "4-$V: ✗ No snapshot"; ((ERRORS++)); continue; }

  # Verify snapshot newer than catalog (timezone-safe comparison)
  S_TIME=$(oc get snapshot $S -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}')
  S_SEC=$(date -d "$S_TIME" +%s 2>/dev/null)
  [ -z "$S_SEC" ] || [ "$S_SEC" -lt "$C_SEC" ] && { echo "4-$V: ✗ Snapshot older than catalog"; ((ERRORS++)); continue; }

  # Verify all tests passed
  TESTS=$(oc get snapshot $S -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}')
  [ -z "$TESTS" ] && { echo "4-$V: ✗ No test status"; ((ERRORS++)); continue; }
  echo "$TESTS" | jq empty 2>/dev/null || { echo "4-$V: ✗ Invalid test JSON"; ((ERRORS++)); continue; }
  echo "$TESTS" | jq -e '.[] | select(.status != "TestPassed")' >/dev/null 2>&1 && { echo "4-$V: ✗ Tests failed"; ((ERRORS++)); continue; }

  echo "4-$V: ✓ $S"
done

[ $ERRORS -gt 0 ] && { echo "✗ $ERRORS snapshot(s) failed verification"; exit 1; }
echo "✓ All 5 FBC snapshots ready for release"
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
