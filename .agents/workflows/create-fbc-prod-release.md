# Create FBC Prod Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after QE approval of FBC stage releases

**Prerequisite:** QE approval of stage releases (Step 11)

## Process

Copy stage release YAMLs and deploy to production. Prod uses same snapshots as stage (QE-verified).

**Repo:** <https://github.com/dfarrell07/submariner-release-management> (this repo)
**Local:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-X/prod/`

## Creating Prod YAMLs

For each OCP version, copy stage YAML and change two fields:

```bash
# Example for OCP 4-20
cp releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml \
   releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Edit prod YAML: change only these two lines:
#   metadata.name: stage-20251119-01 → prod-20251119-01
#   spec.releasePlan: stage-4-20 → prod-4-20
# Keep spec.snapshot identical (same as stage)
```

### Example

**Stage YAML:**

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

**Prod YAML** (only 2 changes):

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-20-prod-20251119-01  # Change 1: stage → prod
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-prod-4-20  # Change 2: stage → prod
  snapshot: submariner-fbc-4-20-tbsd9  # SAME as stage
```

## Applying Releases

For each OCP version:

```bash
# Validate
make test-remote FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Apply
make apply FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Watch
make watch NAME=submariner-fbc-4-20-prod-20251119-01
```

**Recommended:** Apply one OCP version at a time, verify success before next.

## Commit Prod YAMLs

After all OCP versions successfully released:

```bash
git add releases/fbc/
git commit -m "Add FBC prod releases for 0.21.2 (OCP 4-16 through 4-20)"
```

## Done When

- Prod YAMLs created for all active OCP versions (copy of stage with 2 changes)
- All releases applied successfully to cluster
- All YAMLs committed to git
- Verification:

```bash
# Check cluster
oc get releases -n submariner-tenant | grep "fbc.*prod" | sort

# Check files
ls -1 releases/fbc/*/prod/*.yaml

# Expected: 5 files (4-16 through 4-20)
```
