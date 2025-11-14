# Create Upstream Release Branch

**When:** Y-stream only (0.20 → 0.21), during RC0 cut

**Done when:**

- `release-0.X` branch exists on GitHub:

  ```bash
  git ls-remote --heads https://github.com/submariner-io/submariner-operator refs/heads/release-0.X
  # Should show: <commit-sha> refs/heads/release-0.X
  ```

Creates `release-0.X` branches in upstream repos.

**Repo:** <https://github.com/submariner-io/releases>
**Local:** `~/go/src/submariner-io/releases`

**Workflow:** README.md in that repo
