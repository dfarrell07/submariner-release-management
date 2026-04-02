#!/bin/bash
# Add release notes to component stage release YAML
#
# Usage: add-release-notes.sh <version>
#
# Arguments:
#   version: Submariner version (e.g., 0.22.1 or 0.22)
#
# Exit codes:
#   0: Success (release notes added and committed)
#   1: Failure (prerequisites, queries, or validation failed)

set -euo pipefail

# ============================================================================
# Parse Arguments
# ============================================================================

VERSION="$1"

if [[ -z "$VERSION" ]]; then
  echo "❌ ERROR: Version required" >&2
  echo "Usage: $0 <version>" >&2
  exit 1
fi

# ============================================================================
# Source Shared Library
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/lib" && pwd)"

# shellcheck source=lib/release-notes-common.sh
source "$LIB_DIR/release-notes-common.sh"

# ============================================================================
# Main Workflow
# ============================================================================

banner "Add Release Notes for $VERSION"

# Phase 1: Collect raw data from Jira and existing releases
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Phase 1: Collect raw data"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
"$SCRIPT_DIR/release-notes/collect.sh" "$VERSION"

if [[ ! -f /tmp/release-notes-data.json ]]; then
  echo "❌ ERROR: Phase 1 failed (no data file)" >&2
  exit 1
fi

echo ""

# Phase 2: Filter and group issues
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Phase 2: Filter and group issues"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
"$SCRIPT_DIR/release-notes/prepare.sh"

if [[ ! -f /tmp/release-notes-topics.json ]]; then
  echo "❌ ERROR: Phase 2 failed (no topics file)" >&2
  exit 1
fi

echo ""

# Phase 3: Auto-apply ALL filtered issues to stage YAML
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Phase 3: Auto-apply release notes"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
"$SCRIPT_DIR/release-notes/auto-apply.sh"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ Release notes workflow complete"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo "  1. Review auto-included issues: git show"
echo "  2. Remove irrelevant issues: git commit --amend"
echo "  3. Push when satisfied: git push"
