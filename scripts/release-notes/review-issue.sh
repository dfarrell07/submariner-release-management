#!/bin/bash
# Review a single Jira issue for release notes inclusion
# Uses Claude Code to look up the issue and evaluate it
# Args: ISSUE_KEY VERSION STAGE_YAML ACM_VERSION
set -euo pipefail

if [[ $# -lt 4 ]]; then
  echo "Usage: $0 ISSUE_KEY VERSION STAGE_YAML ACM_VERSION" >&2
  exit 1
fi

export ISSUE_KEY="$1"
export VERSION="$2"
export STAGE_YAML="$3"
# $4 (ACM_VERSION) reserved for future use
export VERSION_MAJOR_MINOR="${VERSION%.*}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROMPT_TEMPLATE="$SCRIPT_DIR/review-prompt.md"

if [[ ! -f "$PROMPT_TEMPLATE" ]]; then
  echo "❌ ERROR: Prompt template not found: $PROMPT_TEMPLATE" >&2
  exit 1
fi

# Build prompt from template
PROMPT=$(envsubst < "$PROMPT_TEMPLATE")

# Invoke Claude in non-interactive mode
OUTPUT=$(claude -p "$PROMPT" \
  --print \
  --model sonnet \
  --allowedTools "Bash" \
  --dangerously-skip-permissions \
  2>&1) || true

# Extract and display result
if echo "$OUTPUT" | grep -q "^KEEP:"; then
  REASON=$(echo "$OUTPUT" | grep "^KEEP:" | head -1)
  echo "  ✓ KEEP  $ISSUE_KEY - ${REASON#KEEP: }"
elif echo "$OUTPUT" | grep -q "^REMOVE:"; then
  REASON=$(echo "$OUTPUT" | grep "^REMOVE:" | head -1)
  echo "  ✗ REMOVE $ISSUE_KEY - ${REASON#REMOVE: }"
else
  # Agent didn't output expected format — assume keep (err on inclusion)
  echo "  ? KEEP  $ISSUE_KEY - agent output unclear, keeping by default"
fi
