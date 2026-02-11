---
description: Check Submariner release status across all workflow steps
argument-hint: <version>
---

# Submariner Release Status Checker

Check the status of a Submariner release across all 20 workflow steps.

**Usage:** `scripts/release-status.sh <version>`

**Examples:**
```bash
scripts/release-status.sh 0.22.1    # Check Z-stream release
scripts/release-status.sh 0.22      # Check Y-stream release
scripts/release-status.sh help      # Show usage
```

## What It Checks

**Phase 1: Upstream & Build Preparation**
- [Step 6] Upstream release tags
- [Step 5b] Version labels in 9 Dockerfiles (11 labels)
- [Step 7] Component snapshots, test status, and bundle SHAs

**Phase 2: Stage Release**
- [Step 8-10] Component stage release (YAML, notes, cluster status)
- [Step 11] FBC catalog update (6 OCP versions)
- [Step 12-13] FBC stage releases (6 OCP versions)
- [Step 14] QE approval checkpoint

**Phase 3: Production Release**
- [Step 15-16] Component prod release
- [Step 17-18] FBC prod releases (6 OCP versions)
- Release completion indicator

## Implementation

Script: `scripts/release-status.sh`

Checks status by querying:
- GitHub API for tags and Dockerfiles
- Konflux cluster for snapshots and releases
- Local repo for release YAML files

See plan at: `.claude/plans/nifty-snacking-parasol.md` for full design.
