#!/usr/bin/env bash
# Tests for fbc-snapshot.sh and fbc-catalog-update.sh's stage snapshot gate.
# Run: ./scripts/lib/test-fbc-snapshot.sh
#
# fbc_catalog_bundle_digest fetches raw.githubusercontent.com; a stub `curl` on PATH
# stands in for it, so no network is used.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/fbc-snapshot.sh"

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
# Stub curl: writes $STUB_BODY to the -o file, records the URL, prints $STUB_CODE
# (as -w '%{http_code}' would). STUB_CODE=000 simulates a network failure (exit 6).
cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    http*) echo "$1" > "$STUB_URL_FILE"; shift ;;
    *) shift ;;
  esac
done
[ "$STUB_CODE" = "000" ] && exit 6
printf '%s' "${STUB_BODY:-}" > "$out"
printf '%s' "$STUB_CODE"
STUB
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH" STUB_URL_FILE="$TMP/url"

DIGEST=$(printf 'a%.0s' {1..64})
BODY=$'schema: olm.bundle\nname: submariner.v0.23.4\nimage: registry.redhat.io/rhacm2/submariner-operator-bundle@sha256:'"$DIGEST"

digest_of() { # returns "<stdout>|<rc>"
  local out rc=0
  out=$(fbc_catalog_bundle_digest "$@") || rc=$?
  echo "$out|$rc"
}

echo "=== fbc_catalog_bundle_digest Tests ==="

assert_eq "200 -> digest, rc 0" \
  "$(STUB_CODE=200 STUB_BODY="$BODY" digest_of 4-21 0.23.4)" "$DIGEST|0"
assert_eq "404 -> empty (not applicable), rc 0" \
  "$(STUB_CODE=404 digest_of 4-22 0.23.4)" "|0"
assert_eq "429 (rate limit) -> rc 1, never read as absent" \
  "$(STUB_CODE=429 digest_of 4-21 0.23.4)" "|1"
assert_eq "500 -> rc 1" \
  "$(STUB_CODE=500 digest_of 4-21 0.23.4)" "|1"
assert_eq "network failure -> rc 1" \
  "$(STUB_CODE=000 digest_of 4-21 0.23.4)" "|1"
assert_eq "200 without a sha256 image -> rc 1 (malformed)" \
  "$(STUB_CODE=200 STUB_BODY="image: quay.io/x:latest" digest_of 4-21 0.23.4)" "|1"

assert_eq "explicitly empty ref -> rc 1 (never falls back to main)" \
  "$(STUB_CODE=200 STUB_BODY="$BODY" digest_of 4-21 0.23.4 "")" "|1"

STUB_CODE=404 fbc_catalog_bundle_digest 4-21 0.23.4 >/dev/null
assert_eq "default ref is main" \
  "$(cat "$TMP/url")" \
  "https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/main/catalog-4-21/bundles/bundle-v0.23.4.yaml"
REV=$(printf 'b%.0s' {1..40})
STUB_CODE=404 fbc_catalog_bundle_digest 5-0 0.24.1 "$REV" >/dev/null
assert_eq "explicit ref is used" \
  "$(cat "$TMP/url")" \
  "https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/$REV/catalog-5-0/bundles/bundle-v0.24.1.yaml"

echo "=== fbc_revision_on_main Tests ==="

# Separate stub for the GitHub compare call: it reads curl's stdin config, records it, and
# rejects any request carrying an Authorization header when STUB_REJECT_TOKEN=1 (a stale token).
mkdir "$TMP/bin2"
cat > "$TMP/bin2/curl" <<'STUB'
#!/bin/bash
cfg=$(cat)
printf '%s\n' "$cfg" >> "$STUB_CFG_FILE"
printf '%s\n' "$*" >> "$STUB_ARGV_FILE"
if [ "${STUB_REJECT_TOKEN:-}" = 1 ] && [[ "$cfg" == *Authorization* ]]; then exit 22; fi
printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead"}' "$STUB_SHA" "$STUB_SHA"
STUB
chmod +x "$TMP/bin2/curl"
# No ambient credentials: `gh auth token` must not reach the developer's real login.
printf '#!/bin/bash\nexit 1\n' > "$TMP/bin2/gh"
chmod +x "$TMP/bin2/gh"
REV2=$(printf 'c%.0s' {1..40})
on_main() { # $1=token; prints "<rc>|<auth requests>|<token in argv?>"
  : > "$TMP/cfg"; : > "$TMP/argv"
  local rc=0
  ( PATH="$TMP/bin2:$PATH" GITHUB_TOKEN="$1" STUB_SHA="$REV2" STUB_CFG_FILE="$TMP/cfg" STUB_ARGV_FILE="$TMP/argv" \
    bash -c 'source "$0"; declare -A _FBC_MERGED_REVISIONS=(); fbc_revision_on_main "$1"' "$SCRIPT_DIR/fbc-snapshot.sh" "$REV2" ) || rc=$?
  local leaked=0
  [ -z "$1" ] || leaked=$(grep -c -F -- "$1" "$TMP/argv" || true)
  echo "$rc|$(grep -c Authorization "$TMP/cfg" || true)|$leaked"
}
assert_eq "valid token is sent via stdin config, never argv" "$(on_main sekrit-token)" "0|1|0"
assert_eq "no token -> anonymous request succeeds" "$(on_main '')" "0|0|0"
assert_eq "stale token is retried once anonymously" \
  "$(STUB_REJECT_TOKEN=1 on_main sekrit-token)" "0|1|0"
assert_eq "malformed revision -> rc 1" \
  "$( ( source "$SCRIPT_DIR/fbc-snapshot.sh"; fbc_revision_on_main nothex ) >/dev/null 2>&1; echo $? )" "1"

echo "=== fbc_tests_passed Tests ==="

tests_json() { # $1=standard status $2=operator status
  jq -cn --arg standard "$1" --arg operator "$2" '
    {metadata: {annotations: {"test.appstudio.openshift.io/status": ([
      {scenario: "submariner-fbc-standard-4-21", status: $standard, completionTime: "2026-10-12T12:00:00Z"},
      {scenario: "submariner-fbc-operator-4-21", status: $operator, completionTime: "2026-10-12T12:00:00Z"}
    ] | tojson)}}, status: {conditions: [
      {type: "AppStudioIntegrationStatus", status: "True", reason: "Finished"},
      {type: "AppStudioTestSucceeded", status: "True", reason: "Passed"}
    ]}}'
}
passes() { if printf '%s' "$1" | fbc_tests_passed 4-21; then echo pass; else echo reject; fi; }

assert_eq "both TestPassed" "$(passes "$(tests_json TestPassed TestPassed)")" pass
assert_eq "completed warnings accepted" "$(passes "$(tests_json TestWarning TestPassed)")" pass
assert_eq "completed retained standard marker with aggregate pass" "$(passes "$(tests_json BuildPLRInProgress TestPassed)")" pass
assert_eq "completed retained operator marker with aggregate pass" "$(passes "$(tests_json TestPassed BuildPLRInProgress)")" pass
assert_eq "TestFail rejected" "$(passes "$(tests_json TestFail TestPassed)")" reject
assert_eq "InProgress rejected" "$(passes "$(tests_json TestPassed InProgress)")" reject
assert_eq "missing scenario rejected" \
  "$(passes '[{"scenario":"submariner-fbc-operator-4-21","status":"TestPassed"}]')" reject
assert_eq "empty rejected" "$(passes '')" reject

snapshot=$(tests_json TestPassed TestPassed)
for mutation in \
  'del(.status)' \
  'del(.status.conditions[0])' \
  'del(.status.conditions[1])' \
  '.status.conditions[0].status = "False"' \
  '.status.conditions[0].reason = "InProgress"' \
  '.status.conditions[1].status = "False"' \
  '.status.conditions += [.status.conditions[1]]' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] = "invalid"' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | del(.[0].completionTime) | tojson)' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | .[1].completionTime = "" | tojson)' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | .[1].completionTime = 123 | tojson)' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | .[0].scenario = .[1].scenario | tojson)' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | .[0].scenario = "unrelated" | tojson)' \
  '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | . + [.[1]] | tojson)'; do
  assert_eq "reject $mutation" "$(passes "$(jq -c "$mutation" <<< "$snapshot")")" reject
done
markers=$(tests_json BuildPLRInProgress BuildPLRInProgress)
markers=$(jq -c '.metadata.annotations["test.appstudio.openshift.io/status"] |= (fromjson | map(del(.completionTime)) | tojson)' <<< "$markers")
assert_eq "two unfinished markers rejected even with aggregate pass" "$(passes "$markers")" reject
assert_eq "annotation array alone cannot prove completion" \
  "$(passes "$(jq -r '.metadata.annotations["test.appstudio.openshift.io/status"]' <<< "$snapshot")")" reject

echo "=== fbc-catalog-update Stage Snapshot Tests ==="

# Run the real wrapper with all external commands stubbed. No FBC checkout,
# cluster, Jira, GitHub, or git writes are needed to observe make's arguments.
mkdir "$TMP/fbc"
cat > "$TMP/tracker.sh" <<'STUB'
find_release_tracker() { printf '%s' "$CATALOG_TRACKER"; }
get_step() { printf '%s' "$CATALOG_STAGE_DATA"; }
update_step() { :; }
snapshot_step_data() { echo '{}'; }
STUB
export CATALOG_TRACKER=ACM-1 CATALOG_STAGE_DATA='{"data":{"releaseName":"stage-release"}}'
export CATALOG_RELEASE='{"spec":{"snapshot":"snap-staged"},"status":{"conditions":[{"type":"Released","status":"True"}]}}'
export CATALOG_OC_RC=0 CATALOG_MAKE_LOG="$TMP/make.log" CATALOG_OC_LOG="$TMP/oc.log"
run_catalog_update() {
  : > "$CATALOG_MAKE_LOG"; : > "$CATALOG_OC_LOG"
  CATALOG_RC=0
  CATALOG_OUT=$(
    oc() {
      case "$1 $2" in
        "auth can-i") return 0 ;;
        "get release")
          printf '%s\n' "$*" >> "$CATALOG_OC_LOG"
          [ "$CATALOG_OC_RC" = 0 ] || return "$CATALOG_OC_RC"
          case "$*" in
            *jsonpath*) echo True ;; # Original status-only query.
            *) printf '%s' "$CATALOG_RELEASE" ;;
          esac
          ;;
        *) return 1 ;;
      esac
    }
    make() { printf '%s\n' "$*" >> "$CATALOG_MAKE_LOG"; }
    git() {
      case "$1" in
        rev-parse) echo main ;;
        diff|diff-index) return 0 ;;
        *) return 1 ;;
      esac
    }
    gh() { return 1; }
    export -f oc make git gh
    TRACKER_LIB="$TMP/tracker.sh" FBC_REPO="$TMP/fbc" \
      bash "$SCRIPT_DIR/../fbc-catalog-update.sh" 0.99.1 "$@" 2>&1
  ) || CATALOG_RC=$?
}

run_catalog_update
assert_eq "default staged snapshot succeeds" "$CATALOG_RC" 0
assert_eq "default forwards staged snapshot to make" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged\nbuild-catalogs'
assert_eq "stage status and snapshot use one Release read" "$(wc -l < "$CATALOG_OC_LOG" | tr -d ' ')" 1

run_catalog_update --snapshot snap-staged
assert_eq "explicit matching snapshot succeeds" "$CATALOG_RC" 0
assert_eq "explicit matching snapshot reaches make" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged\nbuild-catalogs'

run_catalog_update --snapshot snap-newer
assert_eq "mismatching snapshot fails" "$CATALOG_RC" 1
assert_eq "mismatch stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
assert_eq "mismatch error identifies both snapshots" \
  "$(grep -cF 'Snapshot snap-newer does not match stage release stage-release snapshot snap-staged' <<< "$CATALOG_OUT")" 1

saved_release=$CATALOG_RELEASE
for unreadable in '{"status":{"conditions":[{"type":"Released","status":"True"}]}}' \
  "$(jq '.spec.snapshot = null' <<< "$saved_release")" \
  "$(jq '.spec.snapshot = ""' <<< "$saved_release")"; do
  CATALOG_RELEASE=$unreadable
  run_catalog_update
  assert_eq "unreadable spec.snapshot fails without an override" "$CATALOG_RC" 1
  assert_eq "unreadable spec.snapshot never falls back to latest" "$(cat "$CATALOG_MAKE_LOG")" ""
  run_catalog_update --snapshot snap-staged
  assert_eq "unreadable spec.snapshot fails even with explicit snapshot" "$CATALOG_RC" 1
  assert_eq "unreadable spec.snapshot stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
  assert_eq "unreadable spec.snapshot error names Release and field" \
    "$(grep -cF 'Could not read spec.snapshot from stage release stage-release' <<< "$CATALOG_OUT")" 1
done
CATALOG_RELEASE=$saved_release
CATALOG_OC_RC=1
run_catalog_update
assert_eq "unreadable Release fails" "$CATALOG_RC" 1
assert_eq "unreadable Release stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
CATALOG_OC_RC=0

CATALOG_STAGE_DATA='{"data":{}}'
run_catalog_update
assert_eq "no recorded releaseName keeps warning path" "$CATALOG_RC" 0
assert_eq "no recorded releaseName warns" \
  "$(grep -cF 'no releaseName recorded' <<< "$CATALOG_OUT")" 1
assert_eq "no recorded releaseName leaves snapshot selection to make" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1\nbuild-catalogs'
CATALOG_TRACKER=""
run_catalog_update --snapshot snap-manual
assert_eq "no tracker accepts explicit snapshot" "$CATALOG_RC" 0
assert_eq "no tracker forwards explicit snapshot" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-manual\nbuild-catalogs'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
