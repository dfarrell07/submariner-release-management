#!/bin/bash
# Phase 4 (Auto): Apply ALL filtered issues to stage YAML
# Input: /tmp/release-notes-topics.json, /tmp/release-notes-data.json
# Output: Updated stage YAML + git commit
set -euo pipefail

# ============================================================================
# Initialize
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

# Source shared library for banner function
# shellcheck source=../lib/release-notes-common.sh
source "$LIB_DIR/release-notes-common.sh"

TOPICS_JSON="/tmp/release-notes-topics.json"
DATA_JSON="/tmp/release-notes-data.json"

if [[ ! -f "$TOPICS_JSON" ]]; then
  echo "❌ ERROR: Topics file not found: '$TOPICS_JSON'" >&2
  echo "Run prepare.sh first" >&2
  exit 1
fi

if [[ ! -f "$DATA_JSON" ]]; then
  echo "❌ ERROR: Data file not found: '$DATA_JSON'" >&2
  echo "Run collect.sh first" >&2
  exit 1
fi

banner "Auto-Apply ALL Filtered Issues to Stage YAML"

# Extract metadata and stage YAML path
read -r STAGE_YAML VERSION < <(jq -r '.metadata | "\(.stage_yaml) \(.version)"' "$DATA_JSON")

echo "Version: $VERSION"
echo "Stage YAML: $STAGE_YAML"
echo ""

if [[ ! -f "$STAGE_YAML" ]]; then
  echo "❌ ERROR: Stage YAML not found: '$STAGE_YAML'" >&2
  exit 1
fi

# ============================================================================
# Build releaseNotes Section
# ============================================================================

echo "Building releaseNotes YAML section..."

# Extract release type and ALL filtered issues
RELEASE_TYPE=$(jq -r '.recommendation.release_type' "$TOPICS_JSON")

# Get ALL CVE and non-CVE issues (sorted by issue key)
read -r CVE_COUNT CVE_ISSUE_KEYS < <(jq -r '[.cve_topics[].issues[].issue_key] | unique | "\(length) \(join(" "))"' "$TOPICS_JSON")
read -r NON_CVE_COUNT NON_CVE_ISSUE_KEYS < <(jq -r '[.non_cve_topics[].issues[].issue_key] | unique | "\(length) \(join(" "))"' "$TOPICS_JSON")

echo "Auto-including ALL filtered issues:"
echo "  CVE issues: $CVE_COUNT"
echo "  Non-CVE issues: $NON_CVE_COUNT"
echo ""

# Build issues.fixed YAML (with section headers)
# Printf repeats format string for each argument
format_issues() {
  printf '          - id: %s\n            source: issues.redhat.com\n' "$@"
}

ISSUES_FIXED_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  ISSUES_FIXED_YAML+="          # CVE Issues ($CVE_COUNT):\n"
  ISSUES_FIXED_YAML+=$(format_issues $CVE_ISSUE_KEYS)
fi

if [[ "$NON_CVE_COUNT" -gt 0 ]]; then
  ISSUES_FIXED_YAML+="          # Non-CVE Issues ($NON_CVE_COUNT):\n"
  ISSUES_FIXED_YAML+=$(format_issues $NON_CVE_ISSUE_KEYS)
fi

# Build cves[] array (grouped by CVE key, with verification comments)
CVES_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  CVES_YAML=$(jq -r '
    .cve_topics[] |
    .cve_key as $cve_key |
    (.issues | map(.issue_key) | join(", ")) as $issue_keys |
    (.issues | map(.component)) as $components |
    "        # \($cve_key) (\($issue_keys)): FIXED\n" +
    "        #   Test: command to verify fix\n" +
    "        #   Output: expected output showing fixed version\n" +
    "        #   Required: minimum version needed\n" +
    ($components | map("        - key: \($cve_key)\n          component: \(.)") | join("\n"))
  ' "$TOPICS_JSON")
fi

# Build complete releaseNotes section
RELEASE_NOTES_YAML="  data:
    releaseNotes:
      type: $RELEASE_TYPE
      issues:
        fixed:
$(echo -e "$ISSUES_FIXED_YAML")"

if [[ -n "$CVES_YAML" ]]; then
  RELEASE_NOTES_YAML+="
      cves:
$(echo -e "$CVES_YAML")"
fi

echo "✓ releaseNotes section built"
echo "  Type: $RELEASE_TYPE"
echo "  CVE issues: $CVE_COUNT"
echo "  Non-CVE issues: $NON_CVE_COUNT"
echo ""

# ============================================================================
# Update Stage YAML
# ============================================================================

update_stage_yaml_data_section "$STAGE_YAML" "$RELEASE_NOTES_YAML"

# ============================================================================
# Validate
# ============================================================================

validate_stage_yaml "$STAGE_YAML"

# ============================================================================
# Commit
# ============================================================================

echo "Preparing commit..."

# Build rationale from statistics
if [[ "$CVE_COUNT" -gt 0 ]]; then
  RATIONALE="Security release: $CVE_COUNT CVEs, $NON_CVE_COUNT other fixes"
else
  # Get priority breakdown for rationale
  read -r BLOCKER_COUNT CRITICAL_COUNT MAJOR_COUNT < <(jq -r '
    .statistics | "\(.non_cve_blocker) \(.non_cve_critical) \(.non_cve_major)"
  ' "$TOPICS_JSON")

  if [[ "$BLOCKER_COUNT" -gt 0 ]]; then
    RATIONALE="Fixes: $BLOCKER_COUNT blocker, $CRITICAL_COUNT critical, $MAJOR_COUNT major"
  elif [[ "$CRITICAL_COUNT" -gt 0 ]]; then
    RATIONALE="Fixes: $CRITICAL_COUNT critical, $MAJOR_COUNT major"
  else
    RATIONALE="Bug fixes and enhancements"
  fi
fi

# Build commit message (wrapped to 80 chars)
COMMIT_MSG="Add release notes for $VERSION (auto-applied)

Type: $RELEASE_TYPE
CVE issues: $CVE_COUNT
Non-CVE issues: $NON_CVE_COUNT

Rationale: $RATIONALE

All filtered issues auto-included. Review and amend to remove
any that don't belong in release notes."

echo "Commit message:"
echo "$COMMIT_MSG"
echo ""

# Stage file
git add "$STAGE_YAML"

# Remove backup
rm -f "${STAGE_YAML}.bak"

# Commit
git commit -s -m "$COMMIT_MSG"

echo "✓ Changes committed"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Release notes auto-applied successfully!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo "  1. Review auto-included issues: git show"
echo "  2. Remove irrelevant issues: git commit --amend"
echo "  3. Push when satisfied: git push"
