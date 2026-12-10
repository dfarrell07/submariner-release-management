#!/usr/bin/env bash
# Tests for fbc-snapshot.sh, verify-fbc-release.sh and fbc-catalog-update.sh's stage snapshot gate.
# Run: ./scripts/lib/test-fbc-snapshot.sh
#
# Stub the external commands on PATH so no network is used.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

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
    bash -c 'source "$0"; fbc_revision_on_main "$1"' "$SCRIPT_DIR/fbc-snapshot.sh" "$REV2" ) || rc=$?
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
mkdir -p "$TMP/fbc" "$TMP/management/scripts" "$TMP/management/releases/0.99/stage"
cp "$SCRIPT_DIR/../fbc-catalog-update.sh" "$TMP/management/scripts/"
ln -s "$SCRIPT_DIR" "$TMP/management/scripts/lib"
cat > "$TMP/tracker.sh" <<'STUB'
find_release_tracker() {
  echo "$1" >> "$CATALOG_TRACKER_LOG"
  if [ "$1" = 0.99.1 ]; then printf '%s' "$CATALOG_TRACKER"; fi
  return "$CATALOG_TRACKER_RC"
}
get_step() { printf '%s' "$CATALOG_STAGE_DATA"; return "$CATALOG_STAGE_RC"; }
update_step() { echo "$2 $3" >> "$CATALOG_TRACKER_LOG"; }
snapshot_step_data() { echo '{}'; }
STUB
stage_name=submariner-0-99-1-stage-20261012-02
stage_dir="$TMP/management/releases/0.99/stage"
stage_yaml="$stage_dir/$stage_name.yaml"
printf 'metadata:\n  name: %s\nspec:\n  snapshot: snap-staged\n' "$stage_name" > "$stage_yaml"
export CATALOG_TRACKER=ACM-1 CATALOG_STAGE_DATA="{\"data\":{\"releaseName\":\"$stage_name\"}}"
export CATALOG_TRACKER_LOG="$TMP/tracker.log"
export CATALOG_TRACKER_RC=0 CATALOG_STAGE_RC=0
export CATALOG_RELEASE='{"spec":{"snapshot":"snap-staged"},"status":{"conditions":[{"type":"Released","status":"True"}]}}'
export CATALOG_OC_RC=0 CATALOG_MAKE_LOG="$TMP/make.log" CATALOG_OC_LOG="$TMP/oc.log"
catalog_snapshot() {  # <event-type> <bundle digest character> [repository[:tag]]
  local digest
  digest=$(printf "$2%.0s" {1..64})
  jq -cn --arg event "$1" --arg image "${3:-quay.io/test/bundle}@sha256:$digest" '
    {metadata: {labels: {"pac.test.appstudio.openshift.io/event-type": $event}},
     spec: {components: [{name: "submariner-bundle-0-99", containerImage: $image}]}}'
}
export CATALOG_SNAP_STAGED CATALOG_SNAP_SAME CATALOG_SNAP_NEWER
CATALOG_SNAP_STAGED=$(catalog_snapshot push a)
CATALOG_SNAP_SAME=$(catalog_snapshot push a)
CATALOG_SNAP_NEWER=$(catalog_snapshot push b)
run_catalog_update() {
  : > "$CATALOG_MAKE_LOG"; : > "$CATALOG_OC_LOG"
  : > "$CATALOG_TRACKER_LOG"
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
        "get snapshot")
          case "$3" in
            snap-staged) printf '%s' "$CATALOG_SNAP_STAGED" ;;
            snap-same-bundle|snap-manual) printf '%s' "$CATALOG_SNAP_SAME" ;;
            snap-newer) printf '%s' "$CATALOG_SNAP_NEWER" ;;
            *) return 1 ;;
          esac
          ;;
        *) return 1 ;;
      esac
    }
    make() {
      printf '%s\n' "$*" >> "$CATALOG_MAKE_LOG"
      if [ "$1" = update-bundle ]; then return "${CATALOG_UPDATE_RC:-0}"; fi
    }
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
      bash "$TMP/management/scripts/fbc-catalog-update.sh" "${CATALOG_VERSION:-0.99.1}" "$@" 2>&1
  ) || CATALOG_RC=$?
}

run_catalog_update
assert_eq "default staged snapshot succeeds" "$CATALOG_RC" 0
assert_eq "default forwards staged snapshot to make" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged\nbuild-catalogs'
assert_eq "stage status and snapshot use one Release read" "$(wc -l < "$CATALOG_OC_LOG" | tr -d ' ')" 1

run_catalog_update --snapshot snap-staged --replace 0.99.0
assert_eq "explicit matching snapshot succeeds" "$CATALOG_RC" 0
assert_eq "explicit matching snapshot and --replace reach the updater" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged REPLACE=0.99.0\nbuild-catalogs'

CATALOG_UPDATE_RC=2 run_catalog_update --replace 0.99.0
assert_eq "failed update-bundle keeps its status and stops before build-catalogs" \
  "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" "2:update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged REPLACE=0.99.0"
assert_eq "snapshot rejection hint names the staged bundle" \
  "$(grep -ciF "if the snapshot was rejected, pass another passing push snapshot with the staged bundle quay.io/test/bundle@sha256:$DIGEST" <<< "$CATALOG_OUT")" 1
assert_eq "failed update-bundle retry preserves --replace" \
  "$(grep -cF 'scripts/fbc-catalog-update.sh 0.99.1 --snapshot <push snapshot> --replace 0.99.0' <<< "$CATALOG_OUT")" 1

run_catalog_update --snapshot snap-newer
assert_eq "mismatching snapshot fails" "$CATALOG_RC" 1
assert_eq "mismatch stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
assert_eq "mismatch error identifies both snapshots" \
  "$(grep -cF "Snapshot snap-newer does not match stage release $stage_name snapshot snap-staged" <<< "$CATALOG_OUT")" 1

CATALOG_VERSION=v0.99.1 run_catalog_update --snapshot snap-newer
assert_eq "v prefix still enforces the staged bundle" "$CATALOG_RC:$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:0.99.1:"
CATALOG_VERSION=v0.99.1 run_catalog_update
assert_eq "v prefix forwards the normalized version and staged snapshot" "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" \
  $'0:update-bundle VERSION=0.99.1 SNAPSHOT=snap-staged\nbuild-catalogs'
for invalid in 0.99 vv0.99.1 0.99.1-rc1 0x99x1; do
  CATALOG_VERSION="$invalid" run_catalog_update --snapshot snap-newer
  assert_eq "invalid $invalid stops before tracker lookup and make" \
    "$CATALOG_RC:$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1::"
done

mv "$stage_yaml" "$TMP/stage.yaml"
run_catalog_update
assert_eq "missing local stage asks to update the checkout before any write" \
  "$CATALOG_RC:$(grep -ci 'update the checkout' <<< "$CATALOG_OUT"):$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:1:0.99.1:"
touch "$stage_dir/submariner-0-99-1-stage-20261012-01.yaml" "$stage_dir/submariner-0-99-10-stage-20261014-01.yaml"
run_catalog_update
assert_eq "older local stage asks to update the checkout before any write" \
  "$CATALOG_RC:$(grep -ci 'update the checkout' <<< "$CATALOG_OUT"):$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:1:0.99.1:"
for field in "$stage_name" snap-staged; do
  sed "s/$field/other/" "$TMP/stage.yaml" > "$stage_yaml"
  run_catalog_update
  assert_eq "local stage with mismatched $field asks to update the checkout before any write" \
    "$CATALOG_RC:$(grep -ci 'update the checkout' <<< "$CATALOG_OUT"):$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:1:0.99.1:"
done
mv "$TMP/stage.yaml" "$stage_yaml"
run_catalog_update
assert_eq "matching local stage allows the recorded release" "$CATALOG_RC" 0
for invalid in submariner-0-99-10-stage-20261012-02 submariner-0-99-1-prod-20261012-02; do
  CATALOG_STAGE_DATA="{\"data\":{\"releaseName\":\"$invalid\"}}" run_catalog_update --snapshot snap-staged
  assert_eq "wrong recorded release $invalid stops before make" "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" "1:"
  assert_eq "wrong release identifies the record and how to correct it" \
    "$(grep -cF "$invalid" <<< "$CATALOG_OUT"):$(grep -cF 'autorelease.sh 0.99.1 --complete componentStage' <<< "$CATALOG_OUT")" "1:1"
done
later_stage=submariner-0-99-1-stage-20261012-03
touch -t 202610110000 "$stage_dir/$later_stage.yaml"
run_catalog_update --snapshot snap-same-bundle
assert_eq "later stage filename with older mtime blocks the catalog update" "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" "1:"
assert_eq "later stage error names both releases and gives the re-record command" \
  "$(grep -cF "$stage_name" <<< "$CATALOG_OUT"):$(grep -cF "$later_stage" <<< "$CATALOG_OUT"):$(grep -cF 'autorelease.sh 0.99.1 --complete componentStage' <<< "$CATALOG_OUT")" "1:1:1"
rm "$stage_dir/$later_stage.yaml"

run_catalog_update --snapshot snap-same-bundle
assert_eq "snapshot with the staged bundle succeeds" "$CATALOG_RC" 0
assert_eq "snapshot with the staged bundle reaches make" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-same-bundle\nbuild-catalogs'

run_catalog_update --snapshot snap-missing
assert_eq "unreadable explicit snapshot fails" "$CATALOG_RC" 1
assert_eq "unreadable explicit snapshot stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""

saved_staged=$CATALOG_SNAP_STAGED
CATALOG_SNAP_STAGED=$(catalog_snapshot push a registry.example:5000/team/bundle:stage)
CATALOG_SNAP_SAME=$(catalog_snapshot push a registry.example:5000/team/bundle:push) run_catalog_update --snapshot snap-same-bundle
assert_eq "tag differences preserve repository and digest identity" "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" \
  $'0:update-bundle VERSION=0.99.1 SNAPSHOT=snap-same-bundle\nbuild-catalogs'
CATALOG_SNAP_SAME=$(catalog_snapshot push a registry.example:5000/team/bundle) run_catalog_update --snapshot snap-same-bundle
assert_eq "untagged reference matches a tagged stage" "$CATALOG_RC" 0
for repo in registry.example:5001/team/bundle registry.example:5000/other/bundle; do
  CATALOG_SNAP_SAME=$(catalog_snapshot push a "$repo:stage") run_catalog_update --snapshot snap-same-bundle
  assert_eq "different repository $repo fails with the same digest" "$CATALOG_RC:$(cat "$CATALOG_MAKE_LOG")" "1:"
done
CATALOG_SNAP_STAGED=$(catalog_snapshot retest-all-comment a)
run_catalog_update --replace 0.99.0
assert_eq "retest stage snapshot stops by default" "$CATALOG_RC" 1
assert_eq "retest stage snapshot stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
assert_eq "retest stop asks for a push snapshot with the staged bundle" \
  "$(grep -cF "passing push snapshot with the staged bundle quay.io/test/bundle@sha256:" <<< "$CATALOG_OUT")" 1
assert_eq "retest stop preserves --replace in the retry and gives the completion command" \
  "$(grep -cF 'scripts/fbc-catalog-update.sh 0.99.1 --snapshot <push snapshot> --replace 0.99.0' <<< "$CATALOG_OUT"):$(grep -cF 'autorelease.sh 0.99.1 --complete fbcCatalogUpdate' <<< "$CATALOG_OUT")" "1:1"
run_catalog_update --snapshot snap-same-bundle
assert_eq "retest stage accepts a push snapshot with its bundle" "$CATALOG_RC" 0
assert_eq "retest stage forwards the push snapshot" "$(cat "$CATALOG_MAKE_LOG")" \
  $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-same-bundle\nbuild-catalogs'
CATALOG_SNAP_STAGED='{"spec":{"components":[]}}'
run_catalog_update
assert_eq "stage snapshot without a bundle fails" "$CATALOG_RC" 1
assert_eq "stage snapshot without a bundle stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
CATALOG_SNAP_STAGED=$saved_staged

saved_release=$CATALOG_RELEASE
CATALOG_RELEASE=$(jq '.status.conditions[0].status = "False"' <<< "$saved_release") run_catalog_update
assert_eq "Released=False stops before Jira and make" \
  "$CATALOG_RC:$(grep -cF 'status: False' <<< "$CATALOG_OUT"):$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:1:0.99.1:"
sed -i.bak 's/snap-staged/snap-gone/' "$stage_yaml"
CATALOG_RELEASE=$(jq '.spec.snapshot = "snap-gone"' <<< "$saved_release") run_catalog_update --snapshot snap-same-bundle
assert_eq "unreadable stage snapshot gives access and garbage-collection recovery" \
  "$CATALOG_RC:$(grep -ci 'access' <<< "$CATALOG_OUT"):$(grep -ci 'garbage-collected.*re-stage' <<< "$CATALOG_OUT"):$(grep -cF 'autorelease.sh 0.99.1 --complete componentStage' <<< "$CATALOG_OUT")" "1:1:1:1"
sed -i.bak 's/snap-gone/snap-staged/' "$stage_yaml"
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
    "$(grep -cF "Could not read spec.snapshot from stage release $stage_name" <<< "$CATALOG_OUT")" 1
done
CATALOG_RELEASE=$saved_release
CATALOG_OC_RC=1
run_catalog_update
assert_eq "unreadable Release fails" "$CATALOG_RC" 1
assert_eq "unreadable Release stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
CATALOG_OC_RC=0

check_missing_stage_snapshot() {
  local reason="$1"
  SNAPSHOT=snap-env run_catalog_update
  assert_eq "$reason stops without explicit snapshot" "$CATALOG_RC" 1
  assert_eq "$reason stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
  assert_eq "$reason explains the failure and asks for a reviewed snapshot" \
    "$(grep -Fc "$reason" <<< "$CATALOG_OUT"):$(grep -Fc 'Pass --snapshot <reviewed component snapshot>' <<< "$CATALOG_OUT")" 1:1
  run_catalog_update --snapshot snap-manual
  assert_eq "$reason accepts explicit snapshot" "$CATALOG_RC" 0
  assert_eq "$reason forwards explicit snapshot" "$(cat "$CATALOG_MAKE_LOG")" \
    $'update-bundle VERSION=0.99.1 SNAPSHOT=snap-manual\nbuild-catalogs'
  assert_eq "$reason without a confirmed stage release skips the Release read" "$(cat "$CATALOG_OC_LOG")" ""
}

check_failed_stage_lookup() {
  local reason="$1"
  run_catalog_update --snapshot snap-manual
  assert_eq "$reason stops even with explicit snapshot" "$CATALOG_RC" 1
  assert_eq "$reason stops before make" "$(cat "$CATALOG_MAKE_LOG")" ""
  assert_eq "$reason explains the failure" "$(grep -Fc "$reason" <<< "$CATALOG_OUT")" 1
}

CATALOG_TRACKER='' CATALOG_TRACKER_RC=2 check_failed_stage_lookup "Could not look up release tracker"
CATALOG_STAGE_DATA='' CATALOG_STAGE_RC=1 check_failed_stage_lookup "Could not read componentStage"
CATALOG_STAGE_DATA='{"data":"unreadable"}' check_failed_stage_lookup "Could not read componentStage"
CATALOG_STAGE_DATA='{"data":{}}' check_missing_stage_snapshot "no releaseName recorded"
CATALOG_STAGE_DATA='' check_missing_stage_snapshot "no releaseName recorded"
CATALOG_TRACKER='' check_missing_stage_snapshot "No release tracker found"
for stage_data in "$CATALOG_STAGE_DATA" '{"data":{}}'; do
  CATALOG_STAGE_DATA="$stage_data" CATALOG_SNAP_SAME=$(catalog_snapshot pull_request a) run_catalog_update --snapshot snap-same-bundle
  assert_eq "explicit non-push snapshot with stage data $stage_data stops before Jira and make" \
    "$CATALOG_RC:$(cat "$CATALOG_TRACKER_LOG"):$(cat "$CATALOG_MAKE_LOG")" "1:0.99.1:"
done
APP=submariner-fbc-4-21
REPO=https://github.com/stolostron/submariner-operator-fbc
OLD=$(printf 'a%.0s' {1..40})
NEW="$REV"
MAIN_SHA=$(printf 'd%.0s' {1..40})

echo "=== fbc_latest_build_input_commits Tests ==="

assert_eq "build-input lookup avoids Bash 4.3 namerefs" \
  "$(declare -f fbc_latest_build_input_commits | grep -c 'local -n ' || true)" 0

build_input_commits() (
  _fbc_github_get_with_retry() {
    printf '%s\n' "${1##*/submariner-operator-fbc/}" >> "$TMP/build-input-calls"
    if [[ "$1" == */commits/main ]]; then
      printf '{"sha":"%s"}\n' "$MAIN_SHA"
      return
    fi
    local path="${1#*&path=}"
    path="${path%&per_page=1}"
    case "$path" in
      catalog-4-21) printf '[{"sha":"%s"}]\n' "$NEW" ;;
      catalog-4-22) printf '[{"sha":"%s"}]\n' "$REV2" ;;
      catalog.Dockerfile) printf '[{"sha":"%s"}]\n' "$OLD" ;;
      *) printf '[]\n' ;;
    esac
  }
  local ocp main_sha
  local -a inputs=()
  main_sha=$(fbc_main_commit) || return 1
  for ocp in 4-21 4-22 4-21; do
    fbc_latest_build_input_commits "$ocp" inputs "$main_sha" || return 1
    printf '%s\n' "${inputs[*]}"
  done
)
assert_eq "each OCP gets its own catalog commit and the shared build input" \
  "$(build_input_commits)" "$(printf '%s\n' "$NEW $OLD" "$REV2 $OLD" "$NEW $OLD")"
assert_eq "main resolves once and all build inputs are looked up once at the pinned SHA" \
  "$(cat "$TMP/build-input-calls")" \
  "$(printf '%s\n' commits/main
    for path in catalog-4-21 catalog.Dockerfile .tekton/images-mirror-set.yaml \
      .tekton/submariner-fbc-4-21-push.yaml .tekton/submariner-fbc-4-21-pull-request.yaml \
      catalog-4-22 .tekton/submariner-fbc-4-22-push.yaml .tekton/submariner-fbc-4-22-pull-request.yaml; do
      printf 'commits?sha=%s&path=%s&per_page=1\n' "$MAIN_SHA" "$path"
    done)"

echo "=== verify-fbc-release.sh Build Input Tests ==="

make_snapshot() {
  jq -c --arg app "$APP" --arg repo "$REPO" --arg revision "$1" --arg suffix "$2" \
    --arg time "$3" --arg digest "$DIGEST" '
    .metadata += {name: ($app + "-" + $suffix), creationTimestamp: $time, labels: {
      "pac.test.appstudio.openshift.io/event-type": "push",
      "pac.test.appstudio.openshift.io/original-prname": ($app + "-on-push")
    }} |
    .spec = {application: $app, components: [{name: $app, source: {git: {revision: $revision, url: $repo}},
      containerImage: ("quay.io/redhat-user-workloads/submariner-tenant/" + $app + "@sha256:" + $digest)}]}
  ' <<< "$snapshot"
}
old_snapshot=$(make_snapshot "$OLD" old 2026-10-13T12:00:00Z)
new_snapshot=$(make_snapshot "$NEW" new 2026-10-13T11:00:00Z)
older_snapshot=$(make_snapshot "$OLD" older 2026-10-13T10:00:00Z)
bundle="$TMP/bundle-v0.24.1.yaml"
printf 'image: registry.redhat.io/example/bundle@sha256:%s\nrelatedImages:\n' "$DIGEST" > "$bundle"
for name in submariner-{operator,gateway,globalnet,routeagent,lighthouse-agent,lighthouse-coredns} nettest-rhel9; do
  printf -- '- image: quay.io/example/%s@sha256:%s\n  name: %s\n' "$name" "$DIGEST" "$name" >> "$bundle"
done

mkdir "$TMP/verify-bin"
cp "$TMP/bin2/gh" "$TMP/verify-bin/gh"
cat > "$TMP/verify-bin/curl" <<'STUB'
#!/bin/bash
case "${!#}" in
  https://raw.githubusercontent.com/stolostron/submariner-operator-fbc/*)
    url=${!#}
    printf 'raw/%s\n' "${url##*/submariner-operator-fbc/}" >> "$STUB_CALLS"
    case "$url" in
      */catalog-4-21/bundles/bundle-v0.24.1.yaml) cat "$STUB_BUNDLE" > "$3"; printf 200 ;;
      */catalog-template.yaml) printf 'name: submariner.v0.24.1\nimage: quay.io/example/bundle@sha256:%s\n' "$STUB_DIGEST" ;;
      *) exit 22 ;;
    esac ;;
  https://raw.githubusercontent.com/submariner-io/submariner-operator/*/bundle/manifests/submariner.clusterserviceversion.yaml)
    cat "$STUB_BUNDLE" ;;
  https://api.github.com/repos/stolostron/submariner-operator-fbc/*)
    cat >/dev/null
    url=${!#}
    printf '%s\n' "${url##*/submariner-operator-fbc/}" >> "$STUB_CALLS"
    if [[ -n "${STUB_CHANGED_PATH:-}" && "$url" == *"commits?sha=$STUB_MAIN_SHA&path="*"&per_page=1" ]]; then
      sha=$STUB_OLD
      if [[ "$url" == *"&path=$STUB_CHANGED_PATH&per_page=1" ]]; then sha=$STUB_NEW; fi
      printf '[{"sha":"%s"}]\n' "$sha"
      exit 0
    fi
    if [[ "${STUB_FAILURE:-}" == empty && "$url" == *"commits?sha=$STUB_MAIN_SHA&path="*"&per_page=1" ]]; then
      printf '[]\n'
      exit 0
    fi
    case "$url" in
      */commits/main)
        case "${STUB_FAILURE:-}" in
          main) exit 22 ;;
          main-short) printf '{"sha":"%s"}\n' "${STUB_MAIN_SHA%?}" ;;
          main-malformed) printf '{"sha":"%sg"}\n' "${STUB_MAIN_SHA%?}" ;;
          *) printf '{"sha":"%s"}\n' "$STUB_MAIN_SHA" ;;
        esac ;;
      *"commits?sha=$STUB_MAIN_SHA&path=catalog-4-21&per_page=1")
        case "${STUB_FAILURE:-}" in
          commits) exit 22 ;;
          malformed) printf '[{}]\n' ;;
          *) printf '[{"sha":"%s"}]\n' "$STUB_NEW" ;;
        esac ;;
      *"commits?sha=$STUB_MAIN_SHA&path=.tekton/images-mirror-set.yaml&per_page=1"|*"commits?sha=$STUB_MAIN_SHA&path=catalog.Dockerfile&per_page=1")
        printf '[{"sha":"%s"}]\n' "$STUB_OLD" ;;
      *"commits?sha=$STUB_MAIN_SHA&path=.tekton/submariner-fbc-4-21-push.yaml&per_page=1"|*"commits?sha=$STUB_MAIN_SHA&path=.tekton/submariner-fbc-4-21-pull-request.yaml&per_page=1")
        printf '[]\n' ;;
      *"compare/$STUB_NEW...$STUB_OLD?per_page=1")
        [ "${STUB_FAILURE:-}" != compare ] || exit 22
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"behind"}\n' "$STUB_NEW" "$STUB_OLD" ;;
      *"compare/$STUB_NEW...$STUB_NEW?per_page=1")
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"identical"}\n' "$STUB_NEW" "$STUB_NEW" ;;
      *"compare/$STUB_OLD...$STUB_NEW?per_page=1"|*"compare/$STUB_OLD...main?per_page=1"|*"compare/$STUB_OLD...$STUB_MAIN_SHA?per_page=1")
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead"}\n' "$STUB_OLD" "$STUB_OLD" ;;
      *"compare/$STUB_NEW...main?per_page=1")
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead"}\n' "$STUB_NEW" "$STUB_NEW" ;;
      *"compare/$STUB_NEW...$STUB_MAIN_SHA?per_page=1")
        [ "${STUB_FAILURE:-}" != pinned-compare ] || exit 22
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead"}\n' "$STUB_NEW" "$STUB_NEW" ;;
      *"compare/$STUB_LATER...$STUB_MAIN_SHA?per_page=1")
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"behind"}\n' "$STUB_LATER" "$STUB_MAIN_SHA" ;;
      *"compare/$STUB_NEW...$STUB_LATER?per_page=1"|*"compare/$STUB_OLD...$STUB_LATER?per_page=1"|*"compare/$STUB_LATER...main?per_page=1")
        base=${url##*/compare/}; base=${base%%...*}
        printf '{"base_commit":{"sha":"%s"},"merge_base_commit":{"sha":"%s"},"status":"ahead"}\n' "$base" "$base" ;;
      *) exit 22 ;;
    esac ;;
  *) exit 22 ;;
esac
STUB
cat > "$TMP/verify-bin/oc" <<'STUB'
#!/bin/bash
case "$1 $2" in
  'get snapshots') cat "$STUB_SNAPSHOTS" ;;
  'image extract') cp "$STUB_BUNDLE" "${5#*:}" ;;
  *) exit 1 ;;
esac
STUB
cat > "$TMP/verify-bin/skopeo" <<'STUB'
#!/bin/bash
[[ "$2" == docker://quay.io/* ]] || exit 1
printf '{"Labels":{"org.opencontainers.image.revision":"%s"}}\n' "$STUB_OLD"
STUB
chmod +x "$TMP/verify-bin/"*

verify() {
  printf '%s\n' "$@" | jq -s '{items: .}' > "$TMP/snapshots"
  : > "$TMP/calls"
  VERIFY_RC=0
  PATH="$TMP/verify-bin:$PATH" GITHUB_TOKEN='' FBC_OCP_VERSIONS=4-21 \
    FBC_EXPECTED_COMMIT="${EXPECTED_COMMIT:-}" FBC_EXPECTED_SNAPSHOTS="${EXPECTED_SNAPSHOTS:-}" \
    STUB_MAIN_SHA="$MAIN_SHA" STUB_LATER="$REV2" STUB_DIGEST="$DIGEST" \
    STUB_NEW="$NEW" STUB_OLD="$OLD" STUB_BUNDLE="$bundle" STUB_CALLS="$TMP/calls" STUB_SNAPSHOTS="$TMP/snapshots" \
    "$SCRIPT_DIR/../verify-fbc-release.sh" 0.24.1 > "$TMP/result" 2> "$TMP/stderr" || VERIFY_RC=$?
}
selected_snapshot() { jq -r '.snapshots["4-21"]' "$TMP/result"; }

verify "$older_snapshot" "$old_snapshot" "$new_snapshot"
assert_eq "out-of-order builds select the snapshot of the latest catalog commit" \
  "$VERIFY_RC:$(selected_snapshot)" "0:$APP-new"
assert_eq "main resolves before the first raw catalog request" \
  "$(head -n 2 "$TMP/calls")" \
  "$(printf '%s\n' commits/main "raw/$MAIN_SHA/catalog-4-21/bundles/bundle-v0.24.1.yaml")"
assert_eq "catalog and fallback template use the same resolved main SHA" \
  "$(grep '^raw/' "$TMP/calls" || true)" \
  "$(printf 'raw/%s/%s\n' "$MAIN_SHA" catalog-4-21/bundles/bundle-v0.24.1.yaml "$MAIN_SHA" catalog-template.yaml)"
assert_eq "main resolves only once for raw reads and path history" "$(grep -xc 'commits/main' "$TMP/calls" || true)" 1
assert_eq "each build input is looked up once" "$(grep -c '^commits?' "$TMP/calls" || true)" 5
assert_eq "compare calls skip identical commits and reuse duplicate input results" \
  "$(grep '^compare/' "$TMP/calls" || true)" \
  "$(printf '%s\n' "compare/$NEW...$OLD?per_page=1" "compare/$OLD...$NEW?per_page=1" "compare/$NEW...$MAIN_SHA?per_page=1")"

manual_snapshot=$(make_snapshot "$NEW" manual 2026-10-14T11:00:00Z |
  jq -c '.metadata.labels["submariner.io/manual-assemble"] = ""')
for commit in "" "$NEW"; do
  EXPECTED_COMMIT="$commit" verify "$new_snapshot" "$manual_snapshot"
  assert_eq "automatic selection with commit '$commit' skips the manual-assemble label" "$VERIFY_RC:$(selected_snapshot)" "0:$APP-new"
done

later_snapshot=$(make_snapshot "$REV2" later 2026-10-15T11:00:00Z)
retest_snapshot=$(make_snapshot "$NEW" retest 2026-10-14T11:00:00Z |
  jq -c '.metadata.labels["pac.test.appstudio.openshift.io/event-type"] = "retest-all-comment"')
verify "$new_snapshot" "$retest_snapshot" "$later_snapshot"
assert_eq "merged push-pipeline retest wins over the older push and the build after pinned main" \
  "$VERIFY_RC:$(selected_snapshot)" "0:$APP-retest"

unfinished_snapshot=$(jq -c '.status = {}' <<< "$old_snapshot")
verify "$new_snapshot" "$unfinished_snapshot"
assert_eq "unfinished snapshot is skipped before comparing revisions" \
  "$VERIFY_RC:$(selected_snapshot):$(grep -c '^compare/' "$TMP/calls" || true)" "0:$APP-new:2"

verify "$old_snapshot" "$older_snapshot"
assert_eq "only stale snapshots -> rc 1" "$VERIFY_RC" 1
assert_eq "only stale snapshots report the missing commit" \
  "$(grep '^ERROR:' "$TMP/stderr" || true)" \
  "ERROR: No passing push-pipeline snapshot for OCP 4-21 includes main's latest catalog change ($NEW). Check the push build and its tests for unfinished or failed runs, or set FBC_EXPECTED_COMMIT to a reviewed merged commit."
assert_eq "a stale comparison is reused across snapshots of the same revision" \
  "$(grep -c '^compare/' "$TMP/calls" || true)" 1

for path in catalog-4-21 catalog.Dockerfile .tekton/images-mirror-set.yaml \
  .tekton/submariner-fbc-4-21-push.yaml .tekton/submariner-fbc-4-21-pull-request.yaml; do
  STUB_CHANGED_PATH="$path" verify "$old_snapshot"
  assert_eq "a snapshot missing only the latest $path change is refused" \
    "$VERIFY_RC:$(grep -cF "latest catalog change ($NEW)" "$TMP/stderr")" "1:1"
done

verify "$(jq -c '.status = {}' <<< "$new_snapshot")"
assert_eq "current build with unfinished tests asks the operator to check the build and tests" \
  "$VERIFY_RC:$(grep -cF 'Check the push build and its tests for unfinished or failed runs' "$TMP/stderr")" "1:1"

STUB_FAILURE=empty verify "$old_snapshot" "$new_snapshot"
assert_eq "empty build input history -> rc 1" "$VERIFY_RC" 1
assert_eq "empty build input history names the catalog and main commit" \
  "$(grep '^ERROR:' "$TMP/stderr" || true)" \
  "ERROR: No FBC build input commits found for catalog-4-21 at main commit $MAIN_SHA."
assert_eq "empty build input history selects no snapshot" "$(cat "$TMP/result")" ""

for failure in main main-short main-malformed commits compare pinned-compare malformed; do
  STUB_FAILURE="$failure" verify "$old_snapshot" "$new_snapshot"
  assert_eq "$failure lookup failure -> rc 1" "$VERIFY_RC" 1
  if [[ "$failure" == main* ]]; then
    assert_eq "$failure lookup failure is reported" "$(grep '^ERROR:' "$TMP/stderr" || true)" \
      "ERROR: Cannot resolve FBC main. Retry with GitHub access, or set FBC_EXPECTED_COMMIT to a reviewed merged commit."
    assert_eq "$failure stops after one main lookup" "$(cat "$TMP/calls")" commits/main
  else
    assert_eq "$failure lookup failure is reported" "$(grep '^ERROR:' "$TMP/stderr" || true)" \
      "ERROR: Cannot read the latest FBC catalog commits for OCP 4-21. Retry with GitHub access, or set FBC_EXPECTED_COMMIT to a reviewed merged commit."
  fi
done

EXPECTED_COMMIT="$OLD" verify "$old_snapshot" "$new_snapshot"
assert_eq "expected commit selects the pinned revision" "$VERIFY_RC:$(selected_snapshot)" "0:$APP-old"
# Bash 4.4+ accepts the unguarded empty array here, masking the nounset failure.
assert_eq "expected commit can iterate zero build inputs on older Bash" \
  "$(grep -cF 'in "${BUILD_INPUT_COMMITS[@]}"' "$SCRIPT_DIR/../verify-fbc-release.sh")" 0
assert_eq "expected commit pins raw reads and uses only the existing provenance lookup" "$(cat "$TMP/calls")" \
  "$(printf '%s\n' "raw/$OLD/catalog-4-21/bundles/bundle-v0.24.1.yaml" "compare/$OLD...main?per_page=1" "raw/$OLD/catalog-template.yaml")"

pr_snapshot=$(make_snapshot "$OLD" pr 2026-10-15T12:00:00Z |
  jq -c '.metadata.labels["pac.test.appstudio.openshift.io/original-prname"] = (.spec.application + "-on-pull-request")')
passing_snapshot=$(make_snapshot "$OLD" passing 2026-10-13T11:00:00Z)
EXPECTED_COMMIT="$OLD" verify "$older_snapshot" "$passing_snapshot" "$unfinished_snapshot" "$pr_snapshot" "$new_snapshot"
assert_eq "expected commit selects the newest passing push build across unfinished and PR builds" \
  "$VERIFY_RC:$(selected_snapshot)" "0:$APP-passing"
EXPECTED_COMMIT="$OLD" verify "$unfinished_snapshot"
assert_eq "expected commit keeps the unfinished tests diagnostic" \
  "$VERIFY_RC:$(grep -cF 'Snapshot 4-21 tests are not finished and successful' "$TMP/stderr")" "1:1"
EXPECTED_COMMIT="$OLD" verify "$pr_snapshot"
assert_eq "expected commit keeps the PR pipeline diagnostic" \
  "$VERIFY_RC:$(grep -cF 'Snapshot 4-21 is not the push pipeline' "$TMP/stderr")" "1:1"
EXPECTED_COMMIT="$OLD" verify "$new_snapshot"
assert_eq "expected commit keeps the absent snapshot diagnostic" \
  "$VERIFY_RC:$(grep -cF 'Active catalog 4-21 contains the bundle but has no snapshot' "$TMP/stderr")" "1:1"

EXPECTED_SNAPSHOTS="{\"4-21\":\"$APP-older\"}" verify "$older_snapshot" "$new_snapshot" "$old_snapshot"
assert_eq "expected snapshot selects the exact stage snapshot after main moves" \
  "$VERIFY_RC:$(selected_snapshot)" "0:$APP-older"
assert_eq "expected snapshot pins raw reads without path-history lookups" "$(cat "$TMP/calls")" \
  "$(printf '%s\n' commits/main "raw/$MAIN_SHA/catalog-4-21/bundles/bundle-v0.24.1.yaml" \
    "compare/$OLD...$MAIN_SHA?per_page=1" "raw/$MAIN_SHA/catalog-template.yaml")"
EXPECTED_SNAPSHOTS="{\"4-21\":\"$APP-later\"}" verify "$new_snapshot" "$later_snapshot"
assert_eq "exact snapshot merged after the catalog ref is refused" "$VERIFY_RC:$(cat "$TMP/result")" "1:"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
