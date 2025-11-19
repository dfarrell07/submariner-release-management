# Create FBC Stage Releases

**When:** After FBC catalog updated (Step 11)

**Prerequisite:** Step 11 complete with snapshot names recorded

## Process

Create Release CRs for each OCP version using snapshots from Step 11.

**Repo:** `~/konflux/submariner-release-management`

**Output:** `releases/fbc/4-XX/stage/`

**Note:** FBC releases omit `spec.data.releaseNotes` (inherited from ReleasePlan).

## Creating Release YAMLs

Get snapshots from Step 11, or look up recent passing snapshots:

```bash
# Find recent FBC snapshots (within last ~5 days)
oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc" | tail -10

# Verify snapshot creation time is AFTER Step 11 (catalog update)
# Check when catalog was updated in FBC repo, ensure snapshots are newer
oc get snapshot submariner-fbc-4-XX-xxxxx -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}'

# Verify test status for each candidate snapshot
oc get snapshot submariner-fbc-4-XX-xxxxx -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' | jq -r '.[] | "\(.scenario): \(.status)"'
# Both tests must show: TestPassed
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
  snapshot: submariner-fbc-4-XX-xxxxx  # From Step 11
```

Replace `4-XX` with OCP version (4-16, 4-17, 4-18, 4-19, 4-20), `YYYYMMDD` with today's date,
`xxxxx` with passing snapshot for that version. Save to:
`releases/fbc/4-XX/stage/submariner-fbc-4-XX-stage-YYYYMMDD-01.yaml`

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
git ls-tree -r --name-only HEAD releases/fbc/*/stage/*.yaml
```
