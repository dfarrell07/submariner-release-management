# Add FBC Support for New OCP Version

**When:** Red Hat releases new OCP version and ACM announces support

**Note:** This is an async/maintenance task, not tied to Submariner version releases (0.21, 0.22, etc.).
It's triggered by Red Hat's OCP release schedule and ACM's announced OCP support matrix.

## Process

**Important:** Do Step 1 (konflux-release-data) FIRST. This triggers the Konflux bot to automatically
create a PR in submariner-operator-fbc with the `.tekton/` pipeline files, eliminating manual Tekton
file creation.

### 1. Update Konflux Tenant Config (DO FIRST)

Add overlay, tenant config, and RPA entries for new OCP version. This registers the new FBC component
with Konflux and triggers the bot to create pipeline configuration.

**Repo:** <https://gitlab.cee.redhat.com/releng/konflux-release-data>
**Local:** `~/konflux/konflux-release-data`

**Workflow:** `tenants-config/cluster/kflux-prd-rh02/tenants/submariner-tenant/CLAUDE.md` → "Add FBC Support for New OCP Version"

**After merge:** Konflux bot creates PR in submariner-operator-fbc with `.tekton/` files for the new component.

### 2. Update FBC Catalog Source

Fix and complete the bot's PR. The bot's `.tekton/` files are incomplete (missing `build-args`).

**Repo:** <https://github.com/stolostron/submariner-operator-fbc>
**Local:** `~/konflux/submariner-operator-fbc`

**Workflow:** `CLAUDE.md` → `.agents/workflows/add-ocp-version.md`

**Note:** Checkout the bot's branch, add fix commit on top, push, then merge the fixed PR.

### 3. Update Release Workflows (this repo)

Update OCP version references throughout these files:

- `create-fbc-stage-release.md` - Snapshot verification loops and counts
- `create-fbc-prod-release.md` - Copy instructions and prose ranges
- `check-fbc-releases.md` - Status check loops and counts
- `apply-fbc-releases.md` - Apply instructions and file counts
- `share-with-qe.md` - URL extraction loops and counts
- `update-fbc-stage.md` - OCP version ranges in Done When

**What to update:**

1. **Bash loops:** Add new version number
2. **Prose ranges:** Update "4-16 through 4-20" to include new version
3. **Count values:** Update "5" to "6" where it refers to number of OCP versions

```bash
# Example loop update:
# Change: for VERSION in 16 17 18 19 20
# To:     for VERSION in 16 17 18 19 20 21

# Example prose update:
# Change: (4-16 through 4-20)
# To:     (4-16 through 4-21)

# Example count update:
# Change: All 5 FBC snapshots
# To:     All 6 FBC snapshots
```

## Done When

- FBC repo has `catalog-4-XX/` directory on main branch
- Konflux snapshots building for new OCP version:

  ```bash
  oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "submariner-fbc-4-XX" | tail -1
  # Should show snapshot name
  ```

- ArgoCD has deployed resources (requires `oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/`):

  ```bash
  oc get application -n submariner-tenant | grep fbc-4-XX
  # Should show: submariner-fbc-4-XX

  oc get releaseplans -n submariner-tenant | grep fbc.*4-XX
  # Should show: submariner-fbc-release-plan-{stage,prod}-4-XX
  ```

- Release workflows in this repo updated with new OCP version in loops
