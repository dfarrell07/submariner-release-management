# Scan for CVEs

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), before cutting release

Scan Submariner components for CVEs in both downstream images and upstream source.

**Repos with components** (all in <https://github.com/submariner-io>):

- `submariner-operator` (2): submariner-operator, submariner-bundle
- `submariner` (3): submariner-gateway, submariner-globalnet, submariner-route-agent
- `lighthouse` (2): lighthouse-agent, lighthouse-coredns
- `shipyard` (1): nettest
- `subctl` (1): subctl

**Additional repos** (libraries, no container images):
- admiral
- cloud-prepare

**Local:** `~/go/src/submariner-io/`

**Workflows:** Each repo's CLAUDE.md (on devel branch) points to CVE fix workflow

## Done when

Scan all components/repos below. Present summary table with CVE counts. User reviews and approves.

### 1. Downstream Image Scanning (Clair)

Check built container images for CVEs flagged by Clair scan job. Repeat for all 9 components.

**Requires:** `oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/`

```bash
# Get recent snapshot and pick a component to check
# Replace 0-X with actual version (e.g., 0-21 for 0.21.x releases)
SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-0-X" | tail -1 | awk '{print $1}')
IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="lighthouse-agent-0-X")].containerImage}')

# Get architecture-specific digest (Clair reports attach to arch digests, not multi-arch manifest)
ARCH_DIGEST=$(skopeo inspect --raw docker://$IMAGE | jq -r '.manifests[] | select(.platform.architecture=="amd64") | .digest')
IMAGE_REPO=$(echo $IMAGE | cut -d@ -f1)

# Pull and analyze Clair report
CLAIR_DIGEST=$(oras discover "${IMAGE_REPO}@${ARCH_DIGEST}" --artifact-type "application/vnd.redhat.clair-report+json" -o json | jq -r '.manifests[0].digest')
oras pull "${IMAGE_REPO}@${CLAIR_DIGEST}"

# Severity counts
jq '[.vulnerabilities | to_entries[] | .value.normalized_severity] | group_by(.) | map({severity: .[0], count: length})' clair-report-*.json

# High/Critical CVE details (include in report)
jq '.vulnerabilities | to_entries[] | select(.value.normalized_severity == "High" or .value.normalized_severity == "Critical") |
  {cve: .value.name, desc: .value.description}' clair-report-*.json
```

**Components (9):** submariner-operator-0-X, submariner-bundle-0-X, submariner-gateway-0-X, submariner-globalnet-0-X, submariner-route-agent-0-X, lighthouse-agent-0-X, lighthouse-coredns-0-X, nettest-0-X, subctl-0-X

### 2. Upstream Source Code Scanning

Run CVE workflow from each repo's CLAUDE.md (on devel branch). Report results. All repos including libraries should have clean scans.
