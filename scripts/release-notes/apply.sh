#!/bin/bash
# Phase 4: Apply Claude's release notes decisions to stage YAML
# Input: /tmp/release-notes-decisions.json, /tmp/release-notes-data.json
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

DECISIONS_JSON="/tmp/release-notes-decisions.json"
DATA_JSON="/tmp/release-notes-data.json"

if [[ ! -f "$DECISIONS_JSON" ]]; then
  echo "❌ ERROR: Decisions file not found: '$DECISIONS_JSON'" >&2
  echo "Run skill analysis first to create decisions file" >&2
  exit 1
fi

if [[ ! -f "$DATA_JSON" ]]; then
  echo "❌ ERROR: Data file not found: '$DATA_JSON'" >&2
  echo "Run collect.sh first" >&2
  exit 1
fi

banner "Apply Release Notes to Stage YAML"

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

# Extract release type from decisions
RELEASE_TYPE=$(jq -r '.release_type' "$DECISIONS_JSON")

# Build issues.fixed[] array (CVE + selected non-CVE, sorted)
read -r CVE_COUNT CVE_ISSUE_KEYS < <(jq -r '.cve_issues | "\(length) \([.[].issue_key] | sort | join(" "))"' "$DATA_JSON")
read -r NON_CVE_COUNT SELECTED_NON_CVE_KEYS < <(jq -r '.non_cve_issues.selected | "\(length) \([.[].issue_key] | sort | join(" "))"' "$DECISIONS_JSON")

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
  ISSUES_FIXED_YAML+=$(format_issues $SELECTED_NON_CVE_KEYS)
fi

# Build cves[] array (grouped by CVE key, with verification comments)
CVES_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  CVES_YAML=$(jq -r '
    .cve_issues | group_by(.cve_key) | map({
      cve_key: .[0].cve_key,
      issue_keys: map(.issue_key) | join(", "),
      components: map(.component_mapped)
    }) | .[] | .cve_key as $cve_key |
    "        # \($cve_key) (\(.issue_keys)): FIXED\n" +
    "        #   Test: command to verify fix\n" +
    "        #   Output: expected output showing fixed version\n" +
    "        #   Required: minimum version needed\n" +
    (.components | map("        - key: \($cve_key)\n          component: \(.)") | join("\n"))
  ' "$DATA_JSON")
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

# Extract rationale from decisions
RATIONALE=$(jq -r '.release_type_rationale // "Updated release notes"' "$DECISIONS_JSON")

# Build commit message
COMMIT_MSG="Add release notes for $VERSION

Type: $RELEASE_TYPE
CVE issues: $CVE_COUNT
Non-CVE issues: $NON_CVE_COUNT

Rationale: $RATIONALE"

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
echo "Release notes applied successfully!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo "  1. Review changes: git show"
echo "  2. Push when ready: git push"
