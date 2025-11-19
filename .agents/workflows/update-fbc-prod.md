# Update FBC with Prod Release

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after prod component release (Step 13)

**Note:** This step may not be needed - prod FBC releases (Step 15) use same catalog/snapshots as stage.

## Process

**Current approach:** Prod FBC releases reuse stage catalog (same bundle, same snapshots).

**Alternative approach:** Update prod catalog separately (would require different snapshots).

## Done When

Decision made: reuse stage catalog (recommended) or update prod catalog separately.

**TODO:** Clarify if prod catalog needs separate update or reuses stage catalog.
