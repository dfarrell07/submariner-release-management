# Scan for CVEs

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), before cutting release

**Done when:**

- Enterprise Contract validation passes (see Step 4) - EC includes CVE/vulnerability policy checks
- Clair CVE scan reports show no critical/high vulnerabilities (requires `oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/`):

  ```bash
  # Note: Each snapshot contains images for components that changed in that commit
  # Check recent snapshots to find which components were built and have Clair reports
  oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-0" | tail -10
  # For each recent snapshot, check component images for Clair reports
  SNAPSHOT="submariner-0-X-xxxxx"  # Pick a recent snapshot
  # List all non-bundle components in snapshot
  oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[*].name}' | tr ' ' '\n' | grep -v bundle
  # Check a specific component for Clair report (artifact type: application/vnd.redhat.clair-report+json)
  IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="subctl-0-X")].containerImage}')
  oras discover "$IMAGE"
  # If Clair report exists, pull and check severity counts
  oras pull "$IMAGE@<clair-digest>"
  jq '[.vulnerabilities | to_entries[] | .value.normalized_severity] | group_by(.) | map({severity: .[0], count: length})' clair-report-*.json
  # Should show no Critical, minimal High severity CVEs
  ```

- No open CVE fix PRs on release branches:

  ```bash
  for repo in submariner-operator submariner lighthouse admiral cloud-prepare shipyard subctl; do
    echo "$repo:"
    gh pr list -R submariner-io/$repo -B release-0.X --state open --search "CVE" --limit 3
  done
  # Should show no open PRs for CVE fixes
  ```

Scan all Submariner repos for CVEs.

**Repos** (all in <https://github.com/submariner-io>):

- submariner-operator
- submariner
- lighthouse
- admiral
- cloud-prepare
- shipyard
- subctl

**Local:** `~/go/src/submariner-io/`

**Workflow:** Each repo's CLAUDE.md for CVE fix workflows (varies by repo)
