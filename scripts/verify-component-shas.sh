#!/bin/bash
# Verify component SHAs across all sources
#
# Usage: verify-component-shas.sh <version> <snapshots-json>
#
# Arguments:
#   version:        Submariner version (e.g., 0.22.1)
#   snapshots-json: JSON output from verify-fbc-snapshots.sh
#
# Output: JSON with pass/fail per component (stdout)
# Exit codes:
#   0: Success (all 7 components verified)
#   1: Failure (any component SHA mismatch)

set -euo pipefail

# Validate arguments
if [ $# -ne 2 ]; then
  echo "❌ ERROR: Invalid number of arguments" >&2
  echo "Usage: $0 <version> <snapshots-json>" >&2
  echo "Example: $0 0.22.1 '{\"snapshots\":{...}}'" >&2
  exit 1
fi

VERSION_INPUT="$1"
SNAPSHOTS_JSON="$2"

# Extract major.minor (0.22.1 → 0.22, for branch and component names)
if ! [[ "$VERSION_INPUT" =~ ^[0-9]+\.[0-9]+ ]]; then
  echo "❌ ERROR: Invalid version format: $VERSION_INPUT" >&2
  echo "Expected: 0.Y or 0.Y.Z (e.g., 0.22 or 0.22.1)" >&2
  exit 1
fi

MAJOR_MINOR=$(echo "$VERSION_INPUT" | grep -oP '^\d+\.\d+')
FULL_VERSION="$VERSION_INPUT"
MAJOR=$(echo "$MAJOR_MINOR" | cut -d. -f1)
MINOR=$(echo "$MAJOR_MINOR" | cut -d. -f2)
HYPHENATED="${MAJOR}-${MINOR}"  # 0-22

echo "=== Component SHA Verification ===" >&2
echo "Version: $FULL_VERSION (component suffix: $HYPHENATED)" >&2
echo "" >&2

# Parse snapshots from JSON
declare -A SNAPSHOTS
for VERSION in 16 17 18 19 20 21; do
  SNAPSHOT=$(echo "$SNAPSHOTS_JSON" | jq -r ".snapshots[\"4-${VERSION}\"]" || true)
  if [ -z "$SNAPSHOT" ] || [ "$SNAPSHOT" = "null" ]; then
    echo "❌ ERROR: Missing snapshot for 4-${VERSION} in JSON" >&2
    exit 1
  fi
  SNAPSHOTS["4-${VERSION}"]="$SNAPSHOT"
done

# Step 1: Fetch sources for component SHA verification
echo "Step 1: Fetching sources..." >&2

# Fetch operator repo CSV from GitHub
OP_CSV=$(curl -sf "https://raw.githubusercontent.com/submariner-io/submariner-operator/release-${MAJOR_MINOR}/bundle/manifests/submariner.clusterserviceversion.yaml")
if [ -z "$OP_CSV" ]; then
  echo "❌ ERROR: Failed to fetch operator CSV from GitHub" >&2
  echo "URL: https://raw.githubusercontent.com/submariner-io/submariner-operator/release-${MAJOR_MINOR}/bundle/manifests/submariner.clusterserviceversion.yaml" >&2
  exit 1
fi
echo "  ✓ Fetched operator repo CSV" >&2

# Get component snapshot from latest stage release YAML
COMPONENT_RELEASE=$(ls releases/${HYPHENATED}/stage/*.yaml 2>/dev/null | tail -1)
if [ -z "$COMPONENT_RELEASE" ]; then
  echo "❌ ERROR: No component stage release found in releases/${HYPHENATED}/stage/" >&2
  exit 1
fi

COMPONENT_SNAPSHOT=$(awk '/^  snapshot:/ {print $2}' "$COMPONENT_RELEASE")
if [ -z "$COMPONENT_SNAPSHOT" ]; then
  echo "❌ ERROR: Failed to extract snapshot from $COMPONENT_RELEASE" >&2
  exit 1
fi
echo "  ✓ Found component snapshot: $COMPONENT_SNAPSHOT" >&2

# Get bundle image from component snapshot
BUNDLE_IMAGE=$(oc get snapshot "$COMPONENT_SNAPSHOT" -n submariner-tenant -o jsonpath="{.spec.components[?(@.name==\"submariner-bundle-${HYPHENATED}\")].containerImage}" 2>/dev/null)
if [ -z "$BUNDLE_IMAGE" ]; then
  echo "❌ ERROR: Failed to get bundle image from snapshot $COMPONENT_SNAPSHOT" >&2
  exit 1
fi
echo "  ✓ Found bundle image: ${BUNDLE_IMAGE:0:60}..." >&2

# Extract CSV from bundle (in Konflux workspace at quay.io/redhat-user-workloads)
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

oc image extract "$BUNDLE_IMAGE" --path /manifests/:$TMPDIR/ --confirm 2>/dev/null >/dev/null
if [ ! -f "$TMPDIR/submariner.clusterserviceversion.yaml" ]; then
  echo "❌ ERROR: Failed to extract CSV from bundle ($BUNDLE_IMAGE)" >&2
  exit 1
fi
REG_CSV=$(cat "$TMPDIR/submariner.clusterserviceversion.yaml")
echo "  ✓ Extracted registry bundle CSV" >&2

# Fetch FBC bundle (using 4-21 as representative - all 6 catalogs verified identical in step 1)
FBC_BUNDLE=$(curl -sf "https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-21/bundles/bundle-v${FULL_VERSION}.yaml")
if [ -z "$FBC_BUNDLE" ]; then
  echo "❌ ERROR: Failed to fetch FBC bundle from GitHub" >&2
  echo "URL: https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-21/bundles/bundle-v${FULL_VERSION}.yaml" >&2
  exit 1
fi
echo "  ✓ Fetched FBC GitHub bundle" >&2

# Step 2: Pre-fetch bundle YAMLs from all snapshots (avoid re-fetching same YAML 7 times per snapshot)
echo "" >&2
echo "Step 2: Pre-fetching snapshot bundles..." >&2

declare -A SNAPSHOT_BUNDLES
for VERSION in 16 17 18 19 20 21; do
  SNAPSHOT="${SNAPSHOTS[4-${VERSION}]}"
  CATALOG_IMAGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.spec.components[0].containerImage}')

  BUNDLE_YAML=$(oc image extract "$CATALOG_IMAGE" --path "/configs/submariner/bundles/bundle-v${FULL_VERSION}.yaml:-" --confirm 2>/dev/null)
  if [ -z "$BUNDLE_YAML" ]; then
    echo "❌ ERROR: Failed to extract bundle from snapshot $SNAPSHOT" >&2
    exit 1
  fi

  SNAPSHOT_BUNDLES[$SNAPSHOT]="$BUNDLE_YAML"
  echo "  ✓ 4-${VERSION}: ${SNAPSHOT}" >&2
done

# Step 3: Verify component SHAs (7 components × 10 sources)
echo "" >&2
echo "Step 3: Verifying component SHAs across all sources..." >&2

# Component list with CSV name mappings
declare -A CSV_NAMES
CSV_NAMES["submariner-operator"]="submariner-operator"
CSV_NAMES["submariner-gateway"]="submariner-gateway"
CSV_NAMES["submariner-globalnet"]="submariner-globalnet"
CSV_NAMES["submariner-route-agent"]="submariner-routeagent"  # Note: routeagent (no dash)
CSV_NAMES["lighthouse-agent"]="submariner-lighthouse-agent"
CSV_NAMES["lighthouse-coredns"]="submariner-lighthouse-coredns"
CSV_NAMES["nettest"]="submariner-nettest"

MISMATCH=0
declare -A COMPONENT_RESULTS

for COMP in submariner-operator submariner-gateway submariner-globalnet submariner-route-agent lighthouse-agent lighthouse-coredns nettest; do
  CSV="${CSV_NAMES[$COMP]}"

  # Extract SHA from operator repo, registry bundle, FBC catalog (GitHub)
  OP_SHA=$(echo "$OP_CSV" | awk '/relatedImages:/,/selector:/' | grep -B1 "name: $CSV" | grep -oP 'sha256:\K[a-f0-9]+' || true)
  REG_SHA=$(echo "$REG_CSV" | awk '/relatedImages:/,/selector:/' | grep -B1 "name: $CSV" | grep -oP 'sha256:\K[a-f0-9]+' || true)
  FBC_SHA=$(echo "$FBC_BUNDLE" | awk '/relatedImages:/,/schema:/' | grep -B1 "name: $CSV" | grep -oP 'sha256:\K[a-f0-9]+' || true)

  # Check if extraction succeeded
  if [ -z "$OP_SHA" ] || [ -z "$REG_SHA" ] || [ -z "$FBC_SHA" ]; then
    echo "  $COMP: ✗ SHA extraction failed (Op:${OP_SHA:+OK} Reg:${REG_SHA:+OK} FBC-GitHub:${FBC_SHA:+OK})" >&2
    COMPONENT_RESULTS[$COMP]="fail"
    ((MISMATCH++))
    continue
  fi

  # Verify all 6 FBC snapshots have same SHA as operator repo (using pre-fetched bundles)
  SNAP_MISMATCH=0
  for VERSION in 16 17 18 19 20 21; do
    SNAPSHOT="${SNAPSHOTS[4-${VERSION}]}"
    SNAP_SHA=$(echo "${SNAPSHOT_BUNDLES[$SNAPSHOT]}" | awk '/relatedImages:/,/schema:/' | grep -B1 "name: $CSV" | grep -oP 'sha256:\K[a-f0-9]+' || true)

    if [ -z "$SNAP_SHA" ]; then
      echo "  $COMP: ✗ Failed to extract SHA from snapshot $SNAPSHOT" >&2
      ((SNAP_MISMATCH++))
    elif [ "$SNAP_SHA" != "$OP_SHA" ]; then
      echo "  $COMP: ✗ Snapshot $SNAPSHOT SHA mismatch (${SNAP_SHA:0:12} vs ${OP_SHA:0:12})" >&2
      ((SNAP_MISMATCH++))
    fi
  done

  if [ $SNAP_MISMATCH -gt 0 ]; then
    COMPONENT_RESULTS[$COMP]="fail"
    ((MISMATCH++))
    continue
  fi

  # Verify operator repo, registry bundle, FBC GitHub all match
  if [ "$OP_SHA" != "$REG_SHA" ] || [ "$OP_SHA" != "$FBC_SHA" ]; then
    echo "  $COMP: ✗ SHA mismatch" >&2
    echo "    Operator repo:  ${OP_SHA:0:12}" >&2
    echo "    Registry bundle: ${REG_SHA:0:12}" >&2
    echo "    FBC GitHub:     ${FBC_SHA:0:12}" >&2
    COMPONENT_RESULTS[$COMP]="fail"
    ((MISMATCH++))
    continue
  fi

  echo "  $COMP: ✓ ${OP_SHA:0:12}... (verified across all 10 sources)" >&2
  COMPONENT_RESULTS[$COMP]="pass:${OP_SHA}"
done

# Summary
if [ $MISMATCH -gt 0 ]; then
  echo "" >&2
  echo "✗ $MISMATCH component(s) failed verification" >&2
  echo "" >&2
  echo "Remediation:" >&2
  echo "1. Verify Step 7 (update bundle SHAs) completed" >&2
  echo "2. Check bundle CSV in operator repo matches component builds" >&2
  echo "3. Re-run Step 7 if bundle SHAs were not updated" >&2
  echo "4. Re-run Step 11 to update FBC catalogs with correct SHAs" >&2
  exit 1
fi

echo "" >&2
echo "✓ All 7 components verified across 10 sources" >&2

# Output JSON to stdout
cat <<EOF
{
  "status": "pass",
  "components": {
    "submariner-operator": {"status": "$(echo ${COMPONENT_RESULTS[submariner-operator]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[submariner-operator]} | cut -d: -f2)"},
    "submariner-gateway": {"status": "$(echo ${COMPONENT_RESULTS[submariner-gateway]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[submariner-gateway]} | cut -d: -f2)"},
    "submariner-globalnet": {"status": "$(echo ${COMPONENT_RESULTS[submariner-globalnet]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[submariner-globalnet]} | cut -d: -f2)"},
    "submariner-route-agent": {"status": "$(echo ${COMPONENT_RESULTS[submariner-route-agent]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[submariner-route-agent]} | cut -d: -f2)"},
    "lighthouse-agent": {"status": "$(echo ${COMPONENT_RESULTS[lighthouse-agent]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[lighthouse-agent]} | cut -d: -f2)"},
    "lighthouse-coredns": {"status": "$(echo ${COMPONENT_RESULTS[lighthouse-coredns]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[lighthouse-coredns]} | cut -d: -f2)"},
    "nettest": {"status": "$(echo ${COMPONENT_RESULTS[nettest]} | cut -d: -f1)", "sha": "$(echo ${COMPONENT_RESULTS[nettest]} | cut -d: -f2)"}"
  }
}
EOF
