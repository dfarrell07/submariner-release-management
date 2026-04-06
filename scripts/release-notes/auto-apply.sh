#!/bin/bash
# Phase 3: Auto-apply ALL filtered issues to stage YAML
# Input: /tmp/release-notes-topics.json, /tmp/release-notes-data.json
# Output: Updated stage YAML + git commit
set -euo pipefail

# ============================================================================
# Initialize
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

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

extract_and_validate_metadata "$DATA_JSON"

# ============================================================================
# Build releaseNotes Section
# ============================================================================

echo "Building releaseNotes YAML section..."

RELEASE_TYPE=$(jq -r '.recommendation.release_type' "$TOPICS_JSON")

read -r CVE_COUNT CVE_ISSUE_KEYS < <(jq -r '[.cve_topics[].issues[].issue_key] | unique | "\(length) \(join(" "))"' "$TOPICS_JSON")
read -r NON_CVE_COUNT NON_CVE_ISSUE_KEYS < <(jq -r '[.non_cve_topics[].issues[].issue_key] | unique | "\(length) \(join(" "))"' "$TOPICS_JSON")

echo "Auto-including ALL filtered issues:"
echo "  CVE issues: $CVE_COUNT"
echo "  Non-CVE issues: $NON_CVE_COUNT"

ISSUES_FIXED_YAML=$(build_issues_fixed_yaml "$CVE_COUNT" "$CVE_ISSUE_KEYS" "$NON_CVE_COUNT" "$NON_CVE_ISSUE_KEYS")

CVES_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  CVES_YAML=$(jq -r '
    .cve_topics[] |
    .cve_key as $cve_key |
    (.issues | length) as $issue_count |
    (.issues | map(.component)) as $components |
    if $issue_count == 1 then
      "        # \($cve_key): FIXED\n"
    else
      "        # \($cve_key) (\($issue_count) issues): FIXED\n"
    end +
    ($components | map("        - key: \($cve_key)\n          component: \(.)") | join("\n"))
  ' "$TOPICS_JSON")
fi

RELEASE_NOTES_YAML=$(build_release_notes_yaml "$RELEASE_TYPE" "$ISSUES_FIXED_YAML" "$CVES_YAML")

display_release_notes_summary "$RELEASE_TYPE" "$CVE_COUNT" "$NON_CVE_COUNT"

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

RATIONALE=$(jq -r --argjson cve_count "$CVE_COUNT" --argjson non_cve_count "$NON_CVE_COUNT" '
  if $cve_count > 0 then
    "Security release: \($cve_count) CVEs, \($non_cve_count) other fixes"
  elif .statistics.non_cve_blocker > 0 then
    "Fixes: \(.statistics.non_cve_blocker) blocker, \(.statistics.non_cve_critical) critical, \(.statistics.non_cve_major) major"
  elif .statistics.non_cve_critical > 0 then
    "Fixes: \(.statistics.non_cve_critical) critical, \(.statistics.non_cve_major) major"
  else
    "Bug fixes and enhancements"
  end
' "$TOPICS_JSON")

COMMIT_MSG="Add release notes for $VERSION (auto-applied)

Type: $RELEASE_TYPE
CVE issues: $CVE_COUNT
Non-CVE issues: $NON_CVE_COUNT

Rationale:
$RATIONALE

All filtered issues auto-included. Review and amend to remove
any that don't belong in release notes."

commit_release_notes "$STAGE_YAML" "$COMMIT_MSG" "auto-applied"

# ============================================================================
# Verify CVE Fixes (Phase 4)
# ============================================================================

if [[ "$CVE_COUNT" -gt 0 ]]; then
  echo ""
  if "$SCRIPT_DIR/verify-cve-fixes.sh" "$STAGE_YAML"; then
    echo ""
    echo "Amending commit with CVE verification results..."
    git add "$STAGE_YAML"
    git commit --amend --no-edit -s
    echo "✓ Commit amended with verification audit trail"
  else
    echo "⚠️  CVE verification failed - commit not amended"
    echo "Manual verification required"
  fi
else
  echo "No CVEs to verify"
fi

echo ""
echo "Next steps:"
echo "  1. Review auto-included issues: git show"
echo "  2. Remove irrelevant issues: git commit --amend"
echo "  3. Push when satisfied: git push"
