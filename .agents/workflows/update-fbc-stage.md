# Update FBC with Stage Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after stage release completes (Step 8)

**WARNING:** This step requires manual catalog editing. Detailed commands not yet documented here.

## Process

Update FBC catalog templates to include new bundle from stage release.

**Repo:** <https://github.com/stolostron/submariner-operator-fbc>
**Local:** `~/konflux/submariner-operator-fbc`

**Current Method:** Manual template editing (see FBC repo README)

### Steps (High-Level)

1. Get bundle image SHA from stage release (Step 8)
2. Edit catalog templates in FBC repo for all OCP versions (4-16 through 4-20)
3. Commit and push changes to FBC repo
4. Monitor Konflux - wait for FBC snapshots to rebuild (typically 30-60 minutes)
5. Verify new snapshots pass both tests

**TODO:** Full catalog update commands documented in FBC repo (not here).

## Done When

Step 9 is complete when ALL of these are true:

1. **Catalog updated:**

   ```bash
   cd ~/konflux/submariner-operator-fbc
   git log -1 --oneline
   # Should show commit adding bundle from Step 8
   ```

2. **New snapshots exist** (check creation time is AFTER catalog commit):

   ```bash
   # For each OCP version, find latest snapshot
   oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-fbc-4-20" | tail -1
   # Note: Creation timestamp should be after catalog update time
   # Record snapshot name for use in Step 10
   ```

3. **Tests pass** for all OCP versions:

   ```bash
   SNAPSHOT="submariner-fbc-4-20-xxxxx"  # Use snapshot from step 2
   oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' | jq -r '.[] | "\(.scenario): \(.status)"'
   # Both tests must show: TestPassed
   ```

**Handoff to Step 10:** Record snapshot names from verification above - use these in Step 10.
