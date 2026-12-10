#!/usr/bin/env bash
# Offline tests for the host-neutral release-note review contract.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REVIEW_SCRIPT="$SCRIPT_DIR/review.sh"
TEST_ROOT=$(cd "$(mktemp -d)" && pwd -P) # canonical: macOS /var is a symlink to /private/var
trap 'rm -rf "$TEST_ROOT"' EXIT

while IFS= read -r git_env; do
  unset "$git_env"
done < <(git rev-parse --local-env-vars)

PASS=0
FAIL=0

pass() {
  echo "  ✓ $1"
  PASS=$((PASS + 1))
}

fail() {
  echo "  ✗ $1" >&2
  FAIL=$((FAIL + 1))
}

assert_eq() {
  local label=$1 actual=$2 expected=$3
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (got '$actual', expected '$expected')"
  fi
}

assert_contains() {
  local label=$1 text=$2 expected=$3
  if [[ "$text" == *"$expected"* ]]; then
    pass "$label"
  else
    fail "$label (missing '$expected')"
  fi
}

make_tools() {
  local bin=$1
  mkdir -p "$bin"
  cat > "$bin/acli" <<'EOF'
#!/bin/bash
if [[ " $* " == *" workitem search "* ]]; then
  if [[ -n ${COLLECT_NON_CVE_KEY:-} && "$*" == *'labels not in (Security, SecurityTracking)'* ]]; then
    printf '[{"key":"%s"}]\n' "$COLLECT_NON_CVE_KEY"
  else
    echo '[]'
  fi
  exit 0
fi
cat <<JSON
{
  "fields": {
    "summary": "Fix gateway reconnect handling",
    "status": {"name": "Resolved"},
    "resolution": {"name": "Done"},
    "resolutiondate": "2026-01-15",
    "components": [{"name": "Multicluster Networking"}],
    "labels": [],
    "fixVersions": [],
    "issuelinks": [],
    "description": {"type": "doc", "content": [{"type": "text", "text": "Reconnect gateway after transient failure"}]},
    "comment": {"comments": []}
  }
}
JSON
EOF
  cat > "$bin/gh" <<'EOF'
#!/bin/bash
if [[ ${1:-} == search ]]; then
  echo '[]'
else
  echo '{}'
fi
EOF
  chmod +x "$bin/acli" "$bin/gh"
}

new_fixture() {
  local name=$1
  shift
  local root="$TEST_ROOT/$name/repo"
  local stage="$root/releases/0.23/stage/submariner-0-23-1-stage-test.yaml"
  local data="$TEST_ROOT/$name/data.json"
  local tools="$TEST_ROOT/$name/bin"
  local home="$TEST_ROOT/$name/home"
  local tmp="$TEST_ROOT/$name/tmp"
  mkdir -p "$(dirname "$stage")" "$home" "$tmp"
  make_tools "$tools"

  {
    echo 'apiVersion: appstudio.redhat.com/v1alpha1'
    echo 'kind: Release'
    echo 'spec:'
    echo '  data:'
    echo '    releaseNotes:'
    echo '      issues:'
    if [[ $# -eq 0 ]]; then
      echo '        fixed: []'
    else
      echo '        fixed:'
    fi
    local key
    for key in "$@"; do
      printf '          - id: %s\n' "$key"
    done
  } > "$stage"

  jq -n \
    --arg version 0.23.1 \
    --arg stage_yaml "$stage" \
    '{metadata:{version:$version, stage_yaml:$stage_yaml},
      cve_issues:[{issue_key:"ACM-100"}], excluded_cve_issues:[]}' > "$data"

  git init -q -b main "$root"
  git -C "$root" config user.name 'Release Review Test'
  git -C "$root" config user.email test@example.invalid
  git -C "$root" config core.hooksPath /dev/null
  git -C "$root" config commit.gpgsign false
  git -C "$root" add -A
  git -C "$root" commit -qm base

  printf '%s\t%s\t%s\t%s\t%s\n' "$root" "$stage" "$data" "$tools" "$tmp"
}

prepare_run() {
  local root=$1 stage=$2 data=$3 tools=$4 tmp=$5
  local legacy=${6:-false}
  local output run_dir
  local -a mode=(prepare)
  [[ "$legacy" == false ]] || mode=()
  output=$(cd "$root" && \
    HOME="$TEST_ROOT/fake-home" \
    PATH="$tools:$PATH" \
    TMPDIR="$tmp" \
    RELEASE_NOTES_DATA="$data" \
    "$REVIEW_SCRIPT" "${mode[@]}" 0.23.1 --stage-yaml "$stage")
  run_dir=$(sed -n 's/^REVIEW_RUN_DIR=//p' <<< "$output")
  [[ -n "$run_dir" && -f "$run_dir/manifest.json" ]] || {
    echo "prepare failed to report a valid run directory: $output" >&2
    return 1
  }
  printf '%s\n' "$run_dir"
}

write_decision() {
  local run_dir=$1 key=$2 decision=$3 reason=$4 recorded_key=${5:-$2}
  jq -n \
    --arg issue_key "$recorded_key" \
    --arg decision "$decision" \
    --arg reason "$reason" \
    '{issue_key:$issue_key, decision:$decision, reason:$reason}' \
    > "$run_dir/decisions/$key.json"
}

issue_count() {
  local stage=$1 key=$2
  ISSUE_KEY="$key" yq eval \
    '[.spec.data.releaseNotes.issues.fixed[]? | select(.id == strenv(ISSUE_KEY))] | length' \
    "$stage"
}

echo "=== Collection detail reads ==="
IFS=$'\t' read -r repo_collect stage_collect data_collect tools_collect tmp_collect < <(
  new_fixture collect
)
rm "$data_collect"
yq eval -i '.spec.snapshot = "test-snapshot"' "$stage_collect"
cat > "$tools_collect/oc" <<'EOF'
#!/bin/bash
echo '{"spec":{"components":[{"name":"submariner-bundle-0-23","containerImage":"quay.io/test/bundle@sha256:2222"}]}}'
EOF
cat > "$tools_collect/skopeo" <<'EOF'
#!/bin/bash
echo '{"Labels":{"build-date":"2026-01-15T00:00:00Z"}}'
EOF
chmod +x "$tools_collect/oc" "$tools_collect/skopeo"
cat > "$tools_collect/acli" <<'EOF'
#!/bin/bash
if [[ "$3" == search ]]; then
  case "$*" in
    *'labels in (Security)'*)
      if [[ ${COLLECT_NO_CVES:-} == true ]]; then
        echo '[]'
      else
        echo '[{"key":"ACM-101"},{"key":"ACM-102"}]'
      fi ;;
    *'labels not in (Security, SecurityTracking)'*) echo '[{"key":"ACM-201"},{"key":"ACM-202"}]' ;;
    *) echo '[]' ;;
  esac
  exit 0
fi
[[ "$4" != "${COLLECT_FAIL_KEY:-}" ]] || exit 1
if [[ "$4" == "${COLLECT_RESPONSE_KEY:-}" ]]; then
  echo "$COLLECT_RESPONSE"
  exit 0
fi
labels='[]'
if [[ "$4" == ACM-10* ]]; then
  labels='["Security","CVE-2026-10001","pscomponent:rhacm2/submariner-operator-bundle"]'
fi
cat <<JSON
{"fields": {
  "summary": "Fix gateway reconnect handling",
  "status": {"name": "Resolved"},
  "resolution": {"name": "Done"},
  "resolutiondate": "2026-01-15",
  "created": "2026-01-01",
  "components": [{"name": "Multicluster Networking"}],
  "labels": $labels,
  "issuelinks": []
}}
JSON
EOF

# Fail after an eligible issue in each loop to catch partial output writes.
for failed_key in ACM-102 ACM-202; do
  collect_rc=0
  collect_output=$(cd "$repo_collect" && \
    PATH="$tools_collect:$PATH" TMPDIR="$tmp_collect" RELEASE_NOTES_DATA="$data_collect" \
    COLLECT_FAIL_KEY="$failed_key" \
    "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$stage_collect" 2>&1) || collect_rc=$?
  assert_eq "$failed_key detail failure aborts collection" "$collect_rc" 1
  assert_contains "$failed_key detail failure has an explicit error" "$collect_output" \
    "ERROR: $failed_key: Failed to fetch details"
  if [[ ! -e "$data_collect" ]]; then
    pass "$failed_key detail failure writes no output"
  else
    fail "$failed_key detail failure writes no output"
    rm "$data_collect"
  fi
done

while read -r key response expected_rc; do
  collect_rc=0
  collect_output=$(cd "$repo_collect" && \
    PATH="$tools_collect:$PATH" RELEASE_NOTES_DATA="$data_collect" COLLECT_RESPONSE_KEY="$key" COLLECT_RESPONSE="$response" \
    "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$stage_collect" 2>&1) || collect_rc=$?
  assert_eq "$key with $response returns $expected_rc" "$collect_rc" "$expected_rc"
  if [[ "$expected_rc" == 1 ]]; then
    assert_contains "$key partial response is retried" "$collect_output" "Jira view failed for $key, retrying"
    assert_contains "$key partial response reports the key after retry" "$collect_output" "Jira view failed for '$key' after 2 attempts"
  fi
done <<'EOF'
ACM-202 {"error":"unavailable"} 1
ACM-202 {"fields":{}} 1
ACM-102 {"fields":{}} 1
ACM-202 {"fields":{"components":{},"labels":[]}} 1
ACM-102 {"fields":{"components":[],"labels":{}}} 1
ACM-202 {"fields":{"components":[]}} 0
ACM-102 {"fields":{"labels":[]}} 0
EOF

collect_rc=0
collect_output=$(cd "$repo_collect" && \
  PATH="$tools_collect:$PATH" TMPDIR="$tmp_collect" RELEASE_NOTES_DATA="$data_collect" \
  "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$stage_collect" 2>&1) || collect_rc=$?
assert_eq 'successful detail reads complete collection' "$collect_rc" 0
assert_eq 'successful detail reads retain every eligible CVE issue' \
  "$(jq -r '[.cve_issues[].issue_key] | join(",")' "$data_collect")" 'ACM-101,ACM-102'
assert_eq 'successful detail reads retain every eligible ordinary issue' \
  "$(jq -r '[.non_cve_issues[].issue_key] | join(",")' "$data_collect")" 'ACM-201,ACM-202'

echo "=== Bundle CVE trackers ==="
assert_eq 'bundle tracker maps to the bundle component' \
  "$(source "$SCRIPT_DIR/../lib/release-notes-common.sh" && map_component_name rhacm2/submariner-operator-bundle 0-23)" \
  submariner-bundle-0-23

echo "=== Portable timestamps ==="
# Same answers as GNU date -u -d for build-date labels and Jira created times.
for case in 2026-12-03=1796256000 2026-12-03T12:00:00=1796299200 2026-11-30T12:00:00Z=1796040000 \
  2026-12-03T07:00:00.000-0500=1796299200 2026-12-03T07:00:00+05:30=1796261400; do
  assert_eq "iso_epoch ${case%%=*}" \
    "$(source "$SCRIPT_DIR/../lib/release-notes-common.sh" && iso_epoch "${case%%=*}")" "${case#*=}"
done
for bad in '' 2026-02-30 2026-12-99T12:00:00Z 2026-02-30T12:00:00Z 2026-12-03T24:00:00Z \
  2026-12-03T12:00:00-2500 2026-12-03T12:00:00+0960 not-a-time; do
  rc=0
  (source "$SCRIPT_DIR/../lib/release-notes-common.sh" && iso_epoch "$bad") >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then pass "iso_epoch rejects '$bad'"; else fail "iso_epoch rejects '$bad'"; fi
done

echo "=== CVE fix verification ==="
# Stubs for oc, skopeo and oras: a multi-arch gateway image and a single-arch
# bundle image, each with a Clair report that does not list the CVE, listed the
# way oras 1.3 ("referrers") and older ("manifests") print it.
verify_dir="$TEST_ROOT/verify"
mkdir -p "$verify_dir/bin"
cat > "$verify_dir/bin/oc" <<'EOF'
#!/bin/bash
[[ " $* " == *" -o json "* ]] || exit 0
cat <<JSON
{"spec": {"components": [
  {"name": "submariner-gateway-0-23", "containerImage": "quay.io/test/gateway@sha256:1111"},
  {"name": "submariner-bundle-0-23", "containerImage": "quay.io/test/bundle@sha256:2222"}]}}
JSON
EOF
cat > "$verify_dir/bin/skopeo" <<'EOF'
#!/bin/bash
case "$*" in
  'inspect --no-tags --override-os linux --override-arch amd64 '*bundle*) echo '{"Labels":{"build-date":"2026-01-15"}}' ;;
  *gateway*) echo '{"manifests": [{"digest": "sha256:3333", "platform": {"architecture": "amd64"}}]}' ;;
  *bundle*) echo '{"mediaType": "application/vnd.docker.distribution.manifest.v2+json", "layers": []}' ;;
esac
EOF
cat > "$verify_dir/bin/oras" <<'EOF'
#!/bin/bash
case "$1" in
  discover)
    if [[ ${CLAIR_TEST_MODE:-} == missing-report && "$2" == *bundle* ]]; then
      echo '{"referrers": []}'
      exit 0
    fi
    printf '{"%s": [{"digest": "sha256:4444"}]}\n' "${ORAS_REFERRERS_KEY:-referrers}" ;;
  pull)
    [[ ${CLAIR_TEST_MODE:-} != pull-failure || "$2" != *bundle* ]] || exit 1
    while [[ $# -gt 0 && "$1" != --output ]]; do shift; done
    if [[ "$2" == *bundle* ]]; then
      report="$2/clair-report-amd64.json"
      if [[ -n ${CLAIR_FINDING:-} ]]; then
        printf '{"vulnerabilities":{"other":{"name":"other"},"h":%s}}\n' "$CLAIR_FINDING" > "$report"
        exit
      fi
      case "${CLAIR_TEST_MODE:-}" in
        empty-file) : > "$report"; exit ;;
        invalid-json) echo 'not JSON' > "$report"; exit ;;
        missing-vulnerabilities) echo '{}' > "$report"; exit ;;
        wrong-type) echo '{"vulnerabilities":[]}' > "$report"; exit ;;
        mixed-findings)
          echo '{"vulnerabilities":{
            "first":{"name":"CVE-2026-10001","updater":"rhel-vex"},
            "second":{"name":"CVE-2026-10001","updater":"rhel-vex","package":{"version":"1.2"}}}}' > "$report"
          exit ;;
      esac
    fi
    if [[ -n ${CLAIR_TEST_MODE:-} ]]; then
      echo '{"vulnerabilities": {"hash": {"name": "CVE-2026-10001", "updater": "rhel-vex"}}}' > "$2/clair-report-amd64.json"
    else
      echo '{"vulnerabilities": {}}' > "$2/clair-report-amd64.json"
    fi ;;
esac
EOF
chmod +x "$verify_dir/bin/oc" "$verify_dir/bin/skopeo" "$verify_dir/bin/oras"
printf '%s\n' 'spec:' '  snapshot: submariner-0-23-test' '  data:' '    releaseNotes:' '      cves:' \
  '        - key: CVE-2026-10001' '          component: submariner-gateway-0-23' \
  '        - key: CVE-2026-10001' '          component: submariner-bundle-0-23' > "$verify_dir/release.yaml"
for key in referrers manifests; do
  verify_rc=0
  verify_output=$(PATH="$verify_dir/bin:$PATH" ORAS_REFERRERS_KEY=$key \
    "$SCRIPT_DIR/verify-cve-fixes.sh" "$verify_dir/release.yaml" 2>&1) || verify_rc=$?
  assert_eq "CVE on a gateway and the bundle verifies (oras $key)" "$verify_rc" 0
  assert_contains "bundle Clair report is used (oras $key)" "$verify_output" 'submariner-bundle-0-23: ✓ CVE absent'
done

for finding in null '{}' '{"name":""}' '{"name":42}'; do
  verify_rc=0
  verify_output=$(PATH="$verify_dir/bin:$PATH" CLAIR_FINDING="$finding" \
    "$SCRIPT_DIR/verify-cve-fixes.sh" "$verify_dir/release.yaml" 2>&1) || verify_rc=$?
  assert_eq "unreadable finding $finding blocks verification" "$verify_rc" 1
  assert_contains "unreadable finding $finding rejects the report" "$verify_output" 'Invalid Clair report'
done

yq eval 'del(.spec.data.releaseNotes.cves[0])' "$verify_dir/release.yaml" > "$verify_dir/bundle.yaml"
verify_rc=0
verify_output=$(PATH="$verify_dir/bin:$PATH" CLAIR_TEST_MODE=wrong-type \
  "$SCRIPT_DIR/verify-cve-fixes.sh" "$verify_dir/bundle.yaml" 2>&1) || verify_rc=$?
assert_eq 'rejecting every report fails verification' "$verify_rc" 1
assert_contains 'rejecting every report explains the failure' "$verify_output" 'No Clair reports could be retrieved'

# A VEX match cannot waive missing evidence for another affected component.
# When every report is available, pure VEX matches still only warn.
for mode in vex-only missing-report pull-failure empty-file invalid-json missing-vulnerabilities wrong-type; do
  verify_rc=0
  verify_output=$(PATH="$verify_dir/bin:$PATH" CLAIR_TEST_MODE=$mode \
    "$SCRIPT_DIR/verify-cve-fixes.sh" "$verify_dir/release.yaml" 2>&1) || verify_rc=$?
  if [[ "$mode" == vex-only ]]; then
    assert_eq 'VEX alone exits successfully' "$verify_rc" 0
    assert_contains 'VEX alone counts as VEX lag' "$verify_output" 'VEX-lag (source inspection required): 1'
    assert_contains 'VEX alone is not unverified' "$verify_output" 'Unverified (missing Clair reports): 0'
    assert_contains 'VEX alone warns' "$verify_output" 'WARNING: 1 CVE(s) present in Clair via VEX product matching.'
  else
    assert_eq "VEX with $mode exits incomplete" "$verify_rc" 1
    assert_contains "VEX with $mode counts as unverified" "$verify_output" 'Unverified (missing Clair reports): 1'
    assert_contains "VEX with $mode is not VEX lag" "$verify_output" 'VEX-lag (source inspection required): 0'
    assert_contains "VEX with $mode reports incomplete verification" "$verify_output" 'VERIFICATION INCOMPLETE: 1 CVE(s) could not be verified.'
  fi
done

verify_rc=0
verify_output=$(PATH="$verify_dir/bin:$PATH" CLAIR_TEST_MODE=mixed-findings \
  "$SCRIPT_DIR/verify-cve-fixes.sh" "$verify_dir/release.yaml" 2>&1) || verify_rc=$?
assert_eq 'binary finding after VEX fails verification' "$verify_rc" 1
assert_contains 'binary finding identifies the affected package version' "$verify_output" 'dep unfixed: pkg=1.2'
assert_contains 'binary finding takes priority in the summary' "$verify_output" 'Confirmed unfixed (binary dep scan): 1'

echo "=== Post-apply CVE verification warning ==="
yq eval '.spec.data.releaseNotes.issues.fixed = [{"id": "ACM-101"}]' \
  "$verify_dir/release.yaml" > "$stage_collect"
verify_rc=0
verify_output=$(cd "$repo_collect" && \
  PATH="$verify_dir/bin:$tools_collect:$PATH" TMPDIR="$tmp_collect" FORCE=false \
  TRACKER_LIB="$tmp_collect/no-tracker" COLLECT_NO_CVES=true CLAIR_TEST_MODE=missing-report \
  RELEASE_NOTES_DATA="$data_collect" RELEASE_NOTES_TOPICS="$tmp_collect/topics.json" \
  AUTORELEASE_PUSH_LOG="$tmp_collect/push.log" \
  "$SCRIPT_DIR/../add-release-notes.sh" 0.23.1 --stage-yaml "$stage_collect" 2>&1) || verify_rc=$?
assert_eq 'release note workflow still succeeds after incomplete verification' "$verify_rc" 0
assert_eq 'rerun prepares no CVE topics' "$(jq '.cve_topics | length' "$tmp_collect/topics.json")" 0
assert_contains 'rerun verifies CVEs already in the stage YAML' "$verify_output" \
  'VERIFICATION INCOMPLETE: 1 CVE(s) could not be verified.'
assert_contains 'release note workflow points to verifier output before pushing' "$verify_output" \
  'CVE verification did not pass. Read the verifier output above before pushing.'
assert_contains 'release note workflow explains how to handle each verification failure' "$verify_output" \
  'Remove unfixed CVEs. Restore missing Clair reports and rerun verification.'
[[ ! -s "$tmp_collect/push.log" ]] || fail 'incomplete verification wrote a warning-only push log'

cat > "$tools_collect/yq" <<'EOF'
#!/bin/bash
[[ "$*" != *'.spec.data.releaseNotes.cves'* ]] || exit 1
exec "$REAL_YQ" "$@"
EOF
chmod +x "$tools_collect/yq"
verify_rc=0
verify_output=$(cd "$repo_collect" && REAL_YQ="$(command -v yq)" \
  PATH="$tools_collect:$PATH" TMPDIR="$tmp_collect" FORCE=false TRACKER_LIB="$tmp_collect/no-tracker" \
  COLLECT_NO_CVES=true RELEASE_NOTES_DATA="$data_collect" RELEASE_NOTES_TOPICS="$tmp_collect/topics.json" \
  AUTORELEASE_PUSH_LOG="$tmp_collect/unreadable.log" \
  "$SCRIPT_DIR/../add-release-notes.sh" 0.23.1 --stage-yaml "$stage_collect" 2>&1) || verify_rc=$?
assert_eq 'unreadable stage CVE list remains a warning' "$verify_rc" 0
assert_contains 'failed stage CVE read warns the operator' "$verify_output" 'CVE verification did not run'
[[ ! -s "$tmp_collect/unreadable.log" ]] || fail 'failed stage CVE read wrote a warning-only push log'

echo "=== CVE collection by component build date ==="
IFS=$'\t' read -r collect_repo collect_stage collect_data collect_tools collect_tmp < <(
  new_fixture cve-collection
)
yq eval -i '.spec.snapshot = "submariner-0-23-20261203-test"' "$collect_stage"
cat > "$collect_tools/acli" <<'EOF'
#!/bin/bash
case " $* " in
  *' labels in (Security) '*)
    echo '[{"key":"ACM-101"},{"key":"ACM-102"},{"key":"ACM-103"},{"key":"ACM-104"},{"key":"ACM-105"},{"key":"ACM-106"}]'
    exit ;;
  *' workitem search '*) echo '[]'; exit ;;
esac
created=2026-12-01T12:00:00.000+0000
component=rhacm2/submariner-operator-bundle
case "$4" in
  ACM-101) ;;
  ACM-102) component=rhacm2/submariner-gateway-rhel9 ;;
  ACM-103) created=2026-12-03T07:00:00.000-0500 ;;
  ACM-104) created=2026-12-03T17:00:00.000+0000 ;;
  ACM-105) created=2026-12-99T12:00:00.000+0000 ;;
  ACM-106) created= ;;
  *) exit 1 ;;
esac
printf '{"fields":{"created":"%s","labels":["CVE-2026-10001","pscomponent:%s"],"resolution":{"name":"%s"},"resolutiondate":"%s"}}\n' \
  "$created" "$component" "${COLLECT_RESOLUTION:-Unresolved}" "${COLLECT_RESOLVED:-}"
EOF
cat > "$collect_tools/oc" <<'EOF'
#!/bin/bash
[[ "$*" != 'get snapshot submariner-0-23-20261203-test -n submariner-tenant' ]] || exit 0
[[ "$*" == 'get snapshot submariner-0-23-20261203-test -n submariner-tenant -o json' ]] || exit 1
echo snapshot >> "$COLLECT_CALLS"
[[ ${FAIL_SNAPSHOT_READ:-} != true ]] || exit 1
gateway='{"name": "submariner-gateway-0-23", "containerImage": "quay.io/test/gateway@sha256:1111"},'
[[ ${OMIT_GATEWAY:-} != true ]] || gateway=
cat <<JSON
{"spec": {"components": [
  $gateway
  {"name": "submariner-bundle-0-23", "containerImage": "quay.io/test/bundle@sha256:2222"}]}}
JSON
EOF
cat > "$collect_tools/skopeo" <<'EOF'
#!/bin/bash
[[ "$1" == inspect ]] || exit 1
if [[ "$2" == --raw ]]; then
  exec "$VERIFY_SKOPEO" "$@"
fi
printf '%s\n' "$*" >> "$COLLECT_CALLS"
case "${!#}" in
  docker://quay.io/test/gateway@sha256:1111)
    [[ ${FAIL_GATEWAY_INSPECT:-} != true ]] || exit 1
    printf '{"Labels":{"build-date":"%s"}}\n' "${GATEWAY_BUILD_DATE:-2026-11-30T12:00:00Z}" ;;
  docker://quay.io/test/bundle@sha256:2222)
    echo '{"Labels":{"build-date":"2026-12-03T12:00:00"}}' ;;
  docker://registry.redhat.io/rhacm2/submariner-rhel9-operator:v0.23)
    echo '{"Labels":{"build-date":"2026-12-02"}}' ;;
  *) exit 1 ;;
esac
EOF
# BSD date (macOS) has no -d; build and creation times must not need it.
cat > "$collect_tools/date" <<'EOF'
#!/bin/bash
for arg; do [[ "$arg" != -d* ]] || exit 1; done
exec /bin/date "$@"
EOF
chmod +x "$collect_tools/oc" "$collect_tools/skopeo" "$collect_tools/date"

collect_cves() (
  cd "$collect_repo"
  PATH="$collect_tools:$PATH" TMPDIR="$collect_tmp" TZ=America/New_York \
    COLLECT_CALLS="$collect_tmp/calls" RELEASE_NOTES_DATA="$1" \
    "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$collect_stage"
)

# The Thursday snapshot still pins Monday's gateway image. Its bundle was built
# Thursday at noon UTC, even though the label has no time zone.
collect_rc=0
collect_output=$(collect_cves "$collect_data" 2>&1) || collect_rc=$?
assert_eq 'CVE collection succeeds' "$collect_rc" 0
assert_eq 'trackers created at or before the build or without a valid creation time are included' \
  "$(jq -r '[.cve_issues[].issue_key] | join(",")' "$collect_data")" 'ACM-101,ACM-103,ACM-105,ACM-106'
assert_contains 'exclusion names the component and its build date' "$collect_output" \
  'ACM-102: Skipping (created 2026-12-01T12:00:00.000+0000, after the submariner-gateway-0-23 image was built 2026-11-30T12:00:00Z)'
assert_contains 'same-day tracker created after the UTC build time is skipped' "$collect_output" \
  'ACM-104: Skipping (created 2026-12-03T17:00:00.000+0000, after the submariner-bundle-0-23 image was built 2026-12-03T12:00:00)'
assert_contains 'post-build tracker needs manual evidence' "$collect_output" 'manual fix evidence required for CVE-2026-10001'
assert_eq 'post-build records preserve both tracker identities and reasons' \
  "$(jq -r '.excluded_cve_issues[] | [.issue_key,.cve_key,.component_mapped,.reason] | @tsv' "$collect_data")" \
  "$(printf '%s\t%s\t%s\t%s\n' ACM-102 CVE-2026-10001 submariner-gateway-0-23 \
    'created 2026-12-01T12:00:00.000+0000, after the submariner-gateway-0-23 image was built 2026-11-30T12:00:00Z' \
    ACM-104 CVE-2026-10001 submariner-bundle-0-23 \
    'created 2026-12-03T17:00:00.000+0000, after the submariner-bundle-0-23 image was built 2026-12-03T12:00:00')"
RELEASE_NOTES_DATA="$collect_data" RELEASE_NOTES_TOPICS="$collect_tmp/topics.json" "$SCRIPT_DIR/prepare.sh" >/dev/null
assert_eq 'new notes include only build-eligible trackers' \
  "$(jq -r '[.cve_topics[].issues[].issue_key] | join(",")' "$collect_tmp/topics.json")" 'ACM-101,ACM-103,ACM-105,ACM-106'
assert_eq 'snapshot and each linux/amd64 component image are read once' \
  "$(cat "$collect_tmp/calls")" \
  "$(printf '%s\n' snapshot \
    'inspect --no-tags --override-os linux --override-arch amd64 docker://quay.io/test/bundle@sha256:2222' \
    'inspect --no-tags --override-os linux --override-arch amd64 docker://quay.io/test/gateway@sha256:1111')"

collect_rc=0
collect_output=$(OMIT_GATEWAY=true collect_cves "$collect_data.missing" 2>&1) || collect_rc=$?
assert_eq 'CVE collection succeeds with a component missing' "$collect_rc" 0
assert_contains 'missing component tracker is skipped' "$collect_output" \
  'ACM-102: Skipping (submariner-gateway-0-23 is not in snapshot submariner-0-23-20261203-test)'
assert_contains 'missing component needs manual evidence' "$collect_output" \
  'submariner-gateway-0-23 is not in snapshot submariner-0-23-20261203-test) — manual fix evidence required'
assert_eq 'missing component record preserves the reason' \
  "$(jq -r '.excluded_cve_issues[] | select(.issue_key == "ACM-102") | .reason' "$collect_data.missing")" \
  'submariner-gateway-0-23 is not in snapshot submariner-0-23-20261203-test'
assert_eq 'CVE collection retains trackers for components in the snapshot' \
  "$(jq -r '[.cve_issues[].issue_key] | join(",")' "$collect_data.missing" 2>/dev/null)" 'ACM-101,ACM-103,ACM-105,ACM-106'

collect_rc=0
collect_output=$(FAIL_SNAPSHOT_READ=true collect_cves "$collect_data.failed" 2>&1) || collect_rc=$?
assert_eq 'failed snapshot read aborts collection' "$collect_rc" 1
assert_contains 'snapshot read error identifies the snapshot' "$collect_output" \
  'Could not read snapshot submariner-0-23-20261203-test'

collect_rc=0
collect_output=$(GATEWAY_BUILD_DATE=2026-11-30T99:00:00Z collect_cves "$collect_data.invalid" 2>&1) || collect_rc=$?
assert_eq 'unparsable build-date aborts collection' "$collect_rc" 1
assert_contains 'unparsable build-date error identifies the component' "$collect_output" \
  'Could not read build-date for submariner-gateway-0-23'

collect_rc=0
collect_output=$(FAIL_GATEWAY_INSPECT=true collect_cves "$collect_data.failed" 2>&1) || collect_rc=$?
assert_eq 'failed image inspection aborts collection' "$collect_rc" 1
assert_contains 'image inspection error identifies the component' "$collect_output" \
  'Could not read build-date for submariner-gateway-0-23'
if [[ -e "$collect_data.failed" ]]; then
  fail 'failed image inspection leaves no partial output'
else
  pass 'failed image inspection leaves no partial output'
fi

: > "$collect_tmp/calls"
collect_rc=0
COLLECT_RESOLUTION='Not a Bug' FAIL_SNAPSHOT_READ=true collect_cves "$collect_data.inapplicable" >/dev/null 2>&1 || collect_rc=$?
assert_eq 'collection succeeds with only Not a Bug CVE trackers and a failing oc stub' "$collect_rc" 0
assert_eq 'collection retains Not a Bug CVE trackers in the raw data' \
  "$(jq '[.cve_issues[] | select(.resolution == "Not a Bug")] | length' "$collect_data.inapplicable" 2>/dev/null)" 6
assert_eq 'Not a Bug CVE trackers trigger no snapshot or image reads' "$(cat "$collect_tmp/calls")" ''

cp "$collect_stage" "$collect_tmp/full.yaml"
for bad_stage in missing invalid; do
  if [[ "$bad_stage" == missing ]]; then
    yq eval 'del(.spec.snapshot)' "$collect_tmp/full.yaml" > "$collect_stage"
  else
    echo 'spec: [' > "$collect_stage"
  fi
  collect_rc=0
  collect_output=$(collect_cves "$collect_data.$bad_stage-stage" 2>&1) || collect_rc=$?
  assert_eq "$bad_stage snapshot field stops collection" "$collect_rc" 1
  assert_contains "$bad_stage snapshot error identifies the stage YAML" "$collect_output" "read .spec.snapshot from $collect_stage"
done
mv "$collect_tmp/full.yaml" "$collect_stage"

# A preserved stage can list a CVE on a component excluded from new topics.
yq eval '.spec.snapshot = "submariner-0-23-20261203-test" |
  .spec.data.releaseNotes.issues.fixed = [{"id":"ACM-101"},{"id":"ACM-102"},{"id":"ACM-104"}]' \
  "$verify_dir/release.yaml" > "$collect_stage"
verify_output=$(cd "$collect_repo" && PATH="$collect_tools:$verify_dir/bin:$PATH" \
  VERIFY_SKOPEO="$verify_dir/bin/skopeo" COLLECT_CALLS="$collect_tmp/calls" TMPDIR="$collect_tmp" FORCE=false TRACKER_LIB="$collect_tmp/no-tracker" \
  RELEASE_NOTES_DATA="$collect_data" RELEASE_NOTES_TOPICS="$collect_tmp/topics.json" AUTORELEASE_PUSH_LOG="$collect_tmp/push.log" \
  "$SCRIPT_DIR/../add-release-notes.sh" 0.23.1 --stage-yaml "$collect_stage" 2>&1)
assert_contains 'stage Clair reports lack the later CVE' "$verify_output" 'Verified fixed (absent from Clair): 1'
assert_contains 'stage CVE covered only by an excluded tracker warns' "$verify_output" \
  'Verification cannot prove CVE-2026-10001 fixed in submariner-gateway-0-23'
[[ ! -s "$collect_tmp/push.log" ]] || fail 'manual evidence warning wrote a warning-only push log'
assert_eq 'eligible tracker for the same CVE and component avoids warning' \
  "$(grep -c 'Verification cannot prove CVE-2026-10001 fixed in submariner-bundle-0-23' <<< "$verify_output" || true)" 0

git -C "$collect_repo" add -- "$collect_stage"
git -C "$collect_repo" commit -qm 'stage includes previously selected trackers'
for cache in full missing legacy; do
  case "$cache" in
    missing) rm "$collect_data" ;;
    legacy) jq 'del(.excluded_cve_issues)' "$collect_data.missing" > "$collect_data"
      cp "$collect_data" "$collect_tmp/legacy.json" ;;
  esac
  : > "$collect_tmp/calls"
  review_rc=0
  review_output=$(cd "$collect_repo" && PATH="$collect_tools:$PATH" TMPDIR="$collect_tmp" \
    COLLECT_CALLS="$collect_tmp/calls" FAIL_SNAPSHOT_READ=true FAIL_GATEWAY_INSPECT=true RELEASE_NOTES_DATA="$collect_data" \
    "$REVIEW_SCRIPT" prepare 0.23.1 --stage-yaml "$collect_stage" 2>&1) || review_rc=$?
  assert_eq "review with $cache cache succeeds without image access" "$review_rc" 0
  assert_contains "review with $cache cache protects all stage trackers" "$review_output" 'REVIEW_STATUS=no-reviewable-issues'
  assert_eq "review with $cache cache makes no snapshot or image requests" "$(cat "$collect_tmp/calls")" ''
  case "$cache" in
    missing) [[ ! -e "$collect_data" ]] || fail 'review wrote classification to the missing collection path' ;;
    legacy) cmp -s "$collect_data" "$collect_tmp/legacy.json" || fail 'review overwrote the legacy collection' ;;
  esac
done

# The last published date is still parsed with date -d.
rm "$collect_tools/date"
collect_prod="$collect_repo/releases/0.23/prod"
mkdir -p "$collect_prod"
cp "$collect_stage" "$collect_prod/release.yaml"
collect_rc=0
COLLECT_RESOLUTION=Done COLLECT_RESOLVED=2026-12-01 FAIL_SNAPSHOT_READ=true \
  collect_cves "$collect_data.old" >/dev/null 2>&1 || collect_rc=$?
assert_eq 'collection succeeds with only CVE trackers resolved before publication and a failing oc stub' "$collect_rc" 0
assert_eq 'collection retains CVE trackers resolved before publication in the raw data' \
  "$(jq '[.cve_issues[] | select(.resolved == "2026-12-01")] | length' "$collect_data.old" 2>/dev/null)" 6

yq eval '.spec.data.releaseNotes.issues.fixed = (["ACM-101", "ACM-102", "ACM-103", "ACM-104", "ACM-105", "ACM-106"] | map({"id": .}))' \
  "$collect_stage" > "$collect_prod/release.yaml"
: > "$collect_tmp/calls"
collect_rc=0
FAIL_SNAPSHOT_READ=true collect_cves "$collect_data.published" >/dev/null 2>&1 || collect_rc=$?
assert_eq 'collection succeeds with only published CVE trackers and a failing oc stub' "$collect_rc" 0
assert_eq 'collection retains published CVE trackers in the raw data' \
  "$(jq -r '[.cve_issues[].issue_key] | join(",")' "$collect_data.published" 2>/dev/null)" \
  'ACM-101,ACM-102,ACM-103,ACM-104,ACM-105,ACM-106'
assert_eq 'published CVE trackers trigger no stage snapshot or component image reads' \
  "$(cat "$collect_tmp/calls")" \
  'inspect --no-tags --override-os linux --override-arch amd64 docker://registry.redhat.io/rhacm2/submariner-rhel9-operator:v0.23'
echo "=== Published issue collection ==="
IFS=$'\t' read -r repo stage data tools tmp < <(new_fixture 'production attempts')
prod_dir="$repo/releases/0.23/prod"
mkdir -p "$prod_dir"
for release in 0:ACM-100 1:ACM-200 10:ACM-300; do
  ISSUE_KEY=${release#*:} yq eval \
    '.spec.data.releaseNotes.issues.fixed = [{"id": strenv(ISSUE_KEY)}]' "$stage" \
    > "$prod_dir/submariner-0-23-${release%:*}-prod-20260401-01.yaml"
done
cat > "$tools/skopeo" <<'EOF'
#!/bin/bash
echo '{"Labels":{"build-date":"2026-03-01"}}'
EOF
chmod +x "$tools/skopeo"
collect_output=$(cd "$repo" && PATH="$tools:$PATH" TMPDIR="$tmp" RELEASE_NOTES_DATA="$data" \
  "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$stage")
assert_eq 'collect counts issues from an earlier version' \
  "$(jq '.existing_issues | index("ACM-100") != null' "$data")" true
assert_eq 'collect skips issues from a production attempt of the target version' \
  "$(jq '.existing_issues | index("ACM-200") == null' "$data")" true
assert_eq 'collect counts issues from a version sharing the target version prefix' \
  "$(jq '.existing_issues | index("ACM-300") != null' "$data")" true
assert_contains 'collect reports skipped production attempts' "$collect_output" \
  'Skipping 1 production YAML(s) for 0.23.1 when counting already published issues'

mv "$prod_dir"/submariner-0-23-{0,10}-prod-20260401-01.yaml "$tmp/"
(cd "$repo" && PATH="$tools:$PATH" TMPDIR="$tmp" RELEASE_NOTES_DATA="$data" \
  COLLECT_NON_CVE_KEY=ACM-200 \
  "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$stage" >/dev/null)
assert_eq 'collect returns no existing issues when only the target version has a production attempt' \
  "$(jq '.existing_issues == []' "$data")" true
assert_eq 'only a same-version production attempt is treated as the first release' \
  "$(jq -r '.metadata.release_type' "$data")" first-in-series
assert_eq 'only a same-version production attempt leaves no published date' \
  "$(jq -r '.metadata.last_published_date' "$data")" ''
RELEASE_NOTES_DATA="$data" RELEASE_NOTES_TOPICS="$tmp/topics.json" "$SCRIPT_DIR/prepare.sh" >/dev/null
assert_eq 'prepare retains an ordinary fix from the same-version production attempt' \
  "$(jq -r '.non_cve_topics[].issues[].issue_key' "$tmp/topics.json")" ACM-200

echo "=== Prepare contract ==="
IFS=$'\t' read -r repo stage data tools tmp < <(
  new_fixture 'mixed path' ACM-100 ACM-200 ACM-300 ACM-400 ACM-500 ACM-600
)
run_dir=$(prepare_run "$repo" "$stage" "$data" "$tools" "$tmp")
assert_eq 'manifest contains only non-CVE issues' \
  "$(jq -r '[.issues[].key] | join(",")' "$run_dir/manifest.json")" \
  'ACM-200,ACM-300,ACM-400,ACM-500,ACM-600'
assert_eq 'manifest uses the current contract schema' \
  "$(jq -r '.schema' "$run_dir/manifest.json")" 2
assert_eq 'manifest records excluded CVE' \
  "$(jq -r '.excluded_cve_keys | join(",")' "$run_dir/manifest.json")" ACM-100
assert_eq 'manifest records complete prepared issue set' \
  "$(jq -r '.stage_issue_keys | join(",")' "$run_dir/manifest.json")" \
  'ACM-100,ACM-200,ACM-300,ACM-400,ACM-500,ACM-600'
assert_eq 'one evidence bundle per review issue' \
  "$(find "$run_dir/bundles" -type f -name '*.md' | wc -l)" 5
if grep -qF 'Pre-fetched Evidence for ACM-200' "$run_dir/bundles/ACM-200.md" && \
  grep -qF '"decision": "KEEP"' "$run_dir/bundles/ACM-200.md"; then
  pass 'bundle contains evidence and decision contract'
else
  fail 'bundle contains evidence and decision contract'
fi

echo
echo "=== Fail-safe apply and resume ==="
write_decision "$run_dir" ACM-200 KEEP 'Relevant implementation evidence found'
write_decision "$run_dir" ACM-300 REMOVE 'No shipped Submariner implementation found'
write_decision "$run_dir" ACM-400 KEEP 'Key mismatch must fail' ACM-999
printf '{bad json\n' > "$run_dir/decisions/ACM-500.json"

# Put more than a pipe buffer of older history after the recovered match.
# Recovery must consume it even though the newest matching commit comes first.
printf '# Older stage edit\n' >> "$stage"
printf 'Older stage history %0262144d\n' 0 > "$TEST_ROOT/history-message"
git -C "$repo" add -- "$stage"
git -C "$repo" commit -q -F "$TEST_ROOT/history-message"

apply_rc=0
apply_output=$(PATH="$tools:$PATH" "$REVIEW_SCRIPT" apply "$run_dir" 2>&1) || apply_rc=$?
assert_eq 'incomplete apply returns nonzero' "$apply_rc" 1
assert_contains 'summary counts all outcomes' "$apply_output" \
  'Results: 1 kept, 1 removed, 2 failed, 1 unreviewed'
assert_eq 'valid removal applied' "$(issue_count "$stage" ACM-300)" 0
for key in ACM-100 ACM-200 ACM-400 ACM-500 ACM-600; do
  assert_eq "$key retained on first apply" "$(issue_count "$stage" "$key")" 1
done
assert_eq 'one removal commit created' \
  "$(git -C "$repo" log --format=%s --grep='^Remove ACM-' | wc -l)" 1
assert_eq 'repository clean after partial apply' \
  "$(git -C "$repo" status --porcelain --untracked-files=all)" ''

write_decision "$run_dir" ACM-400 KEEP 'Relevant documentation evidence found'
write_decision "$run_dir" ACM-500 KEEP 'Uncertain evidence defaults to inclusion'
write_decision "$run_dir" ACM-600 REMOVE 'Only unrelated addon work was found'
apply_output=$(PATH="$tools:$PATH" "$REVIEW_SCRIPT" apply "$run_dir" 2>&1)
assert_contains 'resume skips completed result' "$apply_output" 'KEEP ACM-200 (already applied)'
assert_contains 'resume completes remaining decisions' "$apply_output" \
  'Results: 3 kept, 2 removed, 0 failed, 0 unreviewed'
assert_eq 'second valid removal applied' "$(issue_count "$stage" ACM-600)" 0
assert_eq 'one commit per removal' \
  "$(git -C "$repo" log --format=%s --grep='^Remove ACM-' | wc -l)" 2
assert_eq 'CVE remains after all decisions' "$(issue_count "$stage" ACM-100)" 1
if [ "$(git -C "$repo" log -2 --format=%B |
  grep -c '^Signed-off-by: Release Review Test <test@example.invalid>$')" -eq 2 ]; then
  pass 'removal commits are signed off'
else
  fail 'removal commits are signed off'
fi

echo
echo "=== Interrupted-result recovery ==="
rm "$run_dir/results/ACM-600.json"
recovery_output=$(PATH="$tools:$PATH" "$REVIEW_SCRIPT" apply "$run_dir" 2>&1)
assert_contains 'committed removal recovered' "$recovery_output" 'REMOVE ACM-600 (recovered commit'
assert_eq 'recovery does not duplicate commit' \
  "$(git -C "$repo" log --format=%s --grep='^Remove ACM-' | wc -l)" 2
assert_eq 'recovery rewrites result' \
  "$(jq -r '.decision' "$run_dir/results/ACM-600.json")" REMOVE

write_decision "$run_dir" ACM-200 REMOVE 'Tampered stale result'
jq --arg commit "$(git -C "$repo" rev-parse HEAD)" \
  '. + {commit:$commit}' "$run_dir/decisions/ACM-200.json" \
  > "$run_dir/results/ACM-200.json"
consistency_rc=0
consistency_output=$(PATH="$tools:$PATH" "$REVIEW_SCRIPT" apply "$run_dir" 2>&1) || consistency_rc=$?
assert_eq 'stale result fails closed' "$consistency_rc" 1
assert_contains 'stale result identifies YAML disagreement' "$consistency_output" \
  'REMOVE result for ACM-200 disagrees with the stage YAML'

echo
echo "=== Concurrent run isolation ==="
IFS=$'\t' read -r repo2 stage2 data2 tools2 tmp2 < <(
  new_fixture concurrent ACM-100 ACM-700
)
run_a=$(prepare_run "$repo2" "$stage2" "$data2" "$tools2" "$tmp2")
run_b=$(prepare_run "$repo2" "$stage2" "$data2" "$tools2" "$tmp2" true)
if [[ "$run_a" != "$run_b" ]]; then
  pass 'concurrent preparations use unique directories'
else
  fail 'concurrent preparations use unique directories'
fi
assert_eq 'first run has isolated bundle' \
  "$(jq -r '.issues[0].key' "$run_a/manifest.json")" ACM-700
assert_eq 'second run has isolated bundle' \
  "$(jq -r '.issues[0].key' "$run_b/manifest.json")" ACM-700
if [[ -f "$run_b/manifest.json" ]]; then
  pass 'legacy review.sh VERSION invocation prepares a run'
else
  fail 'legacy review.sh VERSION invocation prepares a run'
fi

echo
echo "=== No-review terminal result ==="
IFS=$'\t' read -r repo_none stage_none data_none tools_none tmp_none < <(
  new_fixture no-issues
)
yq eval -i 'del(.spec.data) | .spec.snapshot = "test-snapshot"' "$stage_none"
printf 'validate-file:\n\t"%s" "$(FILE)"\n' "$SCRIPT_DIR/../validate-release-data.sh" > "$tmp_none/Makefile"
(cd "$repo_none" && MAKEFILES="$tmp_none/Makefile" \
  PATH="$tools_none:$PATH" TMPDIR="$tmp_none" RELEASE_NOTES_DATA="$data_none" RELEASE_NOTES_TOPICS="$tmp_none/topics.json" \
  TRACKER_LIB="$tmp_none/no-tracker" \
  "$SCRIPT_DIR/../add-release-notes.sh" 0.23.1 --stage-yaml "$stage_none" >/dev/null)
assert_eq 'auto-apply emits an empty fixed-issues array' "$(yq eval -o=json '.spec.data.releaseNotes.issues.fixed' "$stage_none")" '[]'
assert_contains 'verification accepts the empty release' \
  "$(PATH="$verify_dir/bin:$PATH" "$SCRIPT_DIR/verify-cve-fixes.sh" "$stage_none")" 'No CVEs in YAML - skipping verification'
none_output=$(cd "$repo_none" && \
  PATH="$tools_none:$PATH" TMPDIR="$tmp_none" RELEASE_NOTES_DATA="$data_none" \
  "$REVIEW_SCRIPT" prepare 0.23.1 --stage-yaml "$stage_none")
assert_contains 'empty issue list returns explicit terminal status' "$none_output" \
  'REVIEW_STATUS=no-reviewable-issues'

IFS=$'\t' read -r repo_cves stage_cves data_cves tools_cves tmp_cves < <(
  new_fixture all-cves ACM-100
)
cves_output=$(cd "$repo_cves" && \
  PATH="$tools_cves:$PATH" TMPDIR="$tmp_cves" RELEASE_NOTES_DATA="$data_cves" \
  "$REVIEW_SCRIPT" prepare 0.23.1 --stage-yaml "$stage_cves")
assert_contains 'all-CVE issue list returns explicit terminal status' "$cves_output" \
  'REVIEW_STATUS=no-reviewable-issues'
assert_eq 'no-review result does not emit a run directory' \
  "$(grep -c '^REVIEW_RUN_DIR=' <<< "$cves_output" || true)" 0

echo
echo "=== Stage drift rejection ==="
IFS=$'\t' read -r repo_drift stage_drift data_drift tools_drift tmp_drift < <(
  new_fixture added-issue-drift ACM-100 ACM-710
)
drift_run=$(prepare_run "$repo_drift" "$stage_drift" "$data_drift" "$tools_drift" "$tmp_drift")
ISSUE_KEY=ACM-711 yq eval -i \
  '.spec.data.releaseNotes.issues.fixed += [{"id": strenv(ISSUE_KEY)}]' "$stage_drift"
git -C "$repo_drift" add -- "$stage_drift"
git -C "$repo_drift" commit -qm 'add issue after review preparation'
drift_rc=0
drift_output=$(PATH="$tools_drift:$PATH" "$REVIEW_SCRIPT" apply "$drift_run" 2>&1) || drift_rc=$?
assert_eq 'issue added after preparation rejects apply' "$drift_rc" 1
assert_contains 'added issue drift has explicit error' "$drift_output" \
  'Stage YAML contains issue added after review preparation: ACM-711'

IFS=$'\t' read -r repo_cve_drift stage_cve_drift data_cve_drift tools_cve_drift tmp_cve_drift < <(
  new_fixture cve-drift ACM-100 ACM-720
)
cve_drift_run=$(prepare_run \
  "$repo_cve_drift" "$stage_cve_drift" "$data_cve_drift" "$tools_cve_drift" "$tmp_cve_drift")
ISSUE_KEY=ACM-100 yq eval -i \
  'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == strenv(ISSUE_KEY)))' \
  "$stage_cve_drift"
git -C "$repo_cve_drift" add -- "$stage_cve_drift"
git -C "$repo_cve_drift" commit -qm 'remove CVE after review preparation'
cve_drift_rc=0
cve_drift_output=$(PATH="$tools_cve_drift:$PATH" \
  "$REVIEW_SCRIPT" apply "$cve_drift_run" 2>&1) || cve_drift_rc=$?
assert_eq 'excluded CVE removed after preparation rejects apply' "$cve_drift_rc" 1
assert_contains 'missing excluded CVE has explicit error' "$cve_drift_output" \
  'Excluded CVE issue is missing from the stage YAML: ACM-100'

echo
echo "=== Corrupt input and manifest rejection ==="
IFS=$'\t' read -r repo3 stage3 data3 tools3 tmp3 < <(
  new_fixture corrupt-data ACM-100 ACM-800
)
jq '.cve_issues = "not-an-array"' "$data3" > "$data3.tmp"
mv "$data3.tmp" "$data3"
corrupt_rc=0
corrupt_output=$(cd "$repo3" && \
  PATH="$tools3:$PATH" TMPDIR="$tmp3" RELEASE_NOTES_DATA="$data3" \
  "$REVIEW_SCRIPT" prepare 0.23.1 --stage-yaml "$stage3" 2>&1) || corrupt_rc=$?
assert_eq 'invalid CVE exclusion data fails preparation' "$corrupt_rc" 1
assert_contains 'invalid CVE data has explicit error' "$corrupt_output" \
  'Invalid review data or CVE exclusion list'

IFS=$'\t' read -r repo_cache stage_cache data_cache tools_cache tmp_cache < <(
  new_fixture wrong-stage-cache ACM-100 ACM-810
)
jq 'del(.excluded_cve_issues) | .cve_issues += [{issue_key:"invalid"}, {issue_key:null}]' \
  "$data_cache" > "$data_cache.legacy"
cache_run=$(prepare_run "$repo_cache" "$stage_cache" "$data_cache.legacy" "$tools_cache" "$tmp_cache")
assert_eq 'legacy CVE tracker missing from the refreshed search stays protected' \
  "$(jq -c '[.excluded_cve_keys, [.issues[].key]]' "$cache_run/manifest.json")" \
  '[["ACM-100"],["ACM-810"]]'

# A damaged legacy cache is collected again, not fatal.
jq 'del(.excluded_cve_issues)' "$data_cache" > "$data_cache.damaged"
printf '{\n' >> "$data_cache.damaged"
damaged_run=$(prepare_run "$repo_cache" "$stage_cache" "$data_cache.damaged" "$tools_cache" "$tmp_cache")
assert_eq 'damaged legacy cache is re-collected and keeps the CVE keys it still holds' \
  "$(jq -c '[.excluded_cve_keys, [.issues[].key]]' "$damaged_run/manifest.json")" \
  '[["ACM-100"],["ACM-810"]]'

jq '.metadata.stage_yaml = (.metadata.stage_yaml + ".other")' \
  "$data_cache" > "$data_cache.tmp"
mv "$data_cache.tmp" "$data_cache"
cache_run=$(prepare_run "$repo_cache" "$stage_cache" "$data_cache" "$tools_cache" "$tmp_cache")
assert_eq 'review preserves the cache for the other stage' \
  "$(jq -r '.metadata.stage_yaml' "$data_cache")" "$stage_cache.other"
assert_eq 'wrong-stage CVE cache is not trusted' \
  "$(jq -r '[.issues[].key] | join(",")' "$cache_run/manifest.json")" \
  'ACM-100,ACM-810'

IFS=$'\t' read -r repo4 stage4 data4 tools4 tmp4 < <(
  new_fixture unsafe-manifest ACM-100 ACM-900
)
unsafe_run=$(prepare_run "$repo4" "$stage4" "$data4" "$tools4" "$tmp4")
jq '.stage_relative = "../outside.yaml" |
    .stage_yaml = (.repo_root + "/../outside.yaml")' \
  "$unsafe_run/manifest.json" > "$unsafe_run/manifest.tmp"
mv "$unsafe_run/manifest.tmp" "$unsafe_run/manifest.json"
unsafe_rc=0
unsafe_output=$(PATH="$tools4:$PATH" "$REVIEW_SCRIPT" apply "$unsafe_run" 2>&1) || unsafe_rc=$?
assert_eq 'unsafe manifest path rejected' "$unsafe_rc" 1
assert_contains 'unsafe path has explicit error' "$unsafe_output" 'Manifest stage path is unsafe'

IFS=$'\t' read -r repo_partition stage_partition data_partition tools_partition tmp_partition < <(
  new_fixture incomplete-manifest ACM-100 ACM-925
)
partition_run=$(prepare_run \
  "$repo_partition" "$stage_partition" "$data_partition" "$tools_partition" "$tmp_partition")
jq 'del(.stage_issue_keys[] | select(. == "ACM-925"))' \
  "$partition_run/manifest.json" > "$partition_run/manifest.tmp"
mv "$partition_run/manifest.tmp" "$partition_run/manifest.json"
partition_rc=0
partition_output=$(PATH="$tools_partition:$PATH" \
  "$REVIEW_SCRIPT" apply "$partition_run" 2>&1) || partition_rc=$?
assert_eq 'incomplete manifest issue partition rejected' "$partition_rc" 1
assert_contains 'incomplete partition has explicit error' "$partition_output" \
  'Invalid review manifest'

IFS=$'\t' read -r repo5 stage5 data5 tools5 tmp5 < <(
  new_fixture missing-bundle ACM-100 ACM-950
)
missing_run=$(prepare_run "$repo5" "$stage5" "$data5" "$tools5" "$tmp5")
write_decision "$missing_run" ACM-950 REMOVE 'Decision must not apply without its evidence'
rm "$missing_run/bundles/ACM-950.md"
missing_rc=0
missing_output=$(PATH="$tools5:$PATH" "$REVIEW_SCRIPT" apply "$missing_run" 2>&1) || missing_rc=$?
assert_eq 'missing evidence bundle rejects apply' "$missing_rc" 1
assert_contains 'missing evidence has explicit error' "$missing_output" \
  'Evidence bundle missing or unsafe for ACM-950'

echo "=== Last published date with BSD date ==="
IFS=$'\t' read -r collect_repo collect_stage collect_data collect_tools _ < <(
  new_fixture bsd-date
)
mkdir -p "$collect_repo/releases/0.23/prod"
cp "$collect_stage" "$collect_repo/releases/0.23/prod/submariner-0-23-0-prod-test.yaml"
cat > "$collect_tools/skopeo" <<'EOF'
#!/bin/bash
[[ "$*" == 'inspect --no-tags --override-os linux --override-arch amd64 docker://registry.redhat.io/rhacm2/submariner-rhel9-operator:v0.23' ]] || exit 1
jq -n --arg label "$TEST_BUILD_DATE" '{Labels: {"build-date": $label}}'
EOF
cat > "$collect_tools/date" <<'EOF'
#!/bin/bash
for arg; do
  [[ "$arg" == -d* ]] && exit 1
done
exec /bin/date "$@"
EOF
chmod +x "$collect_tools/skopeo" "$collect_tools/date"
while read -r build_date expected; do
  if collect_output=$(cd "$collect_repo" && \
    PATH="$collect_tools:$PATH" TZ=America/New_York TEST_BUILD_DATE="$build_date" \
    RELEASE_NOTES_DATA="$collect_data" \
    "$SCRIPT_DIR/collect.sh" 0.23.1 --stage-yaml "$collect_stage" 2>&1); then
    assert_eq "last published date for $build_date" \
      "$(jq -r '.metadata.last_published_date' "$collect_data")" "$expected"
  else
    fail "collect failed for $build_date ($collect_output)"
  fi
done <<'EOF'
2026-12-02T03:05:33Z 2026-12-01
2026-12-02T03:05:33.456Z 2026-12-01
2026-12-02T01:05:33.456-0500 2026-12-02
2026-12-02T06:05:33+05:30 2026-12-01
2026-12-02T03:05:33.456 2026-12-02
2026-12-02T03:05:33 2026-12-02
2026-12-02 2026-12-02
2026-02-30T00:00:00Z
EOF

echo
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
