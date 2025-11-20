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

**Placeholders to replace:**
- `0.X` = Y-stream version with dot (e.g., `0.21` for all 0.21.x releases)
- `0.X.Y` = Full version with dots (e.g., `0.21.2`)
- `0-X` = Y-stream version with dash (e.g., `0-21` for component names)
- `0-X-Y` = Full version with dashes (e.g., `0-21-2` for YAML names)

## Creating Release YAMLs

Find recent passing FBC snapshots (built automatically after Step 11):

```bash
# Verify FBC snapshots (built after catalog update) are ready for release
CATALOG_UPDATE_TIME=$(curl -sf "https://api.github.com/repos/stolostron/submariner-operator-fbc/commits?path=catalog-4-20/bundles/bundle-v0.X.Y.yaml&per_page=1" | jq -r '.[0].commit.committer.date')
C_SEC=$(date -d "$CATALOG_UPDATE_TIME" +%s 2>/dev/null)
[ -z "$C_SEC" ] && { echo "✗ ERROR: Failed to get catalog timestamp from GitHub"; exit 1; }
echo "=== FBC Snapshot Verification (catalog updated: $CATALOG_UPDATE_TIME) ==="

# Verify snapshot for each OCP version (4-16 through 4-20)
FAILED=0
for VERSION in 16 17 18 19 20; do
  SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-$VERSION" | tail -1 | awk '{print $1}')
  [ -z "$SNAPSHOT" ] && { echo "4-$VERSION: ✗ No snapshot found"; ((FAILED++)); continue; }

  # Verify snapshot newer than catalog (timezone-safe comparison)
  SNAP_SEC=$(date -d "$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}')" +%s 2>/dev/null)
  [ -z "$SNAP_SEC" ] || [ "$SNAP_SEC" -lt "$C_SEC" ] && { echo "4-$VERSION: ✗ Snapshot older than catalog"; ((FAILED++)); continue; }

  # Verify all tests passed
  TESTS=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}')
  [ -z "$TESTS" ] && { echo "4-$VERSION: ✗ No test status"; ((FAILED++)); continue; }
  echo "$TESTS" | jq empty 2>/dev/null || { echo "4-$VERSION: ✗ Invalid test JSON"; ((FAILED++)); continue; }
  echo "$TESTS" | jq -e '.[] | select(.status != "TestPassed")' >/dev/null 2>&1 && { echo "4-$VERSION: ✗ Tests failed"; ((FAILED++)); continue; }

  echo "4-$VERSION: ✓ $SNAPSHOT"
done

[ $FAILED -gt 0 ] && { echo "✗ $FAILED snapshot(s) failed verification"; exit 1; }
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

## Bundle SHA Verification

**Verifies:** Bundle SHA + component SHAs (7 components × 3 sources: operator repo, registry bundle, all 5 FBC catalogs). Ensures full chain: operator repo → bundle in registry (Step 8) → FBC catalogs (Step 11).

```bash
# 1. Verify all 5 OCP catalogs have the same bundle SHA (catalog consistency check)
echo "=== Verifying bundle SHA across all 5 OCP catalogs ==="
BUNDLE_SHAS=$(for VERSION in 16 17 18 19 20; do
  curl -sf "https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-$VERSION/bundles/bundle-v0.X.Y.yaml" | grep "^image:" | head -1 | grep -oP 'sha256:\K[a-f0-9]+'
done | sort -u)
SHA_COUNT=$(echo "$BUNDLE_SHAS" | grep -c . || echo 0)
[ "$SHA_COUNT" != "1" ] && { echo "✗ ERROR: FBC catalogs have $SHA_COUNT unique bundle SHAs (expected 1 across all 5 OCP versions)"; exit 1; }
echo "✓ Bundle SHA consistent across all 5 catalogs: ${BUNDLE_SHAS:0:12}"

# 2. Fetch sources for component SHA verification
OP_CSV=$(curl -sf https://raw.githubusercontent.com/submariner-io/submariner-operator/release-0.X/bundle/manifests/submariner.clusterserviceversion.yaml)
[ -z "$OP_CSV" ] && { echo "✗ ERROR: Failed to fetch operator CSV from GitHub"; exit 1; }

FBC_BUNDLE=$(curl -sf https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-20/bundles/bundle-v0.X.Y.yaml)
[ -z "$FBC_BUNDLE" ] && { echo "✗ ERROR: Failed to fetch FBC bundle from GitHub"; exit 1; }

# Extract bundle image and fetch from registry
BUNDLE_IMAGE=$(echo "$FBC_BUNDLE" | grep "^image:" | head -1 | awk '{print $2}')
[ -z "$BUNDLE_IMAGE" ] && { echo "✗ ERROR: Failed to extract bundle image from FBC catalog"; exit 1; }

# Pull bundle from registry and extract CSV (requires skopeo)
BUNDLE_DIR=$(mktemp -d)
trap "rm -rf $BUNDLE_DIR" EXIT
skopeo copy docker://$BUNDLE_IMAGE dir:$BUNDLE_DIR >/dev/null 2>&1 || {
  echo "✗ ERROR: Failed to pull bundle from registry ($BUNDLE_IMAGE)";
  rm -rf $BUNDLE_DIR; exit 1;
}

# Extract CSV from bundle layers (CSV is in manifests/ directory)
REG_CSV=""
for layer in $BUNDLE_DIR/*.tar; do
  [ -f "$layer" ] || continue
  REG_CSV=$(tar -xf "$layer" -O manifests/submariner.clusterserviceversion.yaml 2>/dev/null) && break
done
[ -z "$REG_CSV" ] && { echo "✗ ERROR: Failed to extract CSV from bundle"; rm -rf $BUNDLE_DIR; exit 1; }

# 3. Verify component SHAs (7 components × 3 sources: operator repo, registry bundle, FBC catalog)
echo "=== Verifying component SHAs across 3 sources ==="
MISMATCH=0
for COMP in submariner-operator submariner-gateway submariner-globalnet submariner-route-agent lighthouse-agent lighthouse-coredns nettest; do
  case $COMP in submariner-route-agent) CSV=submariner-routeagent;; lighthouse-*|nettest) CSV=submariner-$COMP;; *) CSV=$COMP;; esac

  OP_SHA=$(echo "$OP_CSV" | awk '/relatedImages:/,/selector:/' | grep -B1 "name: $CSV" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')
  REG_SHA=$(echo "$REG_CSV" | awk '/relatedImages:/,/selector:/' | grep -B1 "name: $CSV" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')
  FBC_SHA=$(echo "$FBC_BUNDLE" | awk '/relatedImages:/,/schema:/' | grep -B1 "name: $CSV" | grep "image:" | grep -oP 'sha256:\K[a-f0-9]+')

  [ -z "$OP_SHA" ] || [ -z "$REG_SHA" ] || [ -z "$FBC_SHA" ] && {
    echo "$COMP: ✗ SHA extraction failed (Op:${OP_SHA:+OK} Reg:${REG_SHA:+OK} FBC:${FBC_SHA:+OK})"
    ((MISMATCH++)); continue
  }

  if [ "$OP_SHA" != "$REG_SHA" ] || [ "$OP_SHA" != "$FBC_SHA" ]; then
    echo "$COMP: ✗ SHA mismatch"
    echo "  Operator repo: ${OP_SHA:0:12}"
    echo "  Registry bundle: ${REG_SHA:0:12}"
    echo "  FBC catalog: ${FBC_SHA:0:12}"
    ((MISMATCH++))
    continue
  fi

  echo "$COMP: ✓ ${OP_SHA:0:12}"
done

rm -rf $BUNDLE_DIR
[ $MISMATCH -gt 0 ] && { echo "✗ $MISMATCH component(s) failed"; exit 1; }
echo "✓ All 7 components verified across 3 sources"
```

If SHAs don't match, **STOP** - Step 8 or Step 11 incomplete/incorrect.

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
