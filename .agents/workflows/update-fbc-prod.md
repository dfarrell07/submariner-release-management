# Update FBC with Prod Release

**When:** NOT NEEDED - prod FBC releases reuse stage catalog

## Process

This step is **skipped**. Prod FBC releases (Step 15) use the same catalog and snapshots as stage.

**Why:** FBC catalog contains the bundle. Stage and prod ReleasePlans deploy the same catalog to different registries.

**Workflow:**

1. Step 8: Component stage release produces bundle
2. Step 9: FBC catalog updated with bundle
3. Step 10: FBC stage releases use updated catalog
4. Step 11: QE approves stage releases
5. **Step 14: SKIP** (no catalog update needed)
6. Step 15: FBC prod releases copy stage (same catalog, same snapshots)

## Done When

Skipped - proceed directly to Step 15.
