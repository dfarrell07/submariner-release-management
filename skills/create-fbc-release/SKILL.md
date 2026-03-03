---
name: create-fbc-release
description: Create FBC releases for all OCP versions (stage or prod) with comprehensive verification
version: 1.0.0
argument-hint: "<version> [--stage|--prod]"
user-invocable: true
allowed-tools: Bash, Read, Write
---

# Create FBC Releases

Automates Step 12 (FBC stage releases) and Step 17 (FBC prod releases) of the Submariner release workflow.

**What it does:**

- Verifies GitHub catalog consistency (all 6 OCP versions)
- Verifies FBC snapshots (event type, tests, bundle SHAs)
- Verifies component SHAs across 10 sources (operator repo, registry bundle, FBC GitHub, 6 snapshots)
- Generates 6 Release YAMLs (one per OCP version: 4-16 through 4-21)
- Validates YAMLs with make test-remote
- Automatically commits with descriptive message

**Usage:**

```bash
/create-fbc-release 0.22.1 --stage   # Create stage releases
/create-fbc-release 0.22.1 --prod    # Create prod releases
/create-fbc-release 0.22 --stage     # Auto-detects latest patch version
/create-fbc-release 0.22             # Defaults to stage
```

**Prerequisites:**

- oc login (required for snapshot queries)
- Step 10 complete (component stage release)
- Step 11 complete (FBC catalog updated)
- FBC snapshots rebuilt (~15-30 min after Step 11)

**Arguments:** $ARGUMENTS

---

## Step 0: Prerequisites Check

```bash
#!/bin/bash
set -euo pipefail

MISSING_TOOLS=()

command -v oc &>/dev/null || MISSING_TOOLS+=("oc")
command -v jq &>/dev/null || MISSING_TOOLS+=("jq")
command -v curl &>/dev/null || MISSING_TOOLS+=("curl")
command -v git &>/dev/null || MISSING_TOOLS+=("git")

if [ "${#MISSING_TOOLS[@]}" -gt 0 ]; then
  echo "❌ ERROR: Missing required tools: ${MISSING_TOOLS[*]}"
  echo ""
  echo "Installation instructions:"
  for tool in "${MISSING_TOOLS[@]}"; do
    case "$tool" in
      oc) echo "  oc: https://docs.openshift.com/container-platform/latest/cli_reference/openshift_cli/getting-started-cli.html" ;;
      jq) echo "  jq: https://jqlang.github.io/jq/download/" ;;
      curl) echo "  curl: included in most systems" ;;
      git) echo "  git: https://git-scm.com/downloads" ;;
    esac
  done
  exit 1
fi

# Check bash version
BASH_MAJOR=$(bash -c 'echo ${BASH_VERSINFO[0]}' 2>/dev/null)
if [ -z "$BASH_MAJOR" ]; then
  BASH_MAJOR=$(bash --version 2>/dev/null | head -1 | sed -nE 's/.*version ([0-9]+).*/\1/p')
fi

if [ -z "$BASH_MAJOR" ] || [ "$BASH_MAJOR" -lt 4 ]; then
  BASH_VER=$(bash --version 2>/dev/null | head -1 || echo "unknown")
  echo "❌ ERROR: bash 4.0+ required (current: $BASH_VER)"
  echo "This script uses associative arrays (declare -A) which require bash 4.0+."
  echo ""
  echo "macOS users: brew install bash"
  exit 1
fi

# Check oc authentication
if ! oc whoami &>/dev/null; then
  echo ""
  echo "============================================"
  echo "ERROR: Not authenticated with Konflux"
  echo "============================================"
  echo "This skill requires oc authentication."
  echo "Run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/"
  echo ""
  exit 1
fi

echo "✓ Prerequisites verified: bash 4.0+, oc, jq, curl, git"
echo "✓ Authenticated with Konflux as: $(oc whoami)"
```

---

## Step 1: Parse Arguments and Detect Repository

```bash
#!/bin/bash
# Parse arguments (version, --stage/--prod - order-independent)

read -r ARG1 ARG2 REST <<<"$ARGUMENTS"

if [ -n "$REST" ]; then
  echo "❌ ERROR: Too many arguments"
  echo "Usage: /create-fbc-release <version> [--stage|--prod]"
  exit 1
fi

VERSION=""
RELEASE_TYPE="stage"  # default

for arg in "$ARG1" "$ARG2"; do
  [ -z "$arg" ] && continue

  case "$arg" in
    --stage|--prod)
      RELEASE_TYPE="${arg#--}"
      ;;
    [0-9].[0-9]|[0-9].[0-9].[0-9]|[0-9].[0-9][0-9]|[0-9].[0-9][0-9].[0-9]|[0-9].[0-9][0-9].[0-9][0-9])
      VERSION="$arg"
      ;;
    *)
      echo "❌ ERROR: Unknown argument: $arg"
      echo "Usage: /create-fbc-release <version> [--stage|--prod]"
      echo "Example: /create-fbc-release 0.22.1 --stage"
      exit 1
      ;;
  esac
done

if [ -z "$VERSION" ]; then
  echo "❌ ERROR: Version required"
  echo "Usage: /create-fbc-release <version> [--stage|--prod]"
  echo "Example: /create-fbc-release 0.22.1 --stage"
  exit 1
fi

# Validate version format
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+ ]]; then
  echo "❌ ERROR: Invalid version format: $VERSION"
  echo "Expected: 0.Y or 0.Y.Z (e.g., 0.22 or 0.22.1)"
  exit 1
fi

# Extract major.minor
MAJOR_MINOR=$(echo "$VERSION" | grep -oP '^\d+\.\d+')

echo ""
echo "============================================"
echo "FBC $RELEASE_TYPE Release Creation"
echo "============================================"
echo "Version: $VERSION"
echo "Release type: $RELEASE_TYPE"
echo ""

# Find git repository root (allows running from anywhere in repo)
GIT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -z "$GIT_ROOT" ]; then
  echo "❌ ERROR: Not in a git repository"
  exit 1
fi

# Set up paths relative to git root
SCRIPTS_DIR="$GIT_ROOT/scripts"
RELEASES_DIR="$GIT_ROOT/releases"

# Verify this is the correct repository by checking for required scripts
if [ ! -x "$SCRIPTS_DIR/verify-fbc-snapshots.sh" ] || \
   [ ! -x "$SCRIPTS_DIR/generate-fbc-release.sh" ] || \
   [ ! -x "$SCRIPTS_DIR/verify-component-shas.sh" ]; then
  echo "❌ ERROR: Required helper scripts not found"
  echo "This skill requires the submariner-release-management repository"
  echo "Looked in: $SCRIPTS_DIR"
  exit 1
fi

echo "Repository root: $GIT_ROOT"
echo ""

# Check git status (working tree should be clean)
if ! git diff-index --quiet HEAD -- 2>/dev/null; then
  echo "⚠️  WARNING: Working tree has uncommitted changes"
  echo "Proceeding anyway - you can review changes before pushing"
  echo ""
fi
```

---

## Step 2: Verify Snapshots

```bash
#!/bin/bash
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 1/4: Verifying FBC snapshots"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Call verify-fbc-snapshots.sh using absolute path
SNAPSHOTS_JSON=$("$SCRIPTS_DIR/verify-fbc-snapshots.sh" "$VERSION" 2>&1)
VERIFY_EXIT=$?

if [ $VERIFY_EXIT -ne 0 ]; then
  echo "$SNAPSHOTS_JSON"
  echo ""
  echo "❌ Snapshot verification failed"
  exit 1
fi

# Extract status from JSON (last line should be JSON)
SNAPSHOTS_RESULT=$(echo "$SNAPSHOTS_JSON" | tail -1)

# Show verification output (stderr from script)
echo "$SNAPSHOTS_JSON" | head -n -1

# Parse JSON to verify status
STATUS=$(echo "$SNAPSHOTS_RESULT" | jq -r '.status' 2>/dev/null || echo "invalid")
if [ "$STATUS" != "pass" ]; then
  echo "❌ Snapshot verification failed (invalid JSON output)"
  exit 1
fi

echo ""
```

---

## Step 3: Verify Component SHAs

```bash
#!/bin/bash
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 2/4: Verifying component SHAs"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Call verify-component-shas.sh using absolute path
COMPONENT_JSON=$("$SCRIPTS_DIR/verify-component-shas.sh" "$VERSION" "$SNAPSHOTS_RESULT" 2>&1)
VERIFY_EXIT=$?

if [ $VERIFY_EXIT -ne 0 ]; then
  echo "$COMPONENT_JSON"
  echo ""
  echo "❌ Component SHA verification failed"
  exit 1
fi

# Extract status from JSON (last line should be JSON)
COMPONENT_RESULT=$(echo "$COMPONENT_JSON" | tail -1)

# Show verification output (stderr from script)
echo "$COMPONENT_JSON" | head -n -1

# Parse JSON to verify status
STATUS=$(echo "$COMPONENT_RESULT" | jq -r '.status' 2>/dev/null || echo "invalid")
if [ "$STATUS" != "pass" ]; then
  echo "❌ Component SHA verification failed (invalid JSON output)"
  exit 1
fi

echo ""
```

---

## Step 4: Generate YAMLs

```bash
#!/bin/bash
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 3/4: Generating Release YAMLs"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Get release date
RELEASE_DATE=$(date +%Y%m%d)

# Generate YAML for each OCP version
declare -a CREATED_FILES

# Change to git root so generate script can use relative paths
cd "$GIT_ROOT" || exit 1

for OCP_VERSION in 16 17 18 19 20 21; do
  # Get snapshot name from JSON
  SNAPSHOT=$(echo "$SNAPSHOTS_RESULT" | jq -r ".snapshots[\"4-${OCP_VERSION}\"]")

  echo "Generating 4-${OCP_VERSION} release..."

  # Call generate-fbc-release.sh using absolute path
  YAML_FILE=$("$SCRIPTS_DIR/generate-fbc-release.sh" "4-${OCP_VERSION}" "$SNAPSHOT" "$RELEASE_TYPE" "$RELEASE_DATE")
  GENERATE_EXIT=$?

  if [ $GENERATE_EXIT -ne 0 ]; then
    echo "❌ Failed to generate YAML for 4-${OCP_VERSION}"
    exit 1
  fi

  echo "  ✓ Created: $YAML_FILE"
  CREATED_FILES+=("$YAML_FILE")
done

echo ""
echo "✓ Created 6 FBC ${RELEASE_TYPE} Release YAMLs"
```

---

## Step 5: Validate YAMLs

```bash
#!/bin/bash
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Step 4/4: Validating Release YAMLs"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

VALIDATION_FAILED=0

for YAML_FILE in "${CREATED_FILES[@]}"; do
  echo "Validating $(basename "$YAML_FILE")..."

  # Run make test-remote from git root using -C flag
  if make -C "$GIT_ROOT" test-remote FILE="$YAML_FILE" >/dev/null 2>&1; then
    echo "  ✓ Validation passed"
  else
    echo "  ✗ Validation failed"
    ((VALIDATION_FAILED++))
  fi
done

if [ $VALIDATION_FAILED -gt 0 ]; then
  echo ""
  echo "❌ $VALIDATION_FAILED YAML(s) failed validation"
  echo "Run 'make -C $GIT_ROOT test-remote FILE=<yaml>' for details"
  exit 1
fi

echo ""
echo "✓ All YAMLs passed validation"
```

---

## Step 6: Commit

```bash
#!/bin/bash
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Creating commit"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Stage all created files using absolute path
git add "$RELEASES_DIR/fbc/" || {
  echo "❌ ERROR: Failed to stage files"
  exit 1
}

# Show what's being committed
echo "Files to commit:"
git status --short | grep "^A" | sed 's/^A  /  /'
echo ""

# Create commit message
COMMIT_MSG="Add FBC ${RELEASE_TYPE} releases for $VERSION

Generated 6 Release CRs (OCP 4-16 through 4-21) with:
- Verified GitHub catalog consistency
- Verified FBC snapshots (push events, tests passed)
- Verified component SHAs across all sources
- Validated with make test-remote

Release type: ${RELEASE_TYPE}
Date: ${RELEASE_DATE}"

# Create commit
git commit -s -m "$COMMIT_MSG" || {
  echo "❌ ERROR: Failed to create commit"
  exit 1
}

COMMIT_HASH=$(git rev-parse --short HEAD)

echo "✓ Commit created: $COMMIT_HASH"
echo ""

# Show commit details
git show --stat --no-patch

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "SUCCESS - FBC ${RELEASE_TYPE} releases created"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo ""
echo "1. Review changes:"
echo "   git show"
echo ""
echo "2. Push commit:"
echo "   git push origin \$(git rev-parse --abbrev-ref HEAD)"
echo ""
echo "3. Apply releases to cluster:"
for YAML_FILE in "${CREATED_FILES[@]}"; do
  YAML_NAME=$(basename "$YAML_FILE" .yaml)
  echo "   make apply FILE=$YAML_FILE"
  echo "   make watch NAME=$YAML_NAME"
done
echo ""
echo "To undo this commit:"
echo "   git reset HEAD~1"
echo ""
```
