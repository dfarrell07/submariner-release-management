#!/usr/bin/env bash
# Tests for create-component-release.sh's snapshot selection and gates.
# Run: ./scripts/lib/test-component-release.sh
#
# Sources the REAL assert_bundle_rebuilt / _bundle_digest (main is guarded by
# BASH_SOURCE != $0, so sourcing runs no release flow). oc, get_step, and
# update_step are stubbed; spy files survive command-substitution subshells so
# read-only / short-circuit claims are checkable.
# shellcheck disable=SC2034  # VERSION/RELEASE_TYPE/TRACKER/SNAPSHOT_NAME are read by the sourced gate
# shellcheck disable=SC2329  # stubs are called by the sourced main
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
_git_local_vars=$(git rev-parse --local-env-vars)
for _v in $_git_local_vars; do unset "$_v"; done
# The pre-commit hook runs this inside a real release: take none of that run's
# settings, or the operator's yamllint and git configuration, and add nothing to its files.
unset AUTORELEASE_PUSH_LOG BUNDLE_CACHE_DIR ALLOW_EMPTY_RELEASE_NOTES ALLOW_PRE_TAG_CANDIDATE \
  ALLOW_UNVERIFIED_COMPONENT_VERSIONS ALLOW_UNVERIFIED_BUNDLE_VERSION GIT_TEMPLATE_DIR YAMLLINT_CONFIG_FILE
export XDG_CONFIG_HOME=/dev/null

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../create-component-release.sh"

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
assert_contains() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (missing: '$3')"; FAIL=$((FAIL + 1)); fi
}

# --- Spies (files, so subshell writes survive) + stubs ---
CLUSTER_SPY=$(mktemp); TRACKER_SPY=$(mktemp); WRITE_SPY=$(mktemp)
trap 'rm -f "$CLUSTER_SPY" "$TRACKER_SPY" "$WRITE_SPY"' EXIT
_GS_OUT='{}'; _GS_RC=0

# oc get snapshot <snap> -n ... -o jsonpath=... → a submariner-bundle image whose
# digest is keyed by snapshot name. snap-unrelated shares snap-stale's digest to
# model an intervening non-bundle push (new snapshot, bundle NOT rebuilt).
oc() {
  echo x >>"$CLUSTER_SPY"
  if [[ "$*" == *creationTimestamp* ]]; then
    case "$3" in
      snap-stale) echo "${_SOURCE_TIME-2026-01-02T00:00:00Z}" ;;
      *) echo "${_CHOSEN_TIME-2026-01-03T00:00:00Z}" ;;
    esac
    return
  fi
  case "$3" in
    snap-rebuilt)   echo "quay.io/rh/submariner-bundle-0-99@sha256:aaaa111100000000000000000000000000000000000000000000000000000000" ;;
    snap-stale)     echo "quay.io/rh/submariner-bundle-0-99@sha256:bbbb222200000000000000000000000000000000000000000000000000000000" ;;
    snap-unrelated) echo "quay.io/rh/submariner-bundle-0-99@sha256:bbbb222200000000000000000000000000000000000000000000000000000000" ;;
    *) echo "" ;;   # unknown / garbage-collected snapshot → no image
  esac
}
get_step() { echo x >>"$TRACKER_SPY"; printf '%s' "$_GS_OUT"; return "$_GS_RC"; }
update_step() { echo x >>"$WRITE_SPY"; }   # the gate must NEVER call this

# Run the gate, capturing merged output (GATE_OUT) and exit code (GATE_RC). The
# gate's `exit 1` fires inside the command-substitution subshell; the `||` on the
# assignment catches its non-zero rc so the parent (under set -e) survives.
GATE_RC=0; GATE_OUT=""
run_gate() {
  : >"$CLUSTER_SPY"; : >"$TRACKER_SPY"
  GATE_RC=0
  GATE_OUT=$(assert_bundle_rebuilt 2>&1) || GATE_RC=$?
}

# Per-test defaults
VERSION="0.99.1"; RELEASE_TYPE="stage"; TRACKER="ACM-1"; SNAPSHOT_NAME="snap-rebuilt"

echo "=== _bundle_digest Tests ==="

assert_eq "digest extracted from image" "$(_bundle_digest snap-rebuilt submariner-bundle-0-99)" "sha256:aaaa111100000000000000000000000000000000000000000000000000000000"
assert_eq "digest empty for unknown snapshot" "$(_bundle_digest snap-gone submariner-bundle-0-99)" ""

echo ""
echo "=== assert_bundle_rebuilt Tests ==="

# 1: Rebuilt (chosen digest ≠ recorded) → pass.
_GS_OUT='{"data":{"snapshot":"snap-stale"}}'; _GS_RC=0
SNAPSHOT_NAME="snap-rebuilt"
run_gate
assert_eq       "rebuilt bundle → rc 0" "$GATE_RC" "0"
assert_contains "rebuilt bundle → freshness line" "$GATE_OUT" "Bundle freshness: submariner-bundle rebuilt"

# Reruns record the rebuilt shipping snapshot separately from the PR's source.
_GS_OUT='{"data":{"sourceSnapshot":"snap-stale","snapshot":"snap-rebuilt"}}'
run_gate
assert_eq "source snapshot takes precedence over shipping snapshot" "$GATE_RC" "0"
assert_contains "source snapshot → rebuild verified" "$GATE_OUT" "Bundle freshness: submariner-bundle rebuilt"
for _CHOSEN_TIME in 2026-01-01T00:00:00Z 2026-01-02T00:00:00Z; do
  run_gate
  assert_eq "different digest at or before the baseline ($_CHOSEN_TIME) stops" "$GATE_RC" 1
  assert_contains "time check explains the baseline" "$GATE_OUT" "older than the bundle SHA update"
done
unset _CHOSEN_TIME
for missing in source chosen; do
  if [ "$missing" = source ]; then _SOURCE_TIME="" ; else _CHOSEN_TIME=""; fi
  run_gate
  assert_eq "missing $missing timestamp allows stage" "$GATE_RC" 0
  assert_contains "missing $missing timestamp warns" "$GATE_OUT" "could not read snapshot creation time"
  unset _SOURCE_TIME _CHOSEN_TIME
done
SNAPSHOT_NAME="snap-unrelated"
run_gate
assert_eq "source snapshot still catches an unchanged bundle" "$GATE_RC" "1"

# Manual completion can retain only the source; it must still enforce the gate.
_GS_OUT='{"data":{"sourceSnapshot":"snap-stale"}}'
run_gate
assert_eq "source without shipping snapshot still gates" "$GATE_RC" "1"
SNAPSHOT_NAME="snap-rebuilt"
run_gate
assert_contains "source without shipping snapshot verifies rebuild" "$GATE_OUT" "Bundle freshness: submariner-bundle rebuilt"

# An explicit null means the pre-rebuild baseline is unavailable.
_GS_OUT='{"data":{"sourceSnapshot":null,"snapshot":"snap-stale"}}'
SNAPSHOT_NAME="snap-stale"
run_gate
assert_eq "null source → rc 0" "$GATE_RC" "0"
assert_contains "null source → skip notice" "$GATE_OUT" "no bundleShas snapshot recorded"
assert_eq "null source → no cluster read" "$(wc -c <"$CLUSTER_SPY")" "0"

# 2: Stale, same snapshot chosen and recorded → STOP.
_GS_OUT='{"data":{"snapshot":"snap-stale"}}'; _GS_RC=0
SNAPSHOT_NAME="snap-stale"
run_gate
assert_eq       "stale (same snapshot) → rc 1" "$GATE_RC" "1"
assert_contains "stale (same snapshot) → error" "$GATE_OUT" "Stale bundle"
assert_contains "legacy tracker → reset command" "$GATE_OUT" "--complete bundleShas"
assert_contains "legacy tracker → confirm rebuild first" "$GATE_OUT" "confirming the rebuild"

# 3: Robustness — intervening UNRELATED snapshot (different name, same bundle
# digest, i.e. bundle NOT rebuilt) must still be caught, not false-pass.
_GS_OUT='{"data":{"snapshot":"snap-stale"}}'; _GS_RC=0
SNAPSHOT_NAME="snap-unrelated"
run_gate
assert_eq       "stale (unrelated newer snapshot) → rc 1" "$GATE_RC" "1"
assert_contains "stale (unrelated newer snapshot) → error" "$GATE_OUT" "Stale bundle"

# 4: Prod short-circuits BEFORE any cluster/tracker read (reuses stage snapshot).
_GS_OUT='{"data":{"snapshot":"snap-stale"}}'; _GS_RC=0
RELEASE_TYPE="prod"; SNAPSHOT_NAME="snap-stale"
run_gate
assert_eq "prod → rc 0"               "$GATE_RC" "0"
assert_eq "prod → no cluster read"    "$(wc -c <"$CLUSTER_SPY")" "0"
assert_eq "prod → no tracker read"    "$(wc -c <"$TRACKER_SPY")" "0"
RELEASE_TYPE="stage"

# 5: No tracker → fail open, no tracker read.
TRACKER=""; SNAPSHOT_NAME="snap-stale"
run_gate
assert_eq "no tracker → rc 0"            "$GATE_RC" "0"
assert_eq "no tracker → no tracker read" "$(wc -c <"$TRACKER_SPY")" "0"
TRACKER="ACM-1"

# 6: bundleShas recorded no snapshot (data {}) → fail open with skip notice.
_GS_OUT='{"data":{}}'; _GS_RC=0
SNAPSHOT_NAME="snap-rebuilt"
run_gate
assert_eq       "no recorded snapshot → rc 0" "$GATE_RC" "0"
assert_contains "no recorded snapshot → skip notice" "$GATE_OUT" "no bundleShas snapshot recorded"

# 7: Tracker READ failure (get_step non-zero) → fail open (never conflate a Jira
# blip with staleness).
_GS_OUT=''; _GS_RC=1
run_gate
assert_eq       "tracker read failure → rc 0 (fail open)" "$GATE_RC" "0"
assert_contains "tracker read failure → skip notice" "$GATE_OUT" "no bundleShas snapshot recorded"

# 8: Chosen snapshot's bundle digest unreadable (e.g. GC'd) → fail open.
_GS_OUT='{"data":{"snapshot":"snap-stale"}}'; _GS_RC=0
SNAPSHOT_NAME="snap-gone"
run_gate
assert_eq       "unreadable digest → rc 0 (fail open)" "$GATE_RC" "0"
assert_contains "unreadable digest → skip notice" "$GATE_OUT" "could not read submariner-bundle digest"

# 9: Read-only across every case above — the write sentinel stayed clean.
assert_eq "gate is strictly read-only (no update_step)" "$(wc -c <"$WRITE_SPY")" "0"

assert_lacks() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✗ $1 (found: '$3')"; FAIL=$((FAIL + 1))
  else echo "  ✓ $1"; PASS=$((PASS + 1)); fi
}

# --- Fixtures: a fake oc over a snapshot list, run by the real scripts ---
FIX=$(mktemp -d)
trap 'rm -f "$CLUSTER_SPY" "$TRACKER_SPY" "$WRITE_SPY"; rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin" "$FIX/root/releases/0.99/stage"
export OC_LOG="$FIX/oc.log" FAKE_SNAPSHOTS="$FIX/snapshots.json" IMAGE_LOG="$FIX/image.log"
cat >"$FIX/bin/oc" <<'STUB'
#!/usr/bin/env bash
echo "$1 $2 $3" >>"$OC_LOG"
case "$1 $2" in
  "get snapshots") cat "$FAKE_SNAPSHOTS" ;;
  "get snapshot")
    [ -z "${FAKE_OC_FAIL_GET:-}" ] || exit 1
    [ "$3" != "${FAKE_OC_FAIL_STAGED:-}" ] || exit 1
    if ! snap=$(jq -e --arg n "$3" '.items[] | select(.metadata.name == $n)' "$FAKE_SNAPSHOTS"); then
      [[ "$*" == *--ignore-not-found* ]]; exit
    fi
    case "$*" in
      *creationTimestamp*) jq -r '.metadata.creationTimestamp' <<<"$snap" ;;
      *jsonpath*)
        [ -z "${FAKE_OC_FAIL_BUNDLE_GET:-}" ] || exit 1
        jq -r '.spec.components[] | select(.name | startswith("submariner-bundle")) | .containerImage' <<<"$snap"
        ;;
      *) echo "$snap" ;;
    esac
    ;;
  "get release") [ -z "${FAKE_RELEASED:-}" ] || echo True ;;
  "image info")
    echo "$*" >>"$IMAGE_LOG"
    [ -z "${FAKE_INSPECT_FAIL:-}" ] || exit 1
    [[ -z "${FAKE_IMAGE_INDEX:-}" || "$*" == *'--filter-by-os=linux/amd64'* ]] || exit 1
    printf '%s\n' "${FAKE_IMAGE_INFO:-}"
    ;;
  "image extract")
    [ -z "${FAKE_OC_FAIL_EXTRACT:-}" ] || exit 1
    for arg in "$@"; do
      case "$arg" in --path=*) dir="${arg#--path=/manifests/:}" ;; esac
    done
    cat "$FAKE_CSV" >"${dir}submariner.clusterserviceversion.yaml"
    ;;
esac
STUB
chmod +x "$FIX/bin/oc"

# Keep a regression from reaching the real registry through skopeo.
printf '#!/usr/bin/env bash\nexit 1\n' >"$FIX/bin/skopeo"
chmod +x "$FIX/bin/skopeo"
export FAKE_IMAGE_INFO='{"config":{"config":{"Labels":{"csv-version":"0.99.0","version":"v0.99.0","release":"v0.99.0"}}}}'

R=registry.redhat.io/rhacm2
cat >"$FIX/good.csv" <<CSV
spec:
  relatedImages:
  - {name: submariner-operator, image: $R/submariner-rhel9-operator@sha256:a100000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-gateway, image: $R/submariner-gateway-rhel9@sha256:a200000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-routeagent, image: $R/submariner-route-agent-rhel9@sha256:a300000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-globalnet, image: $R/submariner-globalnet-rhel9@sha256:a400000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-lighthouse-agent, image: $R/lighthouse-agent-rhel9@sha256:a500000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-lighthouse-coredns, image: $R/lighthouse-coredns-rhel9@sha256:a600000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-nettest, image: $R/nettest-rhel9@sha256:a700000000000000000000000000000000000000000000000000000000000000}
  - {name: submariner-metrics-proxy, image: $R/nettest-rhel9@sha256:a700000000000000000000000000000000000000000000000000000000000000}
CSV
export FAKE_CSV="$FIX/good.csv"

# snaps <name:operator digest:bundle digest:test status>...: the snapshot list,
# newest first. Every other component matches the CSV.
snaps() {
  local spec n op b t i=0
  for spec in "$@"; do
    IFS=: read -r n op b t <<<"$spec"
    printf -v op '%-64s' "$op"; op="${op// /0}"
    printf -v b '%-64s' "$b"; b="${b// /0}"
    jq -n --arg n "submariner-0-99-$n" --arg ts "2026-01-01T00:00:$((50 - i))Z" \
      --arg op "$op" --arg b "$b" --arg t "$t" --arg q quay.io/rh '
      {metadata: {name: $n, creationTimestamp: $ts,
         labels: {"pac.test.appstudio.openshift.io/event-type": "push"},
         annotations: {"test.appstudio.openshift.io/status":
           ([{scenario: "enterprise-contract", status: $t, completionTime:"2026-01-01T01:00:00Z"}] | tojson)}},
       status:{conditions:[{type:"AppStudioIntegrationStatus",status:"True",reason:"Finished"},{type:"AppStudioTestSucceeded",status:"True",reason:"Passed"}]},
       spec: {application:"submariner-0-99",components: ([
         ["submariner-operator", $op], ["submariner-gateway", "a2"], ["submariner-route-agent", "a3"],
         ["submariner-globalnet", "a4"], ["lighthouse-agent", "a5"], ["lighthouse-coredns", "a6"],
         ["nettest", "a7"], ["subctl", "a8"], ["submariner-bundle", $b]]
         | map({name: "\(.[0])-0-99", source:{git:{revision:$n}},
                containerImage: "\($q)/\(.[0])-0-99@sha256:\(.[1] + ("0" * (64 - (.[1] | length))))"}))}}'
    i=$((i + 1))
  done | jq -s '{items: .}' >"$FAKE_SNAPSHOTS"
}

VAL_RC=0; VAL_OUT=""
run_validator() {
  VAL_RC=0
  VAL_OUT=$(PATH="$FIX/bin:$PATH" "$SCRIPT_DIR/validate-bundle-images.sh" "$@" 2>&1) || VAL_RC=$?
}

echo ""
echo "=== validate-bundle-images.sh --snapshot Tests ==="

snaps snap:a1:b1:TestPassed
run_validator --snapshot submariner-0-99-snap
assert_eq "digests match → rc 0" "$VAL_RC" "0"
for edit in 's/sha256:a100000000000000000000000000000000000000000000000000000000000000/sha256:ee00000000000000000000000000000000000000000000000000000000000000/' '/submariner-gateway/d' '/metrics-proxy/s/a7/ee/' 's/@sha256:a200000000000000000000000000000000000000000000000000000000000000/:v0.99/' 'd'; do
  sed "$edit" "$FIX/good.csv" >"$FIX/variant.csv"
  FAKE_CSV="$FIX/variant.csv" run_validator --snapshot submariner-0-99-snap
  assert_eq "CSV edit '$edit' → rc 1" "$VAL_RC" "1"
done
FAKE_OC_FAIL_EXTRACT=1 run_validator --snapshot submariner-0-99-snap
assert_eq "unreadable bundle → rc 2 (retry, not mismatch)" "$VAL_RC" "2"
mkdir -p "$FIX/cache"; : >"$OC_LOG"
BUNDLE_CACHE_DIR="$FIX/cache" run_validator --snapshot submariner-0-99-snap
BUNDLE_CACHE_DIR="$FIX/cache" run_validator --snapshot submariner-0-99-snap
assert_eq "same bundle → extracted once" "$(grep -c '^image extract' "$OC_LOG")" "1"

echo ""
echo "=== create-component-release main Tests ==="

# The real main and gates, with tag lookups, tracker writes and the YAML steps
# stubbed. get_step returns the bundleShas snapshot in _BS_SNAP, if any.
GIT_ROOT="$FIX/root"
# Else yamllint takes a .yamllint from above the temp directory.
echo 'extends: default' >"$GIT_ROOT/.yamllint"
MAIN_SPY="$FIX/main.spy"
_git_ls_remote() {
  [ "$_LS_MODE" = missing ] && [ "${2##*/}" = shipyard ] || printf 'abc\t%s\n' "$3"
}
gh() {
  case "$*" in
    *commits/v0.99.0*) [ "$_LS_MODE" = tagged ] && echo tagged ;;
    *compare/tagged...*) echo '{"status":"ahead"}' ;;
    *contents/package/Dockerfile.*)
      case "${!#}" in
        *"?ref=${_STALE_REV:-none}") echo 'LABEL version="v0.98.0"' ;;
        *"?ref=${_UNREADABLE_REV:-none}") return 1 ;;
        *) echo 'LABEL version="v0.99.0"' ;;
      esac ;;
    *) return 1 ;;
  esac
}
MAIN_RC=0; MAIN_OUT=""; MAIN_CALLS=""
run_main() {  # <stage|prod> [--snapshot name]
  : >"$MAIN_SPY"
  MAIN_RC=0
  MAIN_OUT=$(
    _TYPE="$1" _SNAP_ARG="${3:-}" TRACKER_LIB=/nonexistent PATH="$FIX/bin:$PATH" SCRIPTS_DIR="$SCRIPT_DIR"
    unset -f oc  # the gate tests' stub; main uses the fake oc on PATH
    parse_arguments() { VERSION=0.99.0; RELEASE_TYPE="$_TYPE"; SNAPSHOT_ARG="$_SNAP_ARG"; }
    check_prerequisites() { :; }
    find_release_tracker() { echo ACM-1; }
    update_step() { echo "update_step $3" >>"$MAIN_SPY"; }
    get_step() { jq -cn --arg s "${_BS_SNAP:-}" '{status: "complete", data: {snapshot: $s}}'; }
    generate_yaml() { echo "generate_yaml $SNAPSHOT_NAME" >>"$MAIN_SPY"; }
    validate_yaml() { :; }
    commit_changes() { :; }
    main 2>&1
  ) || MAIN_RC=$?
  MAIN_CALLS=$(cat "$MAIN_SPY")
}
stage_yaml() {  # <snapshot> <fixed issues as YAML flow>
  printf 'spec:\n  snapshot: %s\n  data:\n    releaseNotes:\n      issues:\n        fixed: %s\n      cves: []\n' \
    "$1" "$2" >"$FIX/root/releases/0.99/stage/submariner-0-99-0-stage-20260101-01.yaml"
}
stage_yaml submariner-0-99-old '[]'

_LS_MODE=missing run_main stage
assert_eq "stage, tag missing → stops before any work" "$MAIN_RC:$MAIN_CALLS" "1:"
_LS_MODE=tagged

snaps new:a1:b2:TestPassed old:a1:b1:TestPassed
jq '.items[0].metadata.labels += {"pac.test.appstudio.openshift.io/pull-request":"123",
  "pac.test.appstudio.openshift.io/original-prname":"bundle-on-push"}' "$FAKE_SNAPSHOTS" >"$FIX/merged.json"
mv "$FIX/merged.json" "$FAKE_SNAPSHOTS"
_BS_SNAP=submariner-0-99-old run_main stage
assert_contains "stage releases the labelled push that rebuilt the bundle after merge" "$MAIN_CALLS" "generate_yaml submariner-0-99-new"
assert_contains "newest matches → no skips" "$MAIN_OUT" "Chose snapshot submariner-0-99-new (skipped 0 newer)"

# A hand-assembled snapshot can even carry a newer bundle. It must never set
# the automatic selection's bundle boundary, but an explicit name stays usable.
for manual_label in true '' false; do
  snaps manual:a1:b2:TestPassed built:a1:b1:TestPassed
  jq --arg value "$manual_label" '.items[0].metadata.labels["submariner.io/manual-assemble"]=$value' \
    "$FAKE_SNAPSHOTS" >"$FIX/manual.json"
  mv "$FIX/manual.json" "$FAKE_SNAPSHOTS"
  run_main stage
  assert_contains "manual label '$manual_label' → automatic selection uses built snapshot" \
    "$MAIN_CALLS" "generate_yaml submariner-0-99-built"
  run_main stage --snapshot submariner-0-99-manual
  assert_contains "manual label '$manual_label' → explicit snapshot released" \
    "$MAIN_CALLS" "generate_yaml submariner-0-99-manual"
  assert_contains "manual label '$manual_label' → explicit snapshot warns" \
    "$MAIN_OUT" "WARNING: snapshot submariner-0-99-manual was assembled by hand (submariner.io/manual-assemble)"
done
cp "$FAKE_SNAPSHOTS" "$FIX/manual-and-built.json"
jq '.items = [.items[0]]' "$FAKE_SNAPSHOTS" >"$FIX/manual.json"
mv "$FIX/manual.json" "$FAKE_SNAPSHOTS"
run_main stage
assert_eq "manual-only list → stops, nothing generated" "$MAIN_RC:$MAIN_CALLS" "1:"
stage_dir="$GIT_ROOT/releases/0.99/stage"
git -C "$GIT_ROOT" init -q
stage_yaml submariner-0-99-manual '[]'
cp "$stage_dir/submariner-0-99-0-stage-20260101-01.yaml" "$stage_dir/submariner-0-99-0-stage-20260102-01.yaml"
stage_yaml submariner-0-99-old '[]'
git -C "$GIT_ROOT" add releases
git -C "$GIT_ROOT" -c user.name=Test -c user.email=test@example.com -c commit.gpgSign=false commit -qm fixture
# The newest committed YAML names the manual snapshot. Ignore local edits and a later untracked YAML.
cp "$stage_dir/submariner-0-99-0-stage-20260101-01.yaml" "$stage_dir/submariner-0-99-0-stage-20260102-01.yaml"
cp "$stage_dir/submariner-0-99-0-stage-20260101-01.yaml" "$stage_dir/submariner-0-99-0-stage-20260103-01.yaml"
run_main stage
assert_contains "manual-only recovery uses the newest committed stage YAML" "$MAIN_OUT" \
  "create-component-release.sh 0.99.0 stage --snapshot submariner-0-99-manual"
jq '.items[0].status.conditions[1].status="False"' "$FAKE_SNAPSHOTS" >"$FIX/manual.json"
mv "$FIX/manual.json" "$FAKE_SNAPSHOTS"
run_main stage --snapshot submariner-0-99-manual
assert_eq "explicit manual snapshot → still requires passing tests" "$MAIN_RC:$MAIN_CALLS" "1:"

cp "$FIX/manual-and-built.json" "$FAKE_SNAPSHOTS"
run_main stage
assert_eq "automatic build older than the committed manual stage stops before writes" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "older automatic build reports the explicit manual stage command" "$MAIN_OUT" \
  "scripts/create-component-release.sh 0.99.0 stage --snapshot submariner-0-99-manual"
jq '.items[1].metadata.creationTimestamp="2026-01-02T00:00:00Z"' "$FIX/manual-and-built.json" >"$FAKE_SNAPSHOTS"
run_main stage
assert_contains "automatic build newer than the committed manual stage is selected" "$MAIN_CALLS" "generate_yaml submariner-0-99-built"
FAKE_OC_FAIL_STAGED=submariner-0-99-manual run_main stage
assert_eq "unreadable committed manual stage stops before writes" "$MAIN_RC:$MAIN_CALLS" "1:"

# The newest committed record decides; one that can't be read must not accept a candidate.
bad="$stage_dir/submariner-0-99-0-stage-20260104-01.yaml"
for content in 'spec: [' $'spec:\n  snapshot: one\n  snapshot: two' $'spec:\n  data: {}' \
  $'spec:\n  snapshot: submariner-0-99-manual\\0x'; do
  printf '%b\n' "$content" >"$bad"
  git -C "$GIT_ROOT" add releases
  git -C "$GIT_ROOT" -c user.name=Test -c user.email=test@example.com -c commit.gpgSign=false commit -qm bad
  run_main stage
  label=${content//$'\n'/ }
  assert_eq "committed record '$label' stops before writes" "$MAIN_RC:$MAIN_CALLS" "1:"
  assert_contains "committed record '$label' is named" "$MAIN_OUT" \
    "cannot use the committed releases/0.99/stage/submariner-0-99-0-stage-20260104-01.yaml"
  [[ "$content" != *'snapshot: two'* ]] ||
    assert_contains "the lint report says why" "$MAIN_OUT" "duplication of key"
done
git -C "$GIT_ROOT" rm -qf "$bad"
git -C "$GIT_ROOT" -c user.name=Test -c user.email=test@example.com -c commit.gpgSign=false commit -qm restore

# With nothing to compare it against, a broken record is not worth a lint report.
printf 'spec: [\n' >"$bad"
git -C "$GIT_ROOT" add releases
git -C "$GIT_ROOT" -c user.name=Test -c user.email=test@example.com -c commit.gpgSign=false commit -qm bad
out=$(VERSION=0.99.0; _manual_stage_hint 2>&1) && rc=0 || rc=$?
assert_eq "broken record with no candidate: quiet success" "$rc:$out" "0:"
git -C "$GIT_ROOT" rm -qf "$bad"
git -C "$GIT_ROOT" -c user.name=Test -c user.email=test@example.com -c commit.gpgSign=false commit -qm restore

# The commit takes only the generated file, whatever else is staged.
NOTES="$FIX/commit"
git init -q "$NOTES"
git -C "$NOTES" config user.name Test
git -C "$NOTES" config user.email test@example.com
git -C "$NOTES" config commit.gpgSign false
git -C "$NOTES" commit -qm base --allow-empty
printf 'a: 1\n' >"$NOTES/other.yaml"
printf 'a: 1\n' >"$NOTES/release.yaml"
git -C "$NOTES" add other.yaml
out=$(
  get_gh_user() { echo user; }
  fork_remote() { echo fork; }
  cd "$NOTES" && YAML_FILE=release.yaml RELEASE_TYPE=stage VERSION=0.99.0 SNAPSHOT_NAME=snap && commit_changes 2>&1
) && rc=0 || rc=$?
assert_eq "component commit takes only the generated file" \
  "$rc:$(git -C "$NOTES" show --name-only --format= HEAD)" "0:release.yaml"
assert_eq "component commit leaves other staged files" "$(git -C "$NOTES" diff --cached --name-only)" "other.yaml"
assert_eq "component commit preview names only that file" \
  "$(grep -A2 '^File to commit:' <<< "$out")" $'File to commit:\n  release.yaml'

snaps new:06:b1:TestPassed mid:a1:b1:TestPassed old:a1:b1:TestPassed
: >"$OC_LOG"
run_main stage
assert_contains "newest mismatches → older match released" "$MAIN_CALLS" "generate_yaml submariner-0-99-mid"
assert_contains "newest mismatches → skip reported" "$MAIN_OUT" "(skipped 1 newer)"
assert_contains "newest mismatches → skip explained" "$MAIN_OUT" \
  "    submariner-0-99-new: component digests don't match its bundle CSV"
assert_eq "auto pick → digests checked once per candidate, bundle extracted once" \
  "$(grep -c '^image extract' "$OC_LOG"):$(grep -c 'get snapshot submariner-0-99-mid' "$OC_LOG")" "1:4"

_STALE_REV=submariner-0-99-mid ALLOW_UNVERIFIED_COMPONENT_VERSIONS=true run_main stage
assert_eq "auto-selected stale revision stops before YAML or tracker writes" "$MAIN_RC:$MAIN_CALLS" "1:"
_STALE_REV=submariner-0-99-old FAKE_RELEASED=1 run_main stage --snapshot submariner-0-99-old
assert_eq "explicit stale revision stops before idempotent completion" "$MAIN_RC:$MAIN_CALLS" "1:"
_UNREADABLE_REV=submariner-0-99-mid run_main stage
assert_eq "unverified revision stops before YAML or tracker writes" "$MAIN_RC:$MAIN_CALLS" "1:"
_UNREADABLE_REV=submariner-0-99-mid ALLOW_UNVERIFIED_COMPONENT_VERSIONS=true run_main stage
assert_contains "unverified revision override allows stage" "$MAIN_CALLS" "generate_yaml submariner-0-99-mid"
_LS_MODE=missing ALLOW_PRE_TAG_CANDIDATE=true run_main stage
assert_contains "pre-tag candidate skips tag comparison" "$MAIN_CALLS" "generate_yaml submariner-0-99-mid"

snaps new:06:b1:TestPassed mid:07:b1:TestPassed
run_main stage
assert_eq       "none match → stops, nothing generated" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "none match → newest candidate's validator output" "$MAIN_OUT" \
  "Newest mismatching candidate submariner-0-99-new:"
assert_contains "none match → points at the operator file filters" "$MAIN_OUT" "submariner-operator#4325"

snaps new:06:b1:TestPassed mid:a1:b1:TestPassed
FAKE_OC_FAIL_EXTRACT=1 run_main stage
assert_contains "unreadable bundle → stops to retry, never skips" "$MAIN_OUT" "re-run to retry"
snaps new:a1:b1:TestFail old:a1:b1:TestPassed
run_main stage
assert_contains "failing tests → skipped" "$MAIN_CALLS" "generate_yaml submariner-0-99-old"
snaps new:06:b2:TestPassed old:a1:b1:TestPassed
run_main stage
assert_eq       "earlier bundle build → never a fallback" "$MAIN_RC:$MAIN_CALLS" "1:"
_BS_SNAP=submariner-0-99-new run_main stage --snapshot submariner-0-99-old
assert_eq "explicit older passing bundle stops before YAML or tracker writes" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "explicit older passing bundle explains the stop" "$MAIN_OUT" "older than the bundle SHA update"

snaps new:06:b1:TestPassed old:a1:b1:TestPassed
run_main stage --snapshot submariner-0-99-old
assert_contains "explicit match → released as given" "$MAIN_CALLS" "generate_yaml submariner-0-99-old"
assert_lacks "explicit built snapshot → no manual warning" "$MAIN_OUT" "submariner.io/manual-assemble"
run_main stage --snapshot submariner-0-99-new
assert_eq       "explicit mismatch → stops, never replaced" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "explicit mismatch → explains" "$MAIN_OUT" "failed the bundle digest check"

# Respin before the new bundle rebuild: newer snapshots don't match the old
# bundle, so selection falls back to the one already released. That is a stale
# bundle, not a completed step.
FAKE_RELEASED=1 _BS_SNAP=submariner-0-99-new run_main stage
assert_eq       "respin before rebuild → stops" "$MAIN_RC" "1"
assert_contains "respin before rebuild → stale bundle" "$MAIN_OUT" "Stale bundle"
assert_lacks    "respin before rebuild → step not completed" "$MAIN_CALLS" "update_step complete"

echo ""
echo "=== Bundle Version Label Tests ==="

snaps new:a1:b1:TestPassed old:a1:b1:TestPassed
for label in csv-version version release; do
  for value in stale missing prefix; do
    info=$(jq --arg k "$label" --arg v "$value" \
      '.config.config |= (if $v == "missing" then del(.Labels[$k])
       elif $v == "prefix" then .Labels[$k] = (if $k == "csv-version" then "v0.99.0" else "0.99.0" end)
       else .Labels[$k] = "0.99.1" end)' <<<"$FAKE_IMAGE_INFO")
    FAKE_IMAGE_INFO="$info" run_main stage
    assert_eq "$label $value → stops before YAML or tracker writes" "$MAIN_RC:$MAIN_CALLS" "1:"
    assert_contains "$label $value → clear error" "$MAIN_OUT" "Bundle version labels do not match 0.99.0"
    assert_contains "$label $value → expected values" "$MAIN_OUT" "csv-version=0.99.0 version=v0.99.0 release=v0.99.0"
  done
done
info=$(jq '.config.config.Labels.release = "v0.99.1"' <<<"$FAKE_IMAGE_INFO")
FAKE_IMAGE_INFO="$info" ALLOW_UNVERIFIED_BUNDLE_VERSION=true run_main stage --snapshot submariner-0-99-old
assert_eq "known mismatch cannot be overridden" "$MAIN_RC:$MAIN_CALLS" "1:"
FAKE_IMAGE_INFO="$info" FAKE_RELEASED=1 run_main stage --snapshot submariner-0-99-old
assert_eq "Succeeded release still stops on mismatched labels" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "Succeeded release → mismatch error before idempotent exit" "$MAIN_OUT" "Bundle version labels do not match"

FAKE_INSPECT_FAIL=1 run_main stage
assert_eq "unreadable image labels → stops" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "unreadable image labels → explicit override" "$MAIN_OUT" "ALLOW_UNVERIFIED_BUNDLE_VERSION=true"
FAKE_IMAGE_INFO=invalid run_main stage
assert_eq "invalid inspection JSON → stops" "$MAIN_RC:$MAIN_CALLS" "1:"
FAKE_IMAGE_INFO='{"config":{"config":{"Labels":null}}}' ALLOW_UNVERIFIED_BUNDLE_VERSION=true run_main stage
assert_eq "absent labels are a known mismatch, not an unreadable image" "$MAIN_RC:$MAIN_CALLS" "1:"
FAKE_OC_FAIL_BUNDLE_GET=1 run_main stage
assert_eq "unreadable bundle image reference → stops" "$MAIN_RC:$MAIN_CALLS" "1:"
FAKE_INSPECT_FAIL=1 ALLOW_UNVERIFIED_BUNDLE_VERSION=true run_main stage
assert_eq "unreadable labels with override → succeeds" "$MAIN_RC" 0
assert_contains "unreadable labels with override → warns" "$MAIN_OUT" "WARNING: continuing with unverified bundle version"

: >"$IMAGE_LOG"
snaps new:a1:b2:TestPassed old:a1:b1:TestPassed
run_main stage --snapshot submariner-0-99-old
assert_contains "matching labels → explicit snapshot released" "$MAIN_CALLS" "generate_yaml submariner-0-99-old"
bundle_image=$(jq -r '.items[1].spec.components[] | select(.name == "submariner-bundle-0-99") | .containerImage' "$FAKE_SNAPSHOTS")
assert_contains "oc inspects selected bundle by digest" "$(cat "$IMAGE_LOG")" "image info $bundle_image"
FAKE_IMAGE_INDEX=1 run_main stage --snapshot submariner-0-99-old
assert_contains "bundle index → matching amd64 labels allow release" "$MAIN_CALLS" "generate_yaml submariner-0-99-old"
FAKE_RELEASED=1 run_main stage --snapshot submariner-0-99-old
assert_contains "matching labels → Succeeded release remains idempotent" "$MAIN_CALLS" "update_step complete"

echo ""
echo "=== Prod Tests ==="

: >"$IMAGE_LOG"
snaps new:06:b1:TestPassed old:a1:b1:TestPassed
run_main prod
assert_eq       "prod, empty stage notes → stops" "$MAIN_RC:$MAIN_CALLS" "1:"
assert_contains "prod, empty stage notes → names the override" "$MAIN_OUT" "ALLOW_EMPTY_RELEASE_NOTES=true"
_STALE_REV=submariner-0-99-old ALLOW_EMPTY_RELEASE_NOTES=true run_main prod
assert_contains "prod, notes override → warns" "$MAIN_OUT" "WARNING: continuing with no release notes"
assert_contains "prod, notes override → stage snapshot released" "$MAIN_CALLS" "generate_yaml submariner-0-99-old"
assert_eq "prod → no bundle label inspection" "$(cat "$IMAGE_LOG")" ""
stage_yaml submariner-0-99-new '[{id: ACM-1, source: issues.redhat.com}]'
run_main prod
assert_eq       "prod, digest mismatch → stops" "$MAIN_RC:$MAIN_CALLS" "1:"

echo ""
echo "=== stage skipFilter generation / prod guard Tests ==="

REPO_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKIPF="$FIX/skipfilter"; mkdir -p "$SKIPF"
gen() { (cd "$SKIPF" && "$REPO_SCRIPTS/generate-component-release.sh" "$@" 2>/dev/null); }
val() { (cd "$SKIPF" && "$REPO_SCRIPTS/validate-release-fields.sh" "$1" 2>&1); }

STAGE_F=$(gen 0.99.1 submariner-0-99-snap stage 20261209)
assert_eq "stage YAML sets boolean skipFilter true" "$(yq '.spec.data.skipFilter' "$SKIPF/$STAGE_F")" "true"
assert_eq "stage skipFilter is a YAML boolean" "$(yq '.spec.data.skipFilter | type' "$SKIPF/$STAGE_F")" "!!bool"
assert_eq "stage YAML keeps releaseNotes" "$(yq '.spec.data.releaseNotes.type' "$SKIPF/$STAGE_F")" "RHBA"
PROD_F=$(gen 0.99.1 submariner-0-99-snap prod 20261210)
assert_eq "prod YAML has no skipFilter" "$(yq '.spec.data | has("skipFilter")' "$SKIPF/$PROD_F")" "false"
assert_eq "prod YAML keeps snapshot" "$(yq '.spec.snapshot' "$SKIPF/$PROD_F")" "submariner-0-99-snap"
assert_eq "prod YAML keeps releaseNotes" "$(yq '.spec.data.releaseNotes.type' "$SKIPF/$PROD_F")" "RHBA"
assert_lacks "prod YAML has no skipFilter text" "$(cat "$SKIPF/$PROD_F")" "skipFilter"

rc=0; out=$(val "$STAGE_F") || rc=$?
assert_eq "validator accepts skipFilter on stage" "$rc" "0"
rc=0; out=$(val "$PROD_F") || rc=$?
assert_eq "validator accepts prod without skipFilter" "$rc" "0"
yq -i '.spec.data.skipFilter = true' "$SKIPF/$PROD_F"
rc=0; out=$(val "$PROD_F") || rc=$?
assert_eq "validator rejects skipFilter true on prod" "$rc" "1"
assert_contains "prod rejection explains" "$out" "stage only"
yq -i '.spec.data.skipFilter = false' "$SKIPF/$PROD_F"
rc=0; out=$(val "$PROD_F") || rc=$?
assert_eq "validator rejects any skipFilter (even false) on prod" "$rc" "1"
yq -i 'del(.spec.data.skipFilter)' "$SKIPF/$PROD_F"
awk '{print} /^  data:$/ {print "    <<: {skipFilter: true}"}' "$SKIPF/$PROD_F" >"$SKIPF/merge.yaml"
mv "$SKIPF/merge.yaml" "$SKIPF/$PROD_F"
rc=0; out=$(val "$PROD_F") || rc=$?
assert_eq "validator rejects skipFilter via YAML merge key on prod" "$rc" "1"

# The release-notes step rewrites spec.data; it must keep skipFilter (and stay idempotent).
# shellcheck source=scripts/lib/release-notes-common.sh
source "$REPO_SCRIPTS/lib/release-notes-common.sh"
NOTES_YAML=$(build_release_notes_yaml RHSA "        - id: ACM-1
          source: issues.redhat.com" "        - key: CVE-2026-0001
          component: submariner-gateway-0-99")
update_stage_yaml_data_section "$SKIPF/$STAGE_F" "$NOTES_YAML" >/dev/null
update_stage_yaml_data_section "$SKIPF/$STAGE_F" "$NOTES_YAML" >/dev/null
assert_eq "release-notes update keeps skipFilter" "$(yq '.spec.data.skipFilter' "$SKIPF/$STAGE_F")" "true"
assert_eq "release-notes update writes new type" "$(yq '.spec.data.releaseNotes.type' "$SKIPF/$STAGE_F")" "RHSA"
assert_eq "release-notes update writes the CVE" "$(yq '.spec.data.releaseNotes.cves[0].key' "$SKIPF/$STAGE_F")" "CVE-2026-0001"
assert_eq "repeated update leaves one skipFilter" "$(grep -c 'skipFilter' "$SKIPF/$STAGE_F")" "1"
assert_eq "spec keys after data survive" "$(yq '.spec.snapshot' "$SKIPF/$STAGE_F")" "submariner-0-99-snap"
rc=0; out=$(val "$STAGE_F") || rc=$?
assert_eq "updated stage YAML still validates" "$rc" "0"
# Without skipFilter (older stage YAML) the update is unchanged
yq -i 'del(.spec.data.skipFilter)' "$SKIPF/$STAGE_F"
update_stage_yaml_data_section "$SKIPF/$STAGE_F" "$NOTES_YAML" >/dev/null
assert_eq "no skipFilter stays absent" "$(yq '.spec.data | has("skipFilter")' "$SKIPF/$STAGE_F")" "false"
assert_eq "no-skipFilter update keeps notes" "$(yq '.spec.data.releaseNotes.type' "$SKIPF/$STAGE_F")" "RHSA"

# A merge key at spec level (inheriting data from an anchor) is rejected too
yq 'del(.spec.data) | .spec.releasePlan = "submariner-release-plan-prod-0-99"' "$SKIPF/$STAGE_F" >"$SKIPF/specmerge-base.yaml"
awk '{print} /^spec:$/ {print "  <<: {data: {skipFilter: true, releaseNotes: {type: RHBA}}}"}' "$SKIPF/specmerge-base.yaml" >"$SKIPF/specmerge-prod.yaml"
rc=0; out=$(val "$SKIPF/specmerge-prod.yaml") || rc=$?
assert_eq "validator rejects a spec-level merge key on prod" "$rc" "1"
assert_contains "spec-level merge rejection is the skipFilter guard" "$out" "must not be set on a prod"

# Root-level merge key is rejected on prod
{ echo "<<: {spec: {releasePlan: submariner-release-plan-prod-0-99, snapshot: s, data: {skipFilter: true, releaseNotes: {type: RHBA}}}}"; yq 'del(.spec)' "$SKIPF/$STAGE_F"; } >"$SKIPF/rootmerge-prod.yaml"
rc=0; out=$(val "$SKIPF/rootmerge-prod.yaml") || rc=$?
assert_eq "validator rejects a root-level merge key on prod" "$rc" "1"

# The release-notes step refuses (and leaves the file alone) when it would lose skipFilter
yq -i '.spec.data.skipFilter = true' "$SKIPF/$STAGE_F"
yq -i '.spec.data style="flow"' "$SKIPF/$STAGE_F"
BEFORE=$(cat "$SKIPF/$STAGE_F")
rc=0; update_stage_yaml_data_section "$SKIPF/$STAGE_F" "$NOTES_YAML" >/dev/null 2>&1 || rc=$?
assert_eq "release-notes update refuses to drop skipFilter" "$rc" "1"
assert_eq "refused update leaves the stage YAML unchanged" "$(cat "$SKIPF/$STAGE_F")" "$BEFORE"

# An unrelated skipFilter key outside spec.data survives promotion
mkdir -p "$SKIPF/h/releases/0.97/stage"
(cd "$SKIPF/h" && "$REPO_SCRIPTS/generate-component-release.sh" 0.97.1 submariner-0-97-snap stage 20261209 >/dev/null 2>&1)
HF=$(ls "$SKIPF"/h/releases/0.97/stage/*.yaml)
yq -i '.metadata.annotations.skipFilter = "keep"' "$HF"
HP=$(cd "$SKIPF/h" && "$REPO_SCRIPTS/generate-component-release.sh" 0.97.1 submariner-0-97-snap prod 20261210 2>/dev/null)
assert_eq "promotion keeps unrelated skipFilter annotation" "$(yq '.metadata.annotations.skipFilter' "$SKIPF/h/$HP")" "keep"
assert_eq "promotion still drops spec.data.skipFilter" "$(yq '.spec.data | has("skipFilter")' "$SKIPF/h/$HP")" "false"

# A hand-edited stage YAML with a flow-style key survives the sed; generation must fail
# and leave no prod file behind.
mkdir -p "$SKIPF/g/releases/0.98/stage"
(cd "$SKIPF/g" && "$REPO_SCRIPTS/generate-component-release.sh" 0.98.1 submariner-0-98-snap stage 20261209 >/dev/null 2>&1)
SF=$(ls "$SKIPF"/g/releases/0.98/stage/*.yaml)
yq -i '.spec.data style="flow"' "$SF"
rc=0; out=$(cd "$SKIPF/g" && "$REPO_SCRIPTS/generate-component-release.sh" 0.98.1 submariner-0-98-snap prod 20261210 2>&1) || rc=$?
assert_eq "prod generation fails when a flow-style skipFilter survives" "$rc" "1"
assert_contains "flow-style failure names skipFilter" "$out" "must not set skipFilter"
assert_eq "failed prod generation leaves no file" "$(ls -A "$SKIPF/g/releases/0.98/prod" 2>/dev/null | wc -l | tr -d ' ')" "0"

echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "All $PASS tests passed"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  exit 0
else
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "$FAIL of $((PASS + FAIL)) tests FAILED"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  exit 1
fi
