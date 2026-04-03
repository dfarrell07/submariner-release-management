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
STAGE_YAML=$(jq -r '.metadata.stage_yaml' "$DATA_JSON")
VERSION=$(jq -r '.metadata.version' "$DATA_JSON")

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

# Get ALL CVE issues (sorted by issue key) and count them
CVE_ISSUE_KEYS=$(jq -r '[.cve_topics[].issues[].issue_key] | unique | sort | .[]' "$TOPICS_JSON")
CVE_COUNT=$(jq '[.cve_topics[].issues[].issue_key] | unique | length' "$TOPICS_JSON")

# Get ALL non-CVE issues (sorted by issue key) and count them
NON_CVE_ISSUE_KEYS=$(jq -r '[.non_cve_topics[].issues[].issue_key] | unique | sort | .[]' "$TOPICS_JSON")
NON_CVE_COUNT=$(jq '[.non_cve_topics[].issues[].issue_key] | unique | length' "$TOPICS_JSON")

echo "Auto-including ALL filtered issues:"
echo "  CVE issues: $CVE_COUNT"
echo "  Non-CVE issues: $NON_CVE_COUNT"
echo ""

# Build issues.fixed YAML (with section headers)
ISSUES_FIXED_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  ISSUES_FIXED_YAML="${ISSUES_FIXED_YAML}          # CVE Issues ($CVE_COUNT):\n"
  for KEY in $CVE_ISSUE_KEYS; do
    ISSUES_FIXED_YAML="${ISSUES_FIXED_YAML}          - id: $KEY\n            source: issues.redhat.com\n"
  done
fi

if [[ "$NON_CVE_COUNT" -gt 0 ]]; then
  ISSUES_FIXED_YAML="${ISSUES_FIXED_YAML}          # Non-CVE Issues ($NON_CVE_COUNT):\n"
  for KEY in $NON_CVE_ISSUE_KEYS; do
    ISSUES_FIXED_YAML="${ISSUES_FIXED_YAML}          - id: $KEY\n            source: issues.redhat.com\n"
  done
fi

# Build cves[] array (grouped by CVE key, with verification comments)
CVES_YAML=""
if [[ "$CVE_COUNT" -gt 0 ]]; then
  # Group CVE data by cve_key (from topics.json)
  CVE_GROUPS=$(jq -r '
    .cve_topics[] |
    .cve_key as $cve_key |
    (.issues | map(.issue_key) | join(", ")) as $issue_keys |
    (.issues | map(.component)) as $components |
    {cve_key: $cve_key, issue_keys: $issue_keys, components: $components}
  ' "$TOPICS_JSON")

  # Build YAML with verification comments (use process substitution to preserve variable)
  while IFS= read -r line; do
    CVES_YAML="${CVES_YAML}${line}\n"
  done < <(echo "$CVE_GROUPS" | jq -r '
    "        # \(.cve_key) (\(.issue_keys)): FIXED\n" +
    "        #   Test: command to verify fix\n" +
    "        #   Output: expected output showing fixed version\n" +
    "        #   Required: minimum version needed\n" +
    (.components | map("        - key: \(.cve_key)\n          component: \(.)") | join("\n"))
  ')
fi

# Build complete releaseNotes section
RELEASE_NOTES_YAML="  data:
    releaseNotes:
      type: $RELEASE_TYPE
      issues:
        fixed:
$(echo -e "$ISSUES_FIXED_YAML")"

if [[ -n "$CVES_YAML" ]]; then
  RELEASE_NOTES_YAML="${RELEASE_NOTES_YAML}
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

echo "Updating stage YAML..."

# Validate YAML doesn't have duplicate data: sections (malformed)
DATA_COUNT=$(grep -c "^  data:" "$STAGE_YAML" || echo "0")
if [[ "$DATA_COUNT" -gt 1 ]]; then
  echo "❌ ERROR: YAML has $DATA_COUNT 'data:' sections (expected 0 or 1)" >&2
  echo "File is malformed. Fix manually before applying release notes." >&2
  exit 1
fi

# Backup original
cp "$STAGE_YAML" "${STAGE_YAML}.bak"
echo "✓ Backup created: ${STAGE_YAML}.bak"

# Replace data: section in YAML using sed
TMPFILE=$(mktemp)
trap 'rm -f "$TMPFILE"' EXIT INT TERM

DATA_LINE=$(grep -n '^  data:' "$STAGE_YAML" | head -1 | cut -d: -f1 || echo "")

if [[ -n "$DATA_LINE" ]]; then
  # YAML has existing data: section - replace it

  # Extract everything before "  data:" (excluding the data: line itself)
  sed -n '1,/^  data:/p' "$STAGE_YAML" | head -n -1 > "$TMPFILE"

  # Add new releaseNotes section
  echo "$RELEASE_NOTES_YAML" >> "$TMPFILE"

  # Find next key at same indentation (e.g., "  releasePlan:" after "  data:")
  NEXT_KEY_LINE=$(tail -n +"$((DATA_LINE + 1))" "$STAGE_YAML" | \
    grep -n '^[[:space:]]\{0,2\}[a-zA-Z]' | head -1 | cut -d: -f1 || echo "")

  if [[ -n "$NEXT_KEY_LINE" ]]; then
    # Append everything from next key onwards (preserves releasePlan, etc.)
    ABS_LINE=$((DATA_LINE + NEXT_KEY_LINE))
    tail -n +"$ABS_LINE" "$STAGE_YAML" >> "$TMPFILE"
  fi
else
  # YAML has no data: section - append new section at end
  cat "$STAGE_YAML" > "$TMPFILE"
  echo "$RELEASE_NOTES_YAML" >> "$TMPFILE"
fi

# Replace original with updated
mv "$TMPFILE" "$STAGE_YAML"
echo "✓ Stage YAML updated"
echo ""

# ============================================================================
# Validate
# ============================================================================

echo "Validating updated YAML..."

# YAML syntax check
if ! yq eval '.' "$STAGE_YAML" >/dev/null 2>&1; then
  echo "❌ ERROR: YAML syntax invalid" >&2
  echo "Restoring backup..." >&2
  mv "${STAGE_YAML}.bak" "$STAGE_YAML"
  exit 1
fi
echo "✓ YAML syntax valid"

# Find git root for make command
GIT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [[ -z "$GIT_ROOT" ]]; then
  echo "⚠️  WARNING: Not in git repository - skipping validation" >&2
else
  # Run file validation (yaml, fields, data - excludes gitlint/markdown)
  if (cd "$GIT_ROOT" && make validate-file FILE="$STAGE_YAML" 2>&1) | grep -q "ERROR"; then
    echo "❌ ERROR: Release data validation failed" >&2
    echo "Restoring backup..." >&2
    mv "${STAGE_YAML}.bak" "$STAGE_YAML"
    exit 1
  fi
  echo "✓ Release data validation passed"
fi
echo ""

# ============================================================================
# Commit
# ============================================================================

echo "Preparing commit..."

# Build rationale from statistics
if [[ "$CVE_COUNT" -gt 0 ]]; then
  RATIONALE="Security release: $CVE_COUNT CVEs, $NON_CVE_COUNT other fixes"
else
  # Get priority breakdown for rationale
  BLOCKER_COUNT=$(jq -r '.statistics.non_cve_blocker' "$TOPICS_JSON")
  CRITICAL_COUNT=$(jq -r '.statistics.non_cve_critical' "$TOPICS_JSON")
  MAJOR_COUNT=$(jq -r '.statistics.non_cve_major' "$TOPICS_JSON")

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
