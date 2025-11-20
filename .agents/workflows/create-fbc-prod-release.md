# Create FBC Prod Releases

**When:** After FBC catalog updated with prod bundle URL (Step 17 complete)

## Prerequisites

**IMPORTANT:** Step 17 (Update FBC with Prod Bundle) must complete first to generate new FBC snapshots with prod bundle URL.

- FBC catalog template using registry.redhat.io URL (not quay.io)
- New FBC snapshots created for all OCP versions (4-16 through 4-20)
- All snapshots show TestPassed

## Process

Create production Release CRs using new FBC snapshots (from Step 17).

**Repo:** `~/konflux/submariner-release-management`

## Get New FBC Snapshots

Get snapshot names from Step 17 (created after catalog update):

```bash
# For each OCP version (4-16 through 4-20)
for VERSION in 16 17 18 19 20; do
  SNAPSHOT=$(oc get snapshots -n submariner-tenant \
    --sort-by=.metadata.creationTimestamp \
    | grep "^submariner-fbc-4-$VERSION" | tail -1 | awk '{print $1}')
  echo "4-$VERSION: $SNAPSHOT"
done
```

Record these snapshot names for creating prod YAMLs.

## Creating Prod YAMLs

Agent creates prod YAML for each OCP version (4-16 through 4-20):

```bash
# Copy from stage
cp releases/fbc/4-XX/stage/submariner-fbc-4-XX-stage-YYYYMMDD-01.yaml \
   releases/fbc/4-XX/prod/submariner-fbc-4-XX-prod-YYYYMMDD-01.yaml

# Edit 3 fields:
#   metadata.name: submariner-fbc-4-XX-stage-YYYYMMDD-01 → submariner-fbc-4-XX-prod-YYYYMMDD-01
#   spec.releasePlan: submariner-fbc-release-plan-stage-4-XX → submariner-fbc-release-plan-prod-4-XX
#   spec.snapshot: submariner-fbc-4-XX-<old> → submariner-fbc-4-XX-<new-from-step-17>
```

**Note:** Snapshot must be the NEW one from Step 17 (with prod bundle URL), not the old stage snapshot.

## Commit

```bash
git add releases/fbc/
git commit -s -m "Add FBC prod releases"
```

User reviews commit, then pushes.

## Done When

FBC prod YAMLs created, committed, and pushed. Ready for Step 18 to apply to cluster.

```bash
# Verify files pushed to remote (expect: 4-16 through 4-20)
git ls-tree -r --name-only origin/main releases/fbc/*/prod/*.yaml
```
