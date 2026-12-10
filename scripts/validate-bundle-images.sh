#!/usr/bin/env bash
# Validate bundle CSV image SHAs match snapshot component SHAs
#
# Usage: validate-bundle-images.sh [release.yaml]
#        validate-bundle-images.sh --snapshot <name> [namespace]
#
# Exit codes: 0 match, 1 mismatch or unusable bundle, 2 snapshot or bundle
# unreadable (retry). BUNDLE_CACHE_DIR, if set, keeps extracted manifests by
# bundle digest so snapshots sharing a bundle extract it once.

set -euo pipefail

source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/platform.sh"

validate_file() {
  local file=$1
  echo "Validating bundle images in $file..."

  namespace=$(yq '.metadata.namespace' "$file")
  if [[ -z "$namespace" || "$namespace" == "null" ]]; then
    echo "ERROR: metadata.namespace is missing"
    exit 1
  fi

  snapshot=$(yq '.spec.snapshot' "$file")
  if [[ -z "$snapshot" || "$snapshot" == "null" ]]; then
    echo "ERROR: spec.snapshot is missing"
    exit 1
  fi

  # Check if this is an FBC release (which don't have operator bundles to validate)
  release_plan=$(yq '.spec.releasePlan' "$file")
  is_fbc_release=false
  if [[ "$release_plan" =~ fbc ]]; then
    is_fbc_release=true
  fi

  validate_snapshot "$namespace" "$snapshot" "$is_fbc_release"
}

validate_snapshot() {
  local namespace=$1 snapshot=$2 is_fbc_release=$3

  # Get snapshot from cluster
  if ! snapshot_json=$(oc get snapshot "$snapshot" -n "$namespace" -o json 2>/dev/null); then
    echo "ERROR: Failed to get snapshot '$snapshot' from namespace '$namespace'"
    exit 2
  fi

  if [[ -z "$snapshot_json" ]]; then
    echo "ERROR: Snapshot query returned empty result"
    exit 2
  fi

  # Create temp directory
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' EXIT

  # Find operator bundle component (exclude FBC)
  bundle_image=$(echo "$snapshot_json" | jq -r '.spec.components[] | select(.name | (contains("bundle") and (contains("fbc") | not))) | .containerImage' | head -1)

  if [[ -z "$bundle_image" || "$bundle_image" == "null" ]]; then
    if [[ "$is_fbc_release" == "true" ]]; then
      echo "  ✓ FBC release (no operator bundle to validate)"
      rm -rf "$tmpdir"
      return
    fi
    # A component release must contain a bundle; missing it means the validator
    # verified nothing. Fail rather than pass unchecked (matches the matched==0
    # guard below).
    echo "ERROR: No operator bundle component found in snapshot (component release must contain a bundle)"
    rm -rf "$tmpdir"
    exit 1
  fi

  echo "  Bundle: $bundle_image"

  # Extract snapshot component name->SHA mapping (excluding bundles)
  echo "$snapshot_json" | jq -r '.spec.components[] | select(.name | contains("bundle") | not) | "\(.name)|\(.containerImage)"' > "$tmpdir/snapshot_components.txt"

  snapshot_count=$(wc -l < "$tmpdir/snapshot_components.txt")
  echo "  Snapshot has $snapshot_count components"

  # Extract bundle manifests, once per bundle digest when BUNDLE_CACHE_DIR is set
  manifests="$tmpdir/manifests"
  bundle_digest=$(echo "$bundle_image" | grep -oP 'sha256:\K[a-f0-9]+' || echo "")
  if [[ -n "${BUNDLE_CACHE_DIR:-}" && -n "$bundle_digest" ]]; then
    manifests="$BUNDLE_CACHE_DIR/$bundle_digest"
  fi
  if [[ ! -d "$manifests" ]]; then
    mkdir -p "$tmpdir/extract"
    if ! oc image extract "$bundle_image" --path="/manifests/:$tmpdir/extract/" 2>/dev/null; then
      echo "ERROR: Failed to extract bundle image"
      rm -rf "$tmpdir"
      exit 2
    fi
    mv "$tmpdir/extract" "$manifests"
  fi

  # Find CSV file
  csv_file=$(find "$manifests" -type f -name '*.clusterserviceversion.yaml' | head -1)
  if [[ -z "$csv_file" ]]; then
    echo "ERROR: No ClusterServiceVersion found in bundle"
    rm -rf "$tmpdir"
    exit 1
  fi

  echo "  CSV: $(basename "$csv_file")"

  # Extract all images from CSV
  {
    yq '.spec.relatedImages[].image' "$csv_file" 2>/dev/null
    yq '.spec.install.spec.deployments[].spec.template.spec.containers[].image' "$csv_file" 2>/dev/null
    yq '.spec.install.spec.deployments[].spec.template.spec.initContainers[].image' "$csv_file" 2>/dev/null
  } | grep -v '^null$' | grep -v '^$' | sort -u > "$tmpdir/csv_images.txt" || true

  csv_image_count=$(wc -l < "$tmpdir/csv_images.txt")

  if [[ $csv_image_count -eq 0 ]]; then
    echo "ERROR: No images found in CSV"
    rm -rf "$tmpdir"
    exit 1
  fi

  echo "  CSV has $csv_image_count images"

  # Validate each CSV image matches a snapshot component
  errors=0
  matched=0
  skipped=0
  unpinned=0
  : > "$tmpdir/matched_components.txt"
  while IFS= read -r csv_image; do
    # Skip empty or null lines
    if [[ -z "$csv_image" || "$csv_image" == "null" ]]; then
      continue
    fi

    # Extract SHA from CSV image
    csv_sha=$(echo "$csv_image" | grep -oP 'sha256:[a-f0-9]+' || echo "")

    # An image with no sha256 digest is an unpinned reference (e.g. :v0.22 or
    # :latest) — the exact defect this validator exists to catch — so count it
    # as unpinned and fail after the loop rather than silently skipping it.
    if [[ -z "$csv_sha" ]]; then
      echo "  ✗ CSV image is not pinned to a sha256 digest: $csv_image"
      unpinned=$((unpinned + 1))
      continue
    fi

    # Extract component identifier from CSV image path
    # Match common patterns: lighthouse-*, submariner-*, route-agent, nettest, subctl
    csv_component=$(echo "$csv_image" | grep -oP '(lighthouse-coredns|lighthouse-agent|submariner-gateway|submariner-globalnet|submariner-route-agent|submariner-networkplugin-syncer|submariner-rhel9-operator|nettest|subctl)' | head -1 || echo "")

    if [[ -z "$csv_component" ]]; then
      echo "  ⚠ Cannot identify component from CSV image: $csv_image"
      skipped=$((skipped + 1))
      continue
    fi

    # Normalize component name for matching
    # CSV: "submariner-rhel9-operator" -> snapshot: "submariner-operator-0-20"
    # CSV: "submariner-route-agent" -> snapshot: "submariner-route-agent-0-20"
    normalized_component=$(echo "$csv_component" | sed 's/-rhel9-operator/-operator/' | sed 's/-rhel9//')

    # Find matching snapshot component
    snapshot_match=$(grep -i "$normalized_component" "$tmpdir/snapshot_components.txt" | head -1 | grep -F "$csv_sha" || echo "")

    if [[ -z "$snapshot_match" ]]; then
      echo "ERROR: CSV image SHA mismatch for component '$csv_component'"
      echo "  CSV:      $csv_image"
      echo "  Expected: Component '$csv_component' with SHA $csv_sha"

      # Show what snapshot has for this component
      component_in_snapshot=$(grep -i "$normalized_component" "$tmpdir/snapshot_components.txt" | head -1 || echo "")
      if [[ -n "$component_in_snapshot" ]]; then
        snapshot_name=$(echo "$component_in_snapshot" | cut -d'|' -f1)
        snapshot_image=$(echo "$component_in_snapshot" | cut -d'|' -f2)
        snapshot_sha=$(echo "$snapshot_image" | grep -oP 'sha256:[a-f0-9]+' || echo "")
        if [[ -n "$snapshot_sha" ]]; then
          echo "  Snapshot: $snapshot_name has SHA $snapshot_sha"
        else
          echo "  Snapshot: $snapshot_name (no SHA found)"
        fi
      else
        echo "  Snapshot: No component matching '$normalized_component' found"
      fi

      errors=$((errors + 1))
    else
      # Extract snapshot component name for display
      snapshot_name=$(echo "$snapshot_match" | cut -d'|' -f1)
      short_sha=$(echo "$csv_sha" | cut -c1-15)
      echo "  ✓ $normalized_component: $short_sha matches $snapshot_name"
      matched=$((matched + 1))
      echo "$snapshot_name" >> "$tmpdir/matched_components.txt"
    fi
  done < "$tmpdir/csv_images.txt"

  if [[ $errors -gt 0 ]]; then
    echo ""
    echo "ERROR: Found $errors image mismatches between CSV and snapshot"
    rm -rf "$tmpdir"
    exit 1
  fi

  if [[ $unpinned -gt 0 ]]; then
    echo ""
    echo "ERROR: $unpinned CSV image(s) are not pinned to a sha256 digest"
    rm -rf "$tmpdir"
    exit 1
  fi

  # If nothing matched despite the CSV having images, the validator verified
  # nothing (e.g. the component-name regex is out of date) — fail rather than
  # report success on an unchecked bundle.
  if [[ $matched -eq 0 ]]; then
    echo ""
    echo "ERROR: validated 0 of $csv_image_count CSV image(s) — nothing verified"
    echo "  (no image matched a known component; the component regex may be stale)"
    rm -rf "$tmpdir"
    exit 1
  fi

  # Each snapshot component must be proven by a CSV image, or a component dropped
  # from the CSV would pass. subctl is the only one the bundle doesn't deploy, and
  # metrics-proxy has no component of its own: its image is nettest's, checked above.
  unreferenced=0
  while IFS='|' read -r component_name _; do
    [[ "$component_name" == subctl* ]] && continue
    if ! grep -qxF "$component_name" "$tmpdir/matched_components.txt"; then
      echo "ERROR: snapshot component '$component_name' has no matching CSV image"
      unreferenced=$((unreferenced + 1))
    fi
  done < "$tmpdir/snapshot_components.txt"

  if [[ $unreferenced -gt 0 ]]; then
    rm -rf "$tmpdir"
    exit 1
  fi

  if [[ $skipped -gt 0 ]]; then
    echo "✓ Validated $matched images ($skipped skipped)"
  else
    echo "✓ All $matched CSV images match snapshot components"
  fi
  rm -rf "$tmpdir"
}

# Main - support snapshot, single-file and all-files modes
if [[ "${1:-}" == "--snapshot" ]]; then
  if [[ -z "${2:-}" ]]; then
    echo "ERROR: --snapshot requires a snapshot name"
    exit 1
  fi
  validate_snapshot "${3:-submariner-tenant}" "$2" false
  echo ""
  echo "Snapshot validation passed"
elif [[ $# -gt 0 && -n "$1" ]]; then
  # Single file mode - validate the provided file
  file="$1"
  if [[ ! -f "$file" ]]; then
    echo "ERROR: File '$file' not found"
    exit 1
  fi
  validate_file "$file"
  echo ""
  echo "File validation passed"
else
  # All files mode - find and validate all release YAMLs
  find releases -name '*.yaml' -type f -print0 | \
    while IFS= read -r -d '' file; do
      validate_file "$file"
    done
  echo ""
  echo "All bundle image validations passed"
fi
