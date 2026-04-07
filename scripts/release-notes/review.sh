#!/bin/bash
# Review release notes issues with per-issue agent review
# Spawns one Claude agent per non-CVE issue to verify it belongs
# Usage: review.sh VERSION [--stage-yaml PATH]
set -euo pipefail

# ============================================================================
# Argument Parsing
# ============================================================================

VERSION=""
STAGE_YAML_ARG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage-yaml)
      STAGE_YAML_ARG="$2"
      shift 2
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
    *)
      if [[ -z "$VERSION" ]]; then
        VERSION="$1"
      else
        echo "Multiple positional arguments not supported" >&2
        exit 1
      fi
      shift
      ;;
  esac
done

if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 VERSION [--stage-yaml PATH]" >&2
  exit 1
fi

if [[ "$VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  VERSION="${VERSION}.0"
fi

# ============================================================================
# Initialize
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

# shellcheck source=../lib/release-notes-common.sh
source "$LIB_DIR/release-notes-common.sh"

banner "Review Release Notes Issues: $VERSION"

# ============================================================================
# Locate Stage YAML
# ============================================================================

calculate_acm_version
find_stage_yaml "$VERSION" "$STAGE_YAML_ARG"

echo "Version: $VERSION"
echo "ACM Version: $ACM_VERSION"
echo "Stage YAML: $STAGE_YAML"

# ============================================================================
# Extract Non-CVE Issue Keys
# ============================================================================

# Get all issue keys from YAML
ALL_ISSUE_KEYS=$(yq eval '.spec.data.releaseNotes.issues.fixed[].id' "$STAGE_YAML" 2>/dev/null || echo "")

if [[ -z "$ALL_ISSUE_KEYS" ]]; then
  echo "No issues found in YAML — nothing to review"
  exit 0
fi

# Get CVE issue keys to skip (security-critical, always included)
CVE_ISSUE_KEYS=""
if yq eval '.spec.data.releaseNotes.cves' "$STAGE_YAML" 2>/dev/null | grep -q "key:"; then
  # Extract issue keys that are associated with CVEs from the data file
  if [[ -f /tmp/release-notes-data.json ]]; then
    CVE_ISSUE_KEYS=$(jq -r '.cve_issues[].issue_key // empty' /tmp/release-notes-data.json 2>/dev/null || echo "")
  fi
fi

# Build list of non-CVE issue keys to review
REVIEW_KEYS=()
for KEY in $ALL_ISSUE_KEYS; do
  if echo "$CVE_ISSUE_KEYS" | grep -qw "$KEY" 2>/dev/null; then
    echo "Skipping $KEY (CVE issue — always included)"
  else
    REVIEW_KEYS+=("$KEY")
  fi
done

TOTAL=${#REVIEW_KEYS[@]}
if [[ "$TOTAL" -eq 0 ]]; then
  echo "No non-CVE issues to review"
  exit 0
fi

echo ""
echo "Reviewing $TOTAL non-CVE issues (CVE issues skipped)..."
echo ""

# ============================================================================
# Per-Issue Agent Review
# ============================================================================

KEPT=0
REMOVED=0
CURRENT=0

for KEY in "${REVIEW_KEYS[@]}"; do
  CURRENT=$((CURRENT + 1))
  echo "[$CURRENT/$TOTAL] Reviewing $KEY..."

  "$SCRIPT_DIR/review-issue.sh" "$KEY" "$VERSION" "$STAGE_YAML" "$ACM_VERSION"

  # Check if issue was removed (no longer in YAML)
  if ! yq eval ".spec.data.releaseNotes.issues.fixed[] | select(.id == \"$KEY\")" "$STAGE_YAML" 2>/dev/null | grep -q "$KEY"; then
    REMOVED=$((REMOVED + 1))
  else
    KEPT=$((KEPT + 1))
  fi
done

# ============================================================================
# Summary
# ============================================================================

banner "Review Complete"
echo "Results: $KEPT kept, $REMOVED removed out of $TOTAL reviewed"

if [[ "$REMOVED" -gt 0 ]]; then
  echo ""
  echo "Review removals:"
  echo "  git log --oneline -$REMOVED"
  echo ""
  echo "Revert a removal:"
  echo "  git revert <commit-hash>"
fi
