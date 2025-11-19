# Create FBC Stage Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after FBC catalog updated with stage bundle (Step 9)

**Prerequisite:** Step 9 (update-fbc-stage.md) must be completed first - catalog must contain new bundle before releasing.

## Process

Create stage release YAMLs for all supported OpenShift versions.

**Repo:** <https://github.com/dfarrell07/submariner-release-management> (this repo)
**Local:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-X/stage/`

**Note:** Unlike component releases, FBCs inherit release notes from ReleasePlan (no CVE tracking needed)

## Background

File-Based Catalogs (FBCs) are organized by OpenShift version rather than Submariner version:

- Each OCP version (4-14, 4-15, 4-16, 4-17, 4-18, 4-19, 4-20) has its own:
  - Application: `submariner-fbc-4-X`
  - ReleasePlans: `submariner-fbc-release-plan-{stage,prod}-4-X`
  - Snapshots: Single component per snapshot (unlike 9 components for regular releases)
- FBC releases do NOT track CVEs (catalogs can't have CVEs)
- Release notes are simple templates inherited from ReleasePlan

## Finding Snapshots

### List Supported OCP Versions

```bash
oc get releaseplans -n submariner-tenant | grep fbc-release-plan-stage | awk '{print $1}' | sort
```

Should show: `submariner-fbc-release-plan-stage-4-14` through `submariner-fbc-release-plan-stage-4-20`

### Find Latest Passing Snapshots

For each OCP version, find recent snapshots:

```bash
# Example for OCP 4-20
oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-20" | tail -5
```

Check test status for a snapshot:

```bash
SNAPSHOT="submariner-fbc-4-20-tbsd9"  # Replace with actual snapshot name
oc get snapshot $SNAPSHOT -n submariner-tenant \
  -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' | jq -r '.[] | "\(.scenario): \(.status)"'
```

Look for snapshots where **both** tests pass:

- `submariner-fbc-standard-4-X`: TestPassed
- `submariner-fbc-operator-4-X`: TestPassed

**Important:** Use snapshots created AFTER Step 9 catalog update (should be within hours, not days).
Older OCP versions (4-14, 4-15) may have no recent snapshots (EOL) - skip them.

## Creating Release YAMLs

### For Each Supported OCP Version

1. **Verify directory exists:** `releases/fbc/4-X/stage/`
2. **Create YAML file:** `submariner-fbc-4-X-stage-YYYYMMDD-01.yaml`
3. **Content:**

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-X-stage-YYYYMMDD-01
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-stage-4-X
  snapshot: submariner-fbc-4-X-xxxxx
```

**Important:**

- Do NOT add `spec.data.releaseNotes` (inherited from ReleasePlan)
- Replace `4-X` with actual OCP version (e.g., `4-20`)
- Replace `YYYYMMDD` with current date (e.g., `20251119`)
- Replace `xxxxx` with actual snapshot ID
- Use `-01` suffix (each OCP version is separate - all use -01 on same day)

### Example: OCP 4-20 Stage Release

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-20-stage-20251119-01
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-stage-4-20
  snapshot: submariner-fbc-4-20-tbsd9
```

## Applying Releases

### Validate and Apply Individual Release

```bash
# Validate
make test-remote FILE=releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml

# Apply
make apply FILE=releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml

# Watch progress
make watch NAME=submariner-fbc-4-20-stage-20251119-01
```

### Strategy

#### Option A: Sequential (Safer)

- Create and apply one OCP version at a time
- Verify success before proceeding to next
- Use if first time or troubleshooting

#### Option B: Batch (Faster)

- Create all YAML files first
- Apply all at once
- Use when confident in process

## Commit Release YAMLs

After successful deployment, commit all FBC stage release YAMLs:

```bash
git add releases/fbc/
git commit -m "Add FBC stage releases for 0.21.2 (OCP 4-16 through 4-20)"
```

## Verification

Before creating releases, verify catalog contains new bundle:

```bash
# Check FBC repo for bundle reference (adjust version)
cd ~/konflux/submariner-operator-fbc
git log --oneline -5
# Should show recent commit adding bundle from Step 8

# Verify snapshot has updated catalog
SNAPSHOT="submariner-fbc-4-20-xxxxx"  # Use actual snapshot
oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[0].containerImage}'
# Compare timestamp with Step 9 catalog update
```

## Done When

- Release YAMLs created for all active OCP versions with recent snapshots (currently: 4-16 through 4-20)
- All releases applied successfully to cluster
- All releases tracked in git
- Verification:

```bash
# Check all FBC stage releases exist in cluster
oc get releases -n submariner-tenant | grep "fbc.*stage" | sort

# Check committed YAMLs
ls -1 releases/fbc/*/stage/*.yaml

# Expected output: One YAML per active OCP version (5 files for 4-16 through 4-20)
```
