---
name: get-fbc-urls
description: Get FBC catalog URLs from Release objects for QE sharing
version: 1.0.0
argument-hint: "<version> [--ocp 4.XX] [--raw-url]"
user-invocable: true
allowed-tools: Bash
---

# Get FBC URLs

Extracts FBC catalog URLs from succeeded Release objects on the Konflux cluster. Outputs snapshot links,
pipeline run links, and quay.io catalog images for all OCP versions — ready to share with QE.

```bash
/get-fbc-urls 0.24.0                    # All OCP versions, full output
/get-fbc-urls 0.24.0 --ocp 4.21         # Single OCP version
/get-fbc-urls 0.24.0 --raw-url          # quay.io URLs only (for automation)
/get-fbc-urls 0.24.0 --ocp 4.21 --raw-url  # Single version, URL only
make get-fbc-urls VERSION=0.24.0        # Via make target
make get-fbc-urls VERSION=0.24.0 OCP=4.21 RAW_URL=1
```

**Requirements:** `oc login`

**Arguments:** $ARGUMENTS

---

```bash
#!/bin/bash
set -euo pipefail

# Find git repository root
GIT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -z "$GIT_ROOT" ]; then
  echo "❌ Not in a git repository"
  exit 1
fi

# Verify orchestrator script exists
if [ ! -x "$GIT_ROOT/scripts/get-fbc-urls.sh" ]; then
  echo "❌ Orchestrator script not found: scripts/get-fbc-urls.sh"
  exit 1
fi

# Delegate to orchestrator (passes all arguments)
exec "$GIT_ROOT/scripts/get-fbc-urls.sh" $ARGUMENTS
```
