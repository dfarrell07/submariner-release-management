# Create FBC Stage Release

**When:** After FBC catalog updated (Step 9)

**Prerequisite:** Step 9 complete with snapshot names recorded

## Process

Create Release CRs for each OCP version using snapshots from Step 9.

**Repo:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-X/stage/`

**Note:** FBC releases omit `spec.data.releaseNotes` (inherited from ReleasePlan).

## Creating Release YAMLs

For each OCP version with a Step 9 snapshot:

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
  snapshot: submariner-fbc-4-20-xxxxx  # From Step 9
```

**Replace:**

- `4-20` → actual OCP version
- `20251119` → current date
- `xxxxx` → snapshot from Step 9
- All OCP versions use `-01` suffix (separate releases)

**Save to:** `releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml`

## Commit

```bash
git add releases/fbc/
git commit -m "Add FBC stage releases for 0.21.2"
```

User reviews commit, then pushes:

```bash
git push
```

## Apply to Cluster

User runs for each YAML (agent: do NOT run these commands):

```bash
make test-remote FILE=releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml
make apply FILE=releases/fbc/4-20/stage/submariner-fbc-4-20-stage-20251119-01.yaml
make watch NAME=submariner-fbc-4-20-stage-20251119-01
```

## Done When

```bash
# Check cluster
oc get releases -n submariner-tenant | grep "fbc.*stage" | sort

# Check files (expect: 4-16 through 4-20, skip EOL versions)
ls -1 releases/fbc/*/stage/*.yaml
```
