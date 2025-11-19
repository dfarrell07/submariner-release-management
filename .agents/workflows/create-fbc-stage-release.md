# Create FBC Stage Release

**When:** After FBC catalog updated (Step 9)

**Prerequisite:** Step 9 complete with snapshot names recorded

## Process

Create Release CRs for each OCP version using snapshots from Step 9.

**Repo:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-X/stage/`

**Note:** FBC releases omit `spec.data.releaseNotes` (inherited from ReleasePlan).

## Creating Release YAMLs

Agent creates YAML for each OCP version (4-16 through 4-20) with Step 9 snapshot:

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

**For each version, replace:**

- `4-20` → actual OCP version (4-16, 4-17, 4-18, 4-19, 4-20)
- `20251119` → current date
- `xxxxx` → snapshot from Step 9 for that OCP version
- All use `-01` suffix

**Save to:** `releases/fbc/4-{16,17,18,19,20}/stage/submariner-fbc-4-XX-stage-20251119-01.yaml`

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

Agent provides user with complete commands for all created YAMLs:

```bash
# For 4-16:
make test-remote FILE=releases/fbc/4-16/stage/submariner-fbc-4-16-stage-20251119-01.yaml
make apply FILE=releases/fbc/4-16/stage/submariner-fbc-4-16-stage-20251119-01.yaml
make watch NAME=submariner-fbc-4-16-stage-20251119-01

# For 4-17:
make test-remote FILE=releases/fbc/4-17/stage/submariner-fbc-4-17-stage-20251119-01.yaml
make apply FILE=releases/fbc/4-17/stage/submariner-fbc-4-17-stage-20251119-01.yaml
make watch NAME=submariner-fbc-4-17-stage-20251119-01

# For 4-18:
make test-remote FILE=releases/fbc/4-18/stage/submariner-fbc-4-18-stage-20251119-01.yaml
make apply FILE=releases/fbc/4-18/stage/submariner-fbc-4-18-stage-20251119-01.yaml
make watch NAME=submariner-fbc-4-18-stage-20251119-01

# For 4-19:
make test-remote FILE=releases/fbc/4-19/stage/submariner-fbc-4-19-stage-20251119-01.yaml
make apply FILE=releases/fbc/4-19/stage/submariner-fbc-4-19-stage-20251119-01.yaml
make watch NAME=submariner-fbc-4-19-stage-20251119-01

# For 4-20:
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
