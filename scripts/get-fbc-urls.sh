#!/bin/bash
# Get FBC catalog URLs from Release objects for QE sharing
#
# Usage: get-fbc-urls.sh <version> [--ocp 4.XX] [--raw-url]
#
# Arguments:
#   version:     Submariner version (e.g., 0.24.0 or 0.24)
#
# Options:
#   --ocp 4.XX:  Single OCP version (default: all 4.16 through 4.21)
#   --raw-url:   Print only the quay.io fbc_fragment URL (one per line)
#
# Extracts snapshot URLs, pipeline run URLs, and quay.io catalog images
# from succeeded FBC Release objects matching the given Submariner version.
#
# Exit codes:
#   0: Success (URLs extracted for at least one OCP version)
#   1: Failure (bad arguments, no releases found)
#   2: Not authenticated to OpenShift cluster

set -euo pipefail

# ━━━ CONSTANTS ━━━

readonly KONFLUX_UI="https://konflux-ui.apps.kflux-prd-rh02.0fk9.p1.openshiftapps.com"
readonly NAMESPACE="submariner-tenant"
readonly ALL_OCP_VERSIONS=(16 17 18 19 20 21)

# ━━━ GLOBAL VARIABLES ━━━

VERSION=""
RAW_URL=false
OCP_FILTER=""

# ━━━ HELPERS ━━━

die() {
  echo "❌ ERROR: $1" >&2
  [ -n "${2:-}" ] && echo "$2" >&2
  exit 1
}

# ━━━ PREREQUISITES ━━━

check_prerequisites() {
  local MISSING_TOOLS=()

  command -v oc &>/dev/null || MISSING_TOOLS+=("oc")

  if [ "${#MISSING_TOOLS[@]}" -gt 0 ]; then
    die "Missing required tools: ${MISSING_TOOLS[*]}"
  fi

  if ! oc whoami &>/dev/null; then
    echo "❌ ERROR: Not logged into OpenShift cluster" >&2
    echo "Run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/" >&2
    exit 2
  fi

  if ! $RAW_URL; then
    echo "✓ Authenticated as: $(oc whoami)"
  fi
}

# ━━━ ARGUMENT PARSING ━━━

parse_arguments() {
  local VERSION_ARG=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --raw-url) RAW_URL=true; shift ;;
      --ocp)
        [ $# -lt 2 ] && die "--ocp requires a value (e.g., --ocp 4.21)"
        OCP_FILTER="$2"; shift 2 ;;
      -*)  die "Unknown option: $1" "Usage: $0 <version> [--ocp 4.XX] [--raw-url]" ;;
      *)
        if [ -z "$VERSION_ARG" ]; then
          VERSION_ARG="$1"
        else
          die "Unexpected argument: $1" "Usage: $0 <version> [--ocp 4.XX] [--raw-url]"
        fi
        shift
        ;;
    esac
  done

  if [ -z "$VERSION_ARG" ]; then
    echo "Usage: $0 <version> [--ocp 4.XX] [--raw-url]"
    echo "Example: $0 0.24.0"
    echo "Example: $0 0.24.0 --ocp 4.21 --raw-url"
    exit 1
  fi

  # Accept X.Y or X.Y.Z
  if [[ "$VERSION_ARG" =~ ^[0-9]+\.[0-9]+$ ]]; then
    VERSION="${VERSION_ARG}.0"
  elif [[ "$VERSION_ARG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    VERSION="$VERSION_ARG"
  else
    die "Invalid version format: $VERSION_ARG" "Expected: X.Y or X.Y.Z (e.g., 0.24 or 0.24.0)"
  fi

  if [ -n "$OCP_FILTER" ]; then
    # Normalize: accept 4.21 or 4-21, store minor version number
    local V_NUM="${OCP_FILTER#4.}"
    V_NUM="${V_NUM#4-}"
    local VALID=false
    for V in "${ALL_OCP_VERSIONS[@]}"; do
      [ "$V_NUM" = "$V" ] && VALID=true
    done
    $VALID || die "Invalid OCP version: $OCP_FILTER" \
      "Valid versions: 4.16, 4.17, 4.18, 4.19, 4.20, 4.21"
    OCP_FILTER="$V_NUM"
  fi
}

# ━━━ VERSION MATCHING ━━━

# Check if a release was built from a commit that added the requested version.
# Uses the PaC sha-title annotation which contains the git commit title
# (e.g., "Add bundle v0.24.0 to catalog").
release_matches_version() {
  local RELEASE="$1"
  local SHA_TITLE
  SHA_TITLE=$(oc get release "$RELEASE" -n "$NAMESPACE" \
    -o jsonpath='{.metadata.annotations.pac\.test\.appstudio\.openshift\.io/sha-title}' 2>/dev/null)
  echo "$SHA_TITLE" | head -1 | grep -q "v${VERSION}"
}

# ━━━ URL EXTRACTION ━━━

get_urls() {
  local FOUND=0
  local MISSING=()
  local VERSIONS=("${ALL_OCP_VERSIONS[@]}")

  if [ -n "$OCP_FILTER" ]; then
    VERSIONS=("$OCP_FILTER")
  fi

  if ! $RAW_URL; then
    echo "=== FBC Release URLs for Submariner $VERSION ==="
    echo ""
  fi

  for V in "${VERSIONS[@]}"; do
    # Get all succeeded releases for this OCP version (newest last)
    local RELEASES
    RELEASES=$(oc get releases -n "$NAMESPACE" --no-headers 2>/dev/null \
      | grep "submariner-fbc-4-${V}-.*Succeeded" \
      | awk '{print $1}' || true)

    if [ -z "$RELEASES" ]; then
      MISSING+=("4.$V")
      continue
    fi

    # Walk backwards (newest first) to find matching release
    local MATCH=""
    while IFS= read -r REL; do
      if release_matches_version "$REL"; then
        MATCH="$REL"
        break
      fi
    done <<< "$(echo "$RELEASES" | tac)"

    if [ -z "$MATCH" ]; then
      MISSING+=("4.$V")
      continue
    fi

    local FBC_FRAG
    FBC_FRAG=$(oc get release "$MATCH" -n "$NAMESPACE" -o jsonpath='{.status.artifacts.components[0].fbc_fragment}')

    if $RAW_URL; then
      echo "$FBC_FRAG"
    else
      local SNAPSHOT PLR_FULL PLR
      SNAPSHOT=$(oc get release "$MATCH" -n "$NAMESPACE" -o jsonpath='{.spec.snapshot}')
      PLR_FULL=$(oc get release "$MATCH" -n "$NAMESPACE" -o jsonpath='{.status.managedProcessing.pipelineRun}')
      PLR="${PLR_FULL##*/}"

      echo "${KONFLUX_UI}/ns/${NAMESPACE}/applications/submariner-fbc-4-${V}/snapshots/${SNAPSHOT}"
      echo "${KONFLUX_UI}/ns/rhtap-releng-tenant/applications/submariner-fbc-4-${V}/pipelineruns/${PLR}?releaseName=${MATCH}"
      echo "$FBC_FRAG"
      echo ""
    fi

    FOUND=$((FOUND + 1))
  done

  if ! $RAW_URL; then
    if [ ${#MISSING[@]} -gt 0 ]; then
      echo "---"
      echo "⚠ No $VERSION release found for: ${MISSING[*]}"
      echo ""
    fi
    echo "Found $FOUND/${#VERSIONS[@]} OCP versions"
  fi

  [ "$FOUND" -gt 0 ] || die "No succeeded FBC releases found for Submariner $VERSION"
}

# ━━━ MAIN ━━━

main() {
  parse_arguments "$@"
  check_prerequisites
  get_urls
}

main "$@"
