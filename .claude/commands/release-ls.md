---
description: Check Submariner release status across all workflow steps
argument-hint: <version>
---

# Submariner Release Status Checker

Check Submariner release status across all 20 workflow steps.

**Usage:** `/release-ls <version>`

**Examples:**

- `/release-ls 0.22.1` - Z-stream release
- `/release-ls 0.22.0` - Y-stream release

**Shows:**

- Current phase and next steps
- Per-step status with ✅/❌/⚠️/ℹ️
- Upstream tags, builds, stage/prod releases, FBC catalogs

**Note:** Requires `oc login` to Konflux cluster.
