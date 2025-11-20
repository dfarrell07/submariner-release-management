# Update FBC Catalog with Prod Bundle

**When:** After component prod release completes (Step 16)

## Process

Update catalog template to use prod bundle URL from registry.redhat.io instead of stage URL from quay.io.

**Key concept:** Prod uses same snapshot/SHA as stage, but bundle is mirrored to public registry.redhat.io URL.

**Repo:** `~/konflux/submariner-operator-fbc`

## 1. Verify Prod Bundle Available

```bash
# Get bundle SHA from component prod release YAML
SNAPSHOT=$(awk '/snapshot:/ {print $2}' ~/konflux/submariner-release-management/releases/0.X/prod/submariner-0-X-Y-prod-*.yaml)
BUNDLE_IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant \
  -o jsonpath='{.spec.components[?(@.name=="submariner-bundle-0-X")].containerImage}')

echo "Bundle image: $BUNDLE_IMAGE"

# Extract SHA (hex part only, without sha256: prefix)
BUNDLE_SHA=$(echo "$BUNDLE_IMAGE" | grep -oP 'sha256:\K[a-f0-9]+')
echo "Bundle SHA: $BUNDLE_SHA"

# Verify bundle exists in registry.redhat.io
skopeo inspect docker://registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:$BUNDLE_SHA | head -5
```

Expected: Bundle accessible at registry.redhat.io with same SHA as stage.

## 2. Update Catalog Template

**URL pattern change:**
- **Stage:** `quay.io/redhat-user-workloads/submariner-tenant/submariner-bundle-0-X@sha256:...`
- **Prod:** `registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:...`

Update catalog-template.yaml:

```bash
cd ~/konflux/submariner-operator-fbc

# Replace stage URL with prod URL (keeping same SHA hex)
sed -i "s|quay.io/redhat-user-workloads/submariner-tenant/submariner-bundle-0-X@sha256:${BUNDLE_SHA}|registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:${BUNDLE_SHA}|" catalog-template.yaml

# Verify change
git diff catalog-template.yaml
```

Expected diff: Only URL change (registry domain), SHA unchanged.

## 3. Build, Validate, Create PR

```bash
# Build and validate all OCP version catalogs (~2-5 min)
make build-catalogs validate-catalogs

# Verify expected changes (7 bundle files + template = 8 files)
# Note: May also show .github/workflows/markdownlint.yml (unrelated formatting change)
git status --short

# Create branch and commit
git checkout -b X.Y-prod
git add catalog-template.yaml catalog-4-*/
git commit -s -m "Update catalog with bundle v0.X.Y prod" -m "Snapshot: submariner-0-X-xxxxx

Bundle now uses registry.redhat.io (prod) instead of quay.io (stage)."
```

User pushes and creates PR:

```bash
git push origin X.Y-prod
gh pr create --title "Update catalog with bundle v0.X.Y prod" \
  --body "Snapshot: submariner-0-X-xxxxx

Bundle now uses registry.redhat.io (prod) instead of quay.io (stage)."
```

## 4. Verify CI and Merge

```bash
# Wait for CI (~5-15 min)
gh pr checks

# Merge when passing
gh pr merge --squash
```

## 5. Wait for New FBC Snapshots

After merge, Konflux builds new FBC snapshots with prod bundle URL (~15-30 min).

Monitor snapshot creation:

```bash
# Check for new snapshots after merge time
for VERSION in 16 17 18 19 20; do
  SNAPSHOT=$(oc get snapshots -n submariner-tenant \
    --sort-by=.metadata.creationTimestamp \
    | grep "^submariner-fbc-4-$VERSION" | tail -1 | awk '{print $1}')
  echo "4-$VERSION: $SNAPSHOT"
done
```

Verify all tests pass:

```bash
# For each version
SNAPSHOT="submariner-fbc-4-XX-xxxxx"
oc get snapshot $SNAPSHOT -n submariner-tenant \
  -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' \
  | jq -r '.[] | "\(.scenario): \(.status)"'
# All should show: TestPassed
```

Record snapshot names - needed for Step 18 (FBC prod releases).

## Done When

- Catalog template uses registry.redhat.io URL (not quay.io)
- PR merged
- New FBC snapshots created for all OCP versions (4-16 through 4-20)
- All snapshots show TestPassed
- Snapshot names recorded for FBC prod release YAMLs
