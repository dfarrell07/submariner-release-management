# Update FBC with Stage Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after stage release completes (Step 8)

## Process

Update FBC catalog templates to include new bundle from stage release.

**Repo:** <https://github.com/stolostron/submariner-operator-fbc>
**Local:** `~/konflux/submariner-operator-fbc`

**Current Method:** Manual template editing (documented in FBC repo README)

**Note:** `make add-bundle` is not functional - catalog templates must be edited directly.

### Steps

1. Get bundle image from stage release (Step 8)
2. Update catalog templates in FBC repo for all OCP versions
3. Verify catalog builds successfully
4. Wait for FBC snapshots to rebuild with new bundle

## Done When

- All OCP version catalogs updated (4-16 through 4-20)
- New FBC snapshots exist with updated catalog
- FBC snapshots pass tests (standard + operator scenarios)

**TODO:** Add detailed catalog update commands to FBC repo `.agents/workflows/update-catalog.md`
