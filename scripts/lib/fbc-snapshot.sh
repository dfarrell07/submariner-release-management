#!/usr/bin/env bash
# Read a complete Snapshot from stdin. Require finished aggregate conditions and
# completed results for both configured scenarios. Retained BuildPLRInProgress
# markers are only usable with completion evidence and a successful aggregate verdict.
fbc_tests_passed() {
  local version="$1"
  jq -e --arg standard "submariner-fbc-standard-$version" --arg operator "submariner-fbc-operator-$version" '
    def nonempty_string: type == "string" and length > 0;
    def condition($kind; $reason):
      [.status.conditions[]? | select(.type == $kind)] |
      length == 1 and .[0].status == "True" and .[0].reason == $reason;
    type == "object" and
    condition("AppStudioIntegrationStatus"; "Finished") and
    condition("AppStudioTestSucceeded"; "Passed") and
    (.metadata.annotations["test.appstudio.openshift.io/status"] | fromjson |
      type == "array" and length >= 2 and
      all(.[];
        (.scenario | nonempty_string) and
        (.completionTime | nonempty_string) and
        (.status == "TestPassed" or .status == "TestWarning" or .status == "BuildPLRInProgress")) and
      ([.[].scenario] | length == (unique | length)) and
      any(.[]; .scenario == $standard) and any(.[]; .scenario == $operator))
  ' >/dev/null 2>&1
}

# Bundle digest that catalog-<ocp> lists for bundle-v<version> at <ref> (default: main).
# Prints the 64-hex digest. Prints nothing and returns 0 on HTTP 404 (the bundle is not in
# this catalog, so the OCP version does not apply). Returns 1 on any other failure, so a
# transient error is never read as "absent".
# Args: $1=ocp (e.g. 4-21) $2=version (X.Y.Z) $3=ref (branch or 40-hex commit; omit for main)
fbc_catalog_bundle_digest() {
  local ocp="$1" version="$2" ref="${3-main}" file code digest
  [ -n "$ref" ] || return 1   # an empty ref must not silently mean main
  file=$(mktemp) || return 1
  code=$(curl -s --connect-timeout 10 --max-time 30 -o "$file" -w '%{http_code}' \
    "https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/${ref}/catalog-${ocp}/bundles/bundle-v${version}.yaml") || code=000
  case "$code" in
    200)
      digest=$(grep "^image:" "$file" | head -1 | grep -oP 'sha256:\K[a-f0-9]{64}' || true)
      rm -f "$file"
      [ -n "$digest" ] || return 1
      echo "$digest" ;;
    404) rm -f "$file" ;;
    *) rm -f "$file"; return 1 ;;
  esac
}

# GET a GitHub API URL; $2 is an optional token, passed through curl's stdin config.
_fbc_github_get() {
  printf '%s\n' "${2:+header = \"Authorization: Bearer $2\"}" |
    curl --config - -fsS --connect-timeout 10 --max-time 30 "$1"
}

_fbc_github_get_with_retry() {
  # Authenticate when possible to avoid the anonymous rate limit. The header goes
  # through curl's stdin config so the token stays out of the process list.
  local token="${GITHUB_TOKEN:-}" response
  if [ -z "$token" ] && command -v gh >/dev/null 2>&1; then
    token=$(gh auth token 2>/dev/null || true)
  fi
  # A stale or revoked token gets a 401 even for public data, so retry anonymously once.
  response=$(_fbc_github_get "$1" "$token") ||
    { [ -n "$token" ] && response=$(_fbc_github_get "$1" ""); } || return 1
  printf '%s\n' "$response"
}

# Resolve main to a commit SHA for catalog reads and path history.
fbc_main_commit() {
  local repo_url="https://api.github.com/repos/stolostron/submariner-operator-fbc"
  local response
  response=$(_fbc_github_get_with_retry "$repo_url/commits/main") || return 1
  jq -ers '
    select(length == 1) | .[0].sha | strings | select(test("\\A[0-9a-f]{40}\\z"))
  ' <<< "$response" 2>/dev/null
}

# Return the latest commit for each push trigger path at the supplied main SHA.
declare -A _FBC_BUILD_INPUT_COMMITS=()
fbc_latest_build_input_commits() {
  local ocp="$1" main_sha="$3" path key response sha
  local repo_url="https://api.github.com/repos/stolostron/submariner-operator-fbc"
  local -n latest_commits="$2"
  local -a revisions=()
  [[ "$ocp" =~ ^[0-9]+-[0-9]+$ && "$main_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  # Keep these paths in sync with the FBC push PipelineRun's pathChanged filters.
  for path in "catalog-$ocp" "catalog.Dockerfile" ".tekton/images-mirror-set.yaml" \
    ".tekton/submariner-fbc-$ocp-push.yaml" ".tekton/submariner-fbc-$ocp-pull-request.yaml"; do
    key="$main_sha:$path"
    if [ -z "${_FBC_BUILD_INPUT_COMMITS[$key]+x}" ]; then
      response=$(_fbc_github_get_with_retry \
        "$repo_url/commits?sha=$main_sha&path=$path&per_page=1") || return 1
      sha=$(jq -ers '
        select(length == 1 and (.[0] | type == "array")) | .[0] |
        if length == 0 then "" else .[0].sha | strings | select(test("\\A[0-9a-f]{40}\\z")) end
      ' <<< "$response" 2>/dev/null) || return 1
      _FBC_BUILD_INPUT_COMMITS[$key]="$sha"
    fi
    sha="${_FBC_BUILD_INPUT_COMMITS[$key]}"
    [ -z "$sha" ] || revisions+=("$sha")
  done
  # shellcheck disable=SC2034  # Output array belongs to the caller.
  latest_commits=("${revisions[@]}")
}

# Return 0 for ancestry, 1 for non-ancestry, and 2 if the comparison is unavailable.
declare -A _FBC_COMPARISONS=()
_fbc_compare_ancestry() {
  local commit="$1" candidate="$2" key="$1...$2" comparison contains
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 2
  case "${_FBC_COMPARISONS[$key]:-}" in
    yes) return 0 ;;
    no) return 1 ;;
  esac
  comparison=$(_fbc_github_get_with_retry \
    "https://api.github.com/repos/stolostron/submariner-operator-fbc/compare/$key?per_page=1") || return 2
  contains=$(jq -ers --arg commit "$commit" '
    select(length == 1) | .[0] |
    select(.base_commit.sha == $commit and (.merge_base_commit.sha | test("\\A[0-9a-f]{40}\\z"))) |
    select(.status == "ahead" or .status == "identical" or .status == "behind" or .status == "diverged") |
    if .merge_base_commit.sha == $commit and (.status == "ahead" or .status == "identical")
    then "yes" else "no" end
  ' <<< "$comparison" 2>/dev/null) || return 2
  # An unmerged revision can reach main later. Two fixed SHAs cannot change ancestry.
  if [ "$contains" = yes ] || [ "$candidate" != main ]; then
    _FBC_COMPARISONS[$key]="$contains"
  fi
  [ "$contains" = yes ]
}

fbc_revision_contains_commit() {
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] || return 2
  _fbc_compare_ancestry "$2" "$1"
}

# Event names alone cannot establish main-branch provenance: retests can be PRs.
fbc_revision_on_main() {
  _fbc_compare_ancestry "$1" main || return 1
}
