# Update FBC with Stage Release

**When:** After stage release completes (Step 8)

**Note:** Manual process. See FBC repo README for catalog editing procedure.

## Process

1. Get bundle image SHA from Step 8 stage release
2. Update catalog templates in `~/konflux/submariner-operator-fbc` for all OCP versions
3. Commit and push to FBC repo
4. Wait for new FBC snapshots to rebuild (30-60 min)

## Done When

Verify for each OCP version (4-16 through 4-20):

```bash
# 1. Check latest snapshot created after catalog update
oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-20" | tail -1

# 2. Verify both tests pass
SNAPSHOT="submariner-fbc-4-20-xxxxx"
oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' | jq -r '.[] | "\(.scenario): \(.status)"'
# Both must show: TestPassed
```

**Record snapshot names** - needed for Step 10.
