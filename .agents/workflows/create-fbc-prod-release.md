# Create FBC Prod Release

**When:** After QE approval of stage releases (Step 11)

## Process

Copy stage YAMLs, change 2 fields, deploy to production.

**Repo:** `~/konflux/submariner-release-management`

## Creating Prod YAMLs

Agent creates prod YAML for each OCP version (4-16 through 4-20):

```bash
# For each version (4-16, 4-17, 4-18, 4-19, 4-20):
cp releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml \
   releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml

# Edit: change only these 2 fields
#   metadata.name: stage-20251119-01 → prod-20251119-01
#   spec.releasePlan: stage-4-20 → prod-4-20
# Keep spec.snapshot identical
```

**Example result:**

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-20-prod-20251119-01  # Changed
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-prod-4-20  # Changed
  snapshot: submariner-fbc-4-20-tbsd9  # Same as stage
```

## Commit

```bash
git add releases/fbc/
git commit -m "Add FBC prod releases for 0.21.2"
```

User reviews commit, then pushes:

```bash
git push
```

## Apply to Cluster

Agent provides user with complete commands for all created YAMLs:

```bash
# For 4-16:
make test-remote FILE=releases/fbc/4-16/prod/submariner-fbc-4-16-prod-20251119-01.yaml
make apply FILE=releases/fbc/4-16/prod/submariner-fbc-4-16-prod-20251119-01.yaml
make watch NAME=submariner-fbc-4-16-prod-20251119-01

# For 4-17:
make test-remote FILE=releases/fbc/4-17/prod/submariner-fbc-4-17-prod-20251119-01.yaml
make apply FILE=releases/fbc/4-17/prod/submariner-fbc-4-17-prod-20251119-01.yaml
make watch NAME=submariner-fbc-4-17-prod-20251119-01

# For 4-18:
make test-remote FILE=releases/fbc/4-18/prod/submariner-fbc-4-18-prod-20251119-01.yaml
make apply FILE=releases/fbc/4-18/prod/submariner-fbc-4-18-prod-20251119-01.yaml
make watch NAME=submariner-fbc-4-18-prod-20251119-01

# For 4-19:
make test-remote FILE=releases/fbc/4-19/prod/submariner-fbc-4-19-prod-20251119-01.yaml
make apply FILE=releases/fbc/4-19/prod/submariner-fbc-4-19-prod-20251119-01.yaml
make watch NAME=submariner-fbc-4-19-prod-20251119-01

# For 4-20:
make test-remote FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml
make apply FILE=releases/fbc/4-20/prod/submariner-fbc-4-20-prod-20251119-01.yaml
make watch NAME=submariner-fbc-4-20-prod-20251119-01
```

## Done When

```bash
# Check cluster
oc get releases -n submariner-tenant | grep "fbc.*prod" | sort

# Check files (expect: 4-16 through 4-20)
ls -1 releases/fbc/*/prod/*.yaml
```
