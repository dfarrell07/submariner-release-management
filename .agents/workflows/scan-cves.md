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

Agent scans all components/repos, presents CVE summary table, user approves.

### 1. Downstream Images (Clair)

**Agent:** For each component, get Clair report and extract severity counts. Present table.

**Requires:** `oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/`

```bash
# For each component: replace COMPONENT with name from list below
SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp | grep "^submariner-0-X" | tail -1 | awk '{print $1}')
IMAGE=$(oc get snapshot $SNAPSHOT -n submariner-tenant -o jsonpath='{.spec.components[?(@.name=="COMPONENT")].containerImage}')
ARCH_DIGEST=$(skopeo inspect --raw docker://$IMAGE | jq -r '.manifests[] | select(.platform.architecture=="amd64") | .digest')
IMAGE_REPO=$(echo $IMAGE | cut -d@ -f1)
CLAIR_DIGEST=$(oras discover "${IMAGE_REPO}@${ARCH_DIGEST}" --artifact-type "application/vnd.redhat.clair-report+json" -o json | jq -r '.manifests[0].digest')
oras pull "${IMAGE_REPO}@${CLAIR_DIGEST}"
jq '[.vulnerabilities | to_entries[] | .value.normalized_severity] | group_by(.) | map({severity: .[0], count: length})' clair-report-*.json
```

**Components (9):** submariner-operator-0-X, submariner-bundle-0-X, submariner-gateway-0-X, submariner-globalnet-0-X, submariner-route-agent-0-X, lighthouse-agent-0-X, lighthouse-coredns-0-X, nettest-0-X, subctl-0-X

**Report:**

| Component | Critical | High | Status |
|-----------|----------|------|--------|
| ... | N | M | Pass/Review/Fail |

- Pass: Critical=0 AND High=0
- Review: High>0 (needs exception)
- Fail: Critical>0 (must fix)

### 2. Upstream Source

**Agent:** For each repo, check CLAUDE.md for CVE workflow, run it, collect results. Present table.

```bash
# For each repo
cd ~/go/src/submariner-io/REPO
git show origin/devel:CLAUDE.md | grep -i "cve"
# Run workflow from CLAUDE.md (typically .agents/workflows/cve-fix.md)
```

**Repos (7):** submariner-operator, submariner, lighthouse, admiral, cloud-prepare, shipyard, subctl

**Report:**

| Repo | Workflow | Fixable CVEs | Status |
|------|----------|--------------|--------|
| ... | ✓/✗ | N | Pass/Fail |

- Pass: 0 fixable CVEs
- Fail: Fixable CVEs found (must fix)
