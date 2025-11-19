# Create FBC Prod Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after QE approval of FBC stage releases

**Prerequisite:** QE must approve stage releases (Step 11). Prod uses same catalog/snapshots as stage.

## Process

Deploy tested FBC catalogs to production for all supported OpenShift versions.

**Repo:** <https://github.com/dfarrell07/submariner-release-management> (this repo)
**Local:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-X/prod/`

**Note:** Prod releases use the same snapshots as stage (QE-verified)

## Background

Production FBC releases:

- Copy stage release configuration (same snapshot, different ReleasePlan)
- Deploy tested catalogs to customer-facing registries
- One prod release per OCP version (4-16 through 4-20)
- No changes to content - only deployment target changes

## Workflow

### For Each Supported OCP Version

1. **Read verified stage YAML**
   - Located in `releases/fbc/4-X/stage/submariner-fbc-4-X-stage-*.yaml`

2. **Create prod YAML by copying stage**
   - Change `metadata.name` (stage → prod, update date if needed)
   - Change `spec.releasePlan` (stage-4-X → prod-4-X)
   - Keep `spec.snapshot` the same (tested snapshot from stage)
   - No `spec.data.releaseNotes` needed (inherited from ReleasePlan)
   - Save to `releases/fbc/4-X/prod/submariner-fbc-4-X-prod-*.yaml`

### Example: OCP 4-20 Prod Release

**Stage YAML** (`releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml`):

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

**Prod YAML** (`releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml`):

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-20-prod-20251119-01  # stage → prod
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-prod-4-20  # stage → prod
  snapshot: submariner-fbc-4-20-tbsd9  # SAME as stage
```

## Applying Releases

### Validate and Apply Individual Release

```bash
# Validate
make test-remote FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Apply
make apply FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Watch progress
make watch NAME=submariner-fbc-4-20-prod-20251119-01
```

### Strategy

#### Recommended: Sequential

- Apply one OCP version at a time
- Verify success before proceeding to next
- Monitor for any issues before proceeding

#### Alternative: Batch

- Apply all OCP versions together
- Only if confident and past releases successful

## Commit Prod YAMLs

After all OCP versions successfully released to production:

```bash
git add releases/fbc/
git commit -m "Add FBC prod releases for 0.21.2 (OCP 4-16 through 4-20)"
```

## Verification

### Check Cluster State

```bash
# Check all FBC prod releases exist
oc get releases -n submariner-tenant | grep "fbc.*prod" | sort

# Check specific release status
oc get release submariner-fbc-4-20-prod-20251119-01 -n submariner-tenant -o yaml
```

### Check Git State

```bash
# List all committed prod YAMLs
ls -1 releases/fbc/*/prod/*.yaml

# Expected output: One YAML per active OCP version (5 files for 4-16 through 4-20)
```

### Verify Deployment

Check that catalogs are published to customer-facing registries:

```bash
# Example for OCP 4-20 (adjust component name as needed)
skopeo inspect docker://registry.redhat.io/redhat/submariner-operator-index:v4.20 | jq -r '.Created'
```

## Done When

- Prod releases created for all active OCP versions
- All releases applied successfully to cluster
- All YAMLs committed to git
- Catalogs verified in customer-facing registries
- Expected file structure:

```text
releases/fbc/
├── 4-16/
│   ├── stage/submariner-fbc-4-16-stage-YYYYMMDD-01.yaml
│   └── prod/submariner-fbc-4-16-prod-YYYYMMDD-01.yaml
├── 4-17/
│   ├── stage/submariner-fbc-4-17-stage-YYYYMMDD-01.yaml
│   └── prod/submariner-fbc-4-17-prod-YYYYMMDD-01.yaml
├── 4-18/
│   ├── stage/submariner-fbc-4-18-stage-YYYYMMDD-01.yaml
│   └── prod/submariner-fbc-4-18-prod-YYYYMMDD-01.yaml
├── 4-19/
│   ├── stage/submariner-fbc-4-19-stage-YYYYMMDD-01.yaml
│   └── prod/submariner-fbc-4-19-prod-YYYYMMDD-01.yaml
└── 4-20/
    ├── stage/submariner-fbc-4-20-stage-YYYYMMDD-01.yaml
    └── prod/submariner-fbc-4-20-prod-YYYYMMDD-01.yaml
```
