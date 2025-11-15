# Scan for CVEs

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), before cutting release

**Done when:**

- Enterprise Contract validation passes (see Step 4) - EC includes CVE/vulnerability policy checks
- Downstream Clair scan results show no critical/high vulnerabilities (requires `oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/`):

  ```bash
  # Get recent snapshot and pick a component to check
  SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-0-X" | tail -1 | awk '{print $1}')
  IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="lighthouse-agent-0-X")].containerImage}')
  # Get architecture-specific digest (Clair reports attach to arch digests, not multi-arch manifest)
  ARCH_DIGEST=$(skopeo inspect --raw docker://$IMAGE | jq -r '.manifests[] | select(.platform.architecture=="amd64") | .digest')
  IMAGE_REPO=$(echo $IMAGE | cut -d@ -f1)
  # Pull and analyze Clair report
  CLAIR_DIGEST=$(oras discover "${IMAGE_REPO}@${ARCH_DIGEST}" --artifact-type "application/vnd.redhat.clair-report+json" -o json | jq -r '.manifests[0].digest')
  oras pull "${IMAGE_REPO}@${CLAIR_DIGEST}"
  jq '[.vulnerabilities | to_entries[] | .value.normalized_severity] | group_by(.) | map({severity: .[0], count: length})' clair-report-*.json
  # Should show no Critical, minimal High severity CVEs
  ```

- Local Grype scans (Go-focused) show no critical/high vulnerabilities:

  ```bash
  cd ~/go/src/submariner-io
  for repo in submariner-operator submariner lighthouse admiral cloud-prepare shipyard subctl; do
    echo "=== $repo ==="
    cd $repo
    git checkout release-0.X
    git pull
    # Scan with Grype (focused on Go dependencies)
    grype dir:. --fail-on high --only-fixed
    cd ..
  done
  # Should show no critical/high fixable CVEs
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
