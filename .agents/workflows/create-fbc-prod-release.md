# Create FBC Prod Release

**When:** After QE approval of stage releases (Step 11)

## Process

Copy stage YAMLs, change 2 fields, deploy to production.

**Repo:** `~/konflux/submariner-release-management`

## Creating Prod YAMLs

Agent creates prod YAML for each OCP version (4-16 through 4-20):

```bash
# For each version:
cp releases/fbc/4-XX/stage/submariner-fbc-4-XX-stage-YYYYMMDD-01.yaml \
   releases/fbc/4-XX/prod/submariner-fbc-4-XX-prod-YYYYMMDD-01.yaml

# Edit: change only these 2 fields
#   metadata.name: stage-YYYYMMDD-01 → prod-YYYYMMDD-01
#   spec.releasePlan: stage-4-XX → prod-4-XX
# Keep spec.snapshot identical
```

**Example result:**

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-XX-prod-YYYYMMDD-01  # Changed
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-prod-4-XX  # Changed
  snapshot: submariner-fbc-4-XX-xxxxx  # Same as stage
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

Agent provides user with commands for each created YAML file:

```bash
make test-remote FILE=releases/fbc/4-XX/prod/submariner-fbc-4-XX-prod-YYYYMMDD-01.yaml
make apply FILE=releases/fbc/4-XX/prod/submariner-fbc-4-XX-prod-YYYYMMDD-01.yaml
make watch NAME=submariner-fbc-4-XX-prod-YYYYMMDD-01
```

## Done When

```bash
# Check cluster
oc get releases -n submariner-tenant | grep "fbc.*prod" | sort

# Check files (expect: 4-16 through 4-20)
ls -1 releases/fbc/*/prod/*.yaml
```
