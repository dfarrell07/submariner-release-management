#!/bin/bash
# Verify FBC snapshot readiness for release
#
# Usage: verify-fbc-snapshots.sh <version>
#
# Arguments:
#   version: Submariner version (e.g., 0.22.1 or 0.22)
#
# Output: JSON with snapshot names or error details (stdout)
# Exit codes:
#   0: Success (all 6 snapshots verified)
#   1: Failure (catalog mismatch, snapshot not found, tests failed, SHA mismatch)

set -euo pipefail

# Validate arguments
if [ $# -ne 1 ]; then
  echo "❌ ERROR: Invalid number of arguments" >&2
  echo "Usage: $0 <version>" >&2
  echo "Example: $0 0.22.1" >&2
  exit 1
fi

VERSION_INPUT="$1"

# Extract major.minor (0.22.1 → 0.22)
if ! [[ "$VERSION_INPUT" =~ ^[0-9]+\.[0-9]+ ]]; then
  echo "❌ ERROR: Invalid version format: $VERSION_INPUT" >&2
  echo "Expected: 0.Y or 0.Y.Z (e.g., 0.22 or 0.22.1)" >&2
  exit 1
fi

# Extract version components
MAJOR_MINOR=$(echo "$VERSION_INPUT" | grep -oP '^\d+\.\d+')
FULL_VERSION="$VERSION_INPUT"

# If user only gave major.minor, we need to find the full version from bundle filename
# For now, assume they give us the full version (0.22.1)

echo "=== FBC Snapshot Verification ===" >&2
echo "Version: $FULL_VERSION (branch: release-$MAJOR_MINOR)" >&2
echo "" >&2

# Step 1: Verify GitHub catalog consistency
echo "Step 1: Verifying GitHub catalog consistency..." >&2

declare -A BUNDLE_SHAS
FAILED=0

for VERSION in 16 17 18 19 20 21; do
  CATALOG_URL="https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-${VERSION}/bundles/bundle-v${FULL_VERSION}.yaml"

  # Fetch bundle and extract SHA
  BUNDLE_SHA=$(curl -sf "$CATALOG_URL" | grep "^image:" | head -1 | grep -oP 'sha256:\K[a-f0-9]+' || true)

  if [ -z "$BUNDLE_SHA" ]; then
    echo "  4-${VERSION}: ✗ Failed to fetch bundle or extract SHA" >&2
    echo "    URL: $CATALOG_URL" >&2
    ((FAILED++))
    continue
  fi

  BUNDLE_SHAS["4-${VERSION}"]="$BUNDLE_SHA"
  echo "  4-${VERSION}: ${BUNDLE_SHA:0:12}..." >&2
done

# Check if all SHAs are the same
if [ $FAILED -eq 0 ]; then
  UNIQUE_SHAS=$(printf '%s\n' "${BUNDLE_SHAS[@]}" | sort -u | wc -l)

  if [ "$UNIQUE_SHAS" -ne 1 ]; then
    echo "" >&2
    echo "✗ ERROR: FBC catalog bundle SHA mismatch:" >&2
    for VERSION in 16 17 18 19 20 21; do
      echo "  4-${VERSION}: ${BUNDLE_SHAS[4-${VERSION}]}" >&2
    done
    echo "" >&2
    echo "Remediation:" >&2
    echo "1. Check if Step 11 (FBC catalog update) completed correctly" >&2
    echo "2. Verify all 6 catalogs were updated with same bundle SHA" >&2
    echo "3. Re-run Step 11 if needed" >&2
    echo "4. Re-run this skill when catalogs consistent" >&2
    exit 1
  fi

  # Get the common SHA
  EXPECTED_BUNDLE_SHA="${BUNDLE_SHAS[4-16]}"
  echo "" >&2
  echo "✓ Bundle SHA consistent across all 6 GitHub catalogs: ${EXPECTED_BUNDLE_SHA:0:12}..." >&2
else
  echo "" >&2
  echo "✗ ERROR: Failed to fetch $FAILED catalog(s)" >&2
  exit 1
fi

# Step 2: Verify FBC snapshots
echo "" >&2
echo "Step 2: Verifying FBC snapshots..." >&2

declare -A VERIFIED_SNAPSHOTS
FAILED=0
FAILED_DETAILS=""

for VERSION in 16 17 18 19 20 21; do
  # Find latest snapshot
  SNAPSHOT=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp 2>/dev/null | grep "^submariner-fbc-4-${VERSION}" | tail -1 | awk '{print $1}' || true)

  if [ -z "$SNAPSHOT" ]; then
    echo "  4-${VERSION}: ✗ No snapshot found" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: No snapshot found\n"
    ((FAILED++))
    continue
  fi

  # Get snapshot metadata
  EVENT_TYPE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.annotations.pac\.test\.appstudio\.openshift\.io/event-type}' 2>/dev/null || true)

  if [ "$EVENT_TYPE" != "push" ]; then
    echo "  4-${VERSION}: ✗ Event type '$EVENT_TYPE' (must be 'push')" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: Event type '$EVENT_TYPE' (must be 'push', not PR)\n"
    ((FAILED++))
    continue
  fi

  # Check test status
  TESTS_JSON=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.metadata.annotations.test\.appstudio\.openshift\.io/status}' 2>/dev/null || true)

  if [ -z "$TESTS_JSON" ]; then
    echo "  4-${VERSION}: ✗ No test status" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: No test status\n"
    ((FAILED++))
    continue
  fi

  # Check if all tests passed
  if ! echo "$TESTS_JSON" | jq empty 2>/dev/null; then
    echo "  4-${VERSION}: ✗ Invalid test JSON" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: Invalid test JSON\n"
    ((FAILED++))
    continue
  fi

  # Check for any non-passing tests
  FAILED_TESTS=$(echo "$TESTS_JSON" | jq -r '.[] | select(.status != "TestPassed") | .scenario' || true)
  if [ -n "$FAILED_TESTS" ]; then
    echo "  4-${VERSION}: ✗ Tests failed: $FAILED_TESTS" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: Tests failed: $FAILED_TESTS\n"
    ((FAILED++))
    continue
  fi

  # Get catalog image from snapshot
  CATALOG_IMAGE=$(oc get snapshot "$SNAPSHOT" -n submariner-tenant -o jsonpath='{.spec.components[0].containerImage}' 2>/dev/null || true)

  if [ -z "$CATALOG_IMAGE" ]; then
    echo "  4-${VERSION}: ✗ No catalog image in snapshot" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: No catalog image in snapshot\n"
    ((FAILED++))
    continue
  fi

  # Extract bundle SHA from snapshot's catalog
  TMPDIR=$(mktemp -d)
  if oc image extract "$CATALOG_IMAGE" --path "/configs/submariner/bundles/bundle-v${FULL_VERSION}.yaml:$TMPDIR/" --confirm 2>/dev/null; then
    SNAPSHOT_BUNDLE_SHA=$(grep "^image:" "$TMPDIR/bundle-v${FULL_VERSION}.yaml" 2>/dev/null | head -1 | grep -oP 'sha256:\K[a-f0-9]+' || true)
    rm -rf "$TMPDIR"
  else
    SNAPSHOT_BUNDLE_SHA=""
    rm -rf "$TMPDIR"
  fi

  if [ -z "$SNAPSHOT_BUNDLE_SHA" ]; then
    echo "  4-${VERSION}: ✗ Failed to extract bundle SHA from snapshot" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: Failed to extract bundle SHA from snapshot\n"
    ((FAILED++))
    continue
  fi

  # Verify bundle SHA matches GitHub
  if [ "$SNAPSHOT_BUNDLE_SHA" != "$EXPECTED_BUNDLE_SHA" ]; then
    echo "  4-${VERSION}: ✗ Bundle SHA mismatch (snapshot: ${SNAPSHOT_BUNDLE_SHA:0:12}, expected: ${EXPECTED_BUNDLE_SHA:0:12})" >&2
    FAILED_DETAILS="${FAILED_DETAILS}    4-${VERSION}: Bundle SHA mismatch (snapshot has ${SNAPSHOT_BUNDLE_SHA:0:12}, expected ${EXPECTED_BUNDLE_SHA:0:12})\n"
    ((FAILED++))
    continue
  fi

  # All checks passed
  echo "  4-${VERSION}: ✓ $SNAPSHOT (push, tests passed, bundle: ${SNAPSHOT_BUNDLE_SHA:0:12}...)" >&2
  VERIFIED_SNAPSHOTS["4-${VERSION}"]="$SNAPSHOT"
done

# Summary
if [ $FAILED -gt 0 ]; then
  echo "" >&2
  echo "✗ Snapshot verification failed for $FAILED version(s):" >&2
  echo -e "$FAILED_DETAILS" >&2
  echo "Remediation:" >&2
  echo "1. Wait for FBC rebuild after Step 11 merge (~15-30 min)" >&2
  echo "2. Check: oc get snapshots -n submariner-tenant | grep fbc" >&2
  echo "3. Verify event type and test status" >&2
  echo "4. Re-run this skill when all snapshots pass" >&2
  exit 1
fi

echo "" >&2
echo "✓ All 6 FBC snapshots ready for release" >&2

# Output JSON to stdout
cat <<EOF
{
  "status": "pass",
  "bundle_sha": "$EXPECTED_BUNDLE_SHA",
  "snapshots": {
    "4-16": "${VERIFIED_SNAPSHOTS[4-16]}",
    "4-17": "${VERIFIED_SNAPSHOTS[4-17]}",
    "4-18": "${VERIFIED_SNAPSHOTS[4-18]}",
    "4-19": "${VERIFIED_SNAPSHOTS[4-19]}",
    "4-20": "${VERIFIED_SNAPSHOTS[4-20]}",
    "4-21": "${VERIFIED_SNAPSHOTS[4-21]}"
  }
}
EOF
