---
description: Check Submariner release status across all workflow steps
argument-hint: <version>
---

# Submariner Release Status Checker

Check release status across all 20 workflow steps: upstream release, build preparation, stage/prod releases, and FBC catalogs.

**Usage:** `/release-ls <version>`

**Examples:**

- `/release-ls 0.22.1` - Check Z-stream release
- `/release-ls 0.22.0` - Check Y-stream release

**Output:**

- Current phase (complete, in-progress, or not-started)
- Status for each workflow step with ✅/❌/⚠️/ℹ️ indicators
- Next steps to advance the release
- Context-aware reporting (handles completed releases correctly)

**What It Checks:**

- Upstream tags and version labels
- Component builds, snapshots, and tests
- Stage and prod releases (component + FBC for 6 OCP versions)
- Bundle SHAs and catalog updates

**Note:** Requires VPN for cluster access (`oc login`).
