#!/usr/bin/env bash
# Integration tests for run_conductor main loop
# Exercises the real dispatch loop with stubbed scripts and Jira calls.
# Run: ./scripts/lib/test-conductor-integration.sh
# shellcheck disable=SC2034  # globals set here are read by run_conductor across subshell boundary
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Must be true BEFORE sourcing so the main block in autorelease.sh is skipped.
export _AUTORELEASE_TESTING=true

# Source jira-tracker.sh for step-metadata constants
unset _JIRA_TRACKER_SOURCED
source "$SCRIPT_DIR/jira-tracker.sh" 2>/dev/null || true

# Stub external calls before sourcing autorelease.sh
query_jira() { echo "[]"; }
acli() { echo "[]"; }
# shellcheck disable=SC2034  # ACM_VERSION read by conductor library via subshell boundary
calculate_acm_version() { ACM_VERSION="ACM 2.17.0"; }

source "$SCRIPT_DIR/../autorelease.sh"
_REAL_UPDATE_STEP=$(declare -f update_step)

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
assert_contains() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (expected '$3' in output)"; FAIL=$((FAIL + 1)); fi
}
assert_not_contains() {
  if ! printf '%s' "$2" | grep -qF -- "$3"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (unexpected '$3' in output)"; FAIL=$((FAIL + 1)); fi
}

# Helper: build acli-compatible comment JSON from "step:status[:data]" records.
# Produces a flat JSON array of {body: "...STEP_DATA..."} objects matching the
# format that _fetch_tracker_comments normalises before find_next_step parses it.
_build_it_comments() {
  local objs=() pair s st data
  for pair in "$@"; do
    s="${pair%%:*}"; st="${pair#*:}"
    data='{}'
    if [[ "$st" == *:* ]]; then
      data="${st#*:}"
      st="${st%%:*}"
    fi
    objs+=("$(jq -cn --arg s "$s" --arg st "$st" --argjson data "$data" \
      '{body: ("---\n```STEP_DATA\n" + ({_t:"STEP_DATA",step:$s,status:$st,data:$data} | tojson) + "\n```")}')")
  done
  [ ${#objs[@]} -eq 0 ] && echo "[]" && return
  printf '%s\n' "${objs[@]}" | jq -s '.'
}

# Set up a tmpdir for stub scripts.  GIT_ROOT will point here so run_conductor
# resolves STEP_SCRIPT paths relative to this directory.
_IT_TMPDIR=$(mktemp -d)
# shellcheck disable=SC2064  # Intentional: expand _IT_TMPDIR now, not at trap time
trap "rm -rf '$_IT_TMPDIR'" EXIT
mkdir -p "$_IT_TMPDIR/scripts"

# Create a stub script that simply exits 0.
# Args: $1=relative path under _IT_TMPDIR (e.g. "scripts/foo.sh")
_make_exit0_stub() {
  local rel="$1"
  local full="$_IT_TMPDIR/$rel"
  mkdir -p "$(dirname "$full")"
  printf '#!/bin/bash\nexport _AUTORELEASE_TESTING=true\nexit 0\n' > "$full"
  chmod +x "$full"
}

# Create a stub script that appends its step name to $_IT_LOG then exits 0.
# Args: $1=relative path  $2=step name to log
_make_logging_stub() {
  local rel="$1" step="$2"
  local full="$_IT_TMPDIR/$rel"
  mkdir -p "$(dirname "$full")"
  # $_IT_LOG is exported so the subprocess can write to it.
  printf '#!/bin/bash\nexport _AUTORELEASE_TESTING=true\necho "%s" >> "$_IT_LOG"\nexit 0\n' \
    "$step" > "$full"
  chmod +x "$full"
}

# Create exit-0 stubs for every z-stream step that has a STEP_SCRIPT.
_make_all_zstream_stubs() {
  local step
  for step in "${STEP_ORDER[@]}"; do
    local p="${STEP_SCRIPT[$step]:-}"
    if [ -n "$p" ]; then _make_exit0_stub "$p"; fi
  done
}
_make_all_zstream_stubs

echo ""
echo "=== Conductor Integration Tests ==="

# ─────────────────────────────────────────────────────────────────────────────
# IT-1: review stop
# Setup: all z-stream steps complete up to bundleShas; componentStage not_started.
# Expect: conductor runs componentStage script (level=review), prints REVIEW, exits 0.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-1: Review break (componentStage)"

_IT1_CMT=$(_build_it_comments \
  "rpmLockfiles:complete" "versionLabels:complete" "tektonTasks:complete" \
  "cveFixes:complete" "ecFixes:complete" \
  "upstreamRelease:complete" "bundleShas:complete")

_it1_rc=0
_it1_out=$(
  unset _AUTORELEASE_TESTING
  acli() { printf '%s' "$_IT1_CMT"; }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  try_auto_verify() { return 1; }
  update_step() { :; }
  # shellcheck disable=SC2034  # read by run_conductor as globals; shellcheck can't trace subshell boundary
  VERSION="0.99.1" RELEASE_TYPE="z-stream" TRACKER="FAKE-123"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
) || _it1_rc=$?

assert_contains "IT-1: output contains REVIEW" "$_it1_out" "REVIEW"
assert_not_contains "IT-1: no unknown-dispatch error" "$_it1_out" "Unknown dispatch"
assert_eq "IT-1: conductor exits 0 at review stop" "$_it1_rc" "0"

# ─────────────────────────────────────────────────────────────────────────────
# IT-2: review stop on first ready step
# Setup: all statuses empty (acli returns []); rpmLockfiles is the first z-stream
# step and is review level → conductor runs its script, prints REVIEW, and breaks.
# Note: the same-step guard can't fire for review steps — they always break
# immediately after running rather than looping (so there's no second iteration
# to compare NEXT_STEP against prev_step). The guard is exercised only for auto
# steps that exit 0 without self-marking complete (not currently in the test suite).
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-2: Review stop on first ready step (rpmLockfiles)"

_it2_rc=0
_it2_out=$(
  unset _AUTORELEASE_TESTING
  acli() { echo "[]"; }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  try_auto_verify() { return 1; }
  update_step() { :; }
  # shellcheck disable=SC2034  # read by run_conductor as globals; shellcheck can't trace subshell boundary
  VERSION="0.99.1" RELEASE_TYPE="z-stream" TRACKER="FAKE-123"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
) || _it2_rc=$?

assert_contains "IT-2: review stop message" "$_it2_out" "REVIEW"
assert_contains "IT-2: suggests re-run" "$_it2_out" "/autorelease"
assert_eq "IT-2: conductor exits 0 on review stop" "$_it2_rc" "0"

# ─────────────────────────────────────────────────────────────────────────────
# IT-3: gate stop
# Setup: all Build Readiness steps complete; upstreamRelease not_started.
# upstreamRelease is gate; try_auto_verify returns 1 (not verified).
# Expect: output contains "GATE", conductor exits 0.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-3: Gate stop (upstreamRelease)"

_IT3_CMT=$(_build_it_comments \
  "rpmLockfiles:complete" "versionLabels:complete" "tektonTasks:complete" \
  "cveFixes:complete" "ecFixes:complete")

_it3_rc=0
_it3_out=$(
  unset _AUTORELEASE_TESTING
  acli() { printf '%s' "$_IT3_CMT"; }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  try_auto_verify() { return 1; }
  update_step() { :; }
  # shellcheck disable=SC2034  # read by run_conductor as globals; shellcheck can't trace subshell boundary
  VERSION="0.99.1" RELEASE_TYPE="z-stream" TRACKER="FAKE-123"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
) || _it3_rc=$?

assert_contains "IT-3: output contains GATE" "$_it3_out" "GATE"
assert_contains "IT-3: output names the gated step" "$_it3_out" "upstreamRelease"
assert_eq "IT-3: conductor exits 0 on gate" "$_it3_rc" "0"

# ─────────────────────────────────────────────────────────────────────────────
# IT-4: review step runs and breaks — subsequent steps not reached in same run
# Setup: cveFixes, tektonTasks, ecFixes already complete; rpmLockfiles not_started.
# rpmLockfiles is review level → conductor runs it, prints REVIEW, breaks.
# versionLabels is NOT reached in the same conductor invocation.
# Note: rpmLockfiles and versionLabels are both review steps (not auto), so
# there is no multi-step auto-chain between them — each requires a fresh run.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-4: Review step runs, subsequent review step not reached (rpmLockfiles)"

_IT_LOG=$(mktemp); export _IT_LOG
_make_logging_stub "scripts/rpm-lockfile-update.sh" "rpmLockfiles"
_make_logging_stub "scripts/update-version-labels.sh" "versionLabels"

_it4_rc=0
_it4_out=$(
  unset _AUTORELEASE_TESTING
  acli() {
    local pairs=("cveFixes:complete" "tektonTasks:complete" "ecFixes:complete")
    local step
    while IFS= read -r step; do
      [ -n "$step" ] && pairs+=("${step}:complete")
    done < "$_IT_LOG"
    _build_it_comments "${pairs[@]}"
  }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  try_auto_verify() { return 1; }
  update_step() { :; }
  # shellcheck disable=SC2034  # read by run_conductor as globals; shellcheck can't trace subshell boundary
  VERSION="0.99.1" RELEASE_TYPE="z-stream" TRACKER="FAKE-123"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
) || _it4_rc=$?

_it4_ran=$(cat "$_IT_LOG" 2>/dev/null || echo "")
rm -f "$_IT_LOG"

assert_contains "IT-4: rpmLockfiles ran" "$_it4_ran" "rpmLockfiles"
assert_not_contains "IT-4: versionLabels not reached (review break)" "$_it4_ran" "versionLabels"
assert_eq "IT-4: conductor exits 0 after review stop" "$_it4_rc" "0"

# ─────────────────────────────────────────────────────────────────────────────
# IT-5: gate step without verifier shows --complete instruction
# Setup: all steps complete through fbcStageReleases; qeValidation not_started.
# qeValidation is gate but has no STEP_VERIFIER entry → conductor falls to the
# no-verifier branch which tells the operator: /autorelease VERSION --complete STEP.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-5: Gate without verifier shows --complete (qeValidation)"

_IT5_CMT=$(_build_it_comments \
  "rpmLockfiles:complete" "versionLabels:complete" "tektonTasks:complete" \
  "cveFixes:complete" "ecFixes:complete" \
  "upstreamRelease:complete" "bundleShas:complete" \
  "componentStage:complete" "releaseNotes:complete" \
  "fbcCatalogUpdate:complete" "fbcStageReleases:complete")

_it5_rc=0
_it5_out=$(
  unset _AUTORELEASE_TESTING
  acli() { printf '%s' "$_IT5_CMT"; }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  try_auto_verify() { return 1; }
  update_step() { :; }
  # shellcheck disable=SC2034  # read by run_conductor as globals; shellcheck can't trace subshell boundary
  VERSION="0.99.1" RELEASE_TYPE="z-stream" TRACKER="FAKE-123"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
) || _it5_rc=$?

assert_contains "IT-5: --complete in output" "$_it5_out" "--complete"
assert_contains "IT-5: qeValidation step named" "$_it5_out" "qeValidation"
assert_eq "IT-5: conductor exits 0 at gate without verifier" "$_it5_rc" "0"

# ─────────────────────────────────────────────────────────────────────────────
# IT-6: --complete with unknown step key is rejected
# The STEP_ORDER validation in the main block cannot be tested with
# _AUTORELEASE_TESTING=true (it lives inside the guard), but handle_step_override
# has its own STEP_TITLES membership check which rejects unknown keys. Test that
# directly — it is the same safety gate the main-block validation exposes.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-6: --complete unknown step rejected by handle_step_override"

_it6_rc=0
_it6_err=""
_orig_update_step_it6=$(declare -f update_step)
update_step() { :; }
_it6_err=$(handle_step_override "0.99.1" "unknownStep" "complete" "FAKE-123" 2>&1) || _it6_rc=$?
eval "$_orig_update_step_it6"

assert_eq "IT-6: unknown step rejected (exit 1)" "$_it6_rc" "1"
assert_contains "IT-6: error message mentions step" "$_it6_err" "unknownStep"

# ─────────────────────────────────────────────────────────────────────────────
# IT-7: version labels against one fake GitHub. Repos in _GH_WRONG have stale
# release branch Dockerfiles; repos in _GH_PR_REPOS (default: the wrong ones)
# have a fix PR in state _GH_PR. Queried PR heads go to _GH_QUERIES.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "IT-7: Version labels on Y- and Z-streams"

_GH_QUERIES=$(mktemp)
_fake_gh() {
  local repo='' head='' state=none
  if [ "$1" = api ] && [ "${2:-}" != --paginate ]; then
    [ "$_GH_WRONG" != unreadable ] || return 1
    repo="${*: -1}"; repo="${repo#repos/submariner-io/}"
    if [[ " $_GH_WRONG " == *" ${repo%%/*} "* ]]; then
      printf 'RUN go build -ldflags "-X main.version=v0.24.2"\nLABEL version="v0.24.2"\n'
    else
      printf 'RUN go build -ldflags "-X main.version=v%s"\nLABEL version="v%s"\n' "$_GH_RELEASE" "$_GH_RELEASE"
    fi
    return
  fi
  local endpoint="${*: -1}"
  repo="${endpoint#repos/submariner-io/}"; repo="${repo%%/*}"
  head="fix-version-labels-$_GH_RELEASE"
  echo "$repo $head" >> "$_GH_QUERIES"
  [[ " ${_GH_PR_REPOS-$_GH_WRONG} " != *" $repo "* ]] || state="$_GH_PR"
  if [ "$state" = none ]; then printf '[[]]'; return; fi
  jq -cn --arg repo "$repo" --arg head "$head" --arg state "$state" --arg base "release-${_GH_RELEASE%.*}" '
    [[{state:(if $state == "open" then "open" else "closed" end),
      merged_at:(if $state == "merged" then "2026-11-02T00:00:00Z" else null end),
      head:{ref:$head},base:{ref:$base},html_url:("https://example.invalid/"+$repo)}]]'
}
# Args: version, wrong repos, PR state. Sets _vl_rc and _vl_out.
_vl() {
  : > "$_GH_QUERIES"
  _vl_rc=0
  _vl_out=$(_GH_RELEASE="$1" _GH_WRONG="$2" _GH_PR="$3"; gh() { _fake_gh "$@"; }
    verify_versionLabels "$1" TEST-1 2>/dev/null) || _vl_rc=$?
}
_it7_binary="submariner-operator submariner lighthouse subctl"

# The release branch decides: a Y-stream already right needs no PRs.
_vl 0.99.0 "" none
assert_eq "IT-7 Y already right completes" "$_vl_rc" "0"
assert_eq "IT-7 Y already right says so" "$_vl_out" "Component versions match v0.99.0 on release-0.99"
# 0.25's shape: four repos compile a stale version; shipyard is right.
_vl 0.99.0 "$_it7_binary" open
assert_eq "IT-7 Y stale waits for open PRs" "$_vl_rc" "3"
assert_eq "IT-7 Y stale posts the open PRs" "$(grep -c example.invalid <<< "$_vl_out")" "4"
assert_eq "IT-7 Y stale awaits only the wrong repos, per version" \
  "$(grep -c ' fix-version-labels-0.99.0$' "$_GH_QUERIES")/$(grep -c '^shipyard' "$_GH_QUERIES" || true)" "4/0"
_GH_PR_REPOS="$_it7_binary" _vl 0.99.0 "" merged
assert_eq "IT-7 Y merged fixes complete without a shipyard PR" "$_vl_rc" "0"
_vl 0.99.0 "$_it7_binary" none
assert_eq "IT-7 stale without PRs runs the script, quietly" "$_vl_rc/$_vl_out" "1/"
_vl 0.99.0 submariner merged
assert_eq "IT-7 merged PRs that left the branch stale rerun" "$_vl_rc" "1"
_vl 0.99.0 unreadable none
assert_eq "IT-7 unreadable Dockerfiles can't be verified" "$_vl_rc" "2"
# Z-stream unchanged: every repo needs a PR, and completion keeps the links.
_vl 0.99.1 "$_it7_binary shipyard" open
assert_eq "IT-7 Z waits for open PRs" "$_vl_rc" "3"
_GH_PR_REPOS="$_it7_binary shipyard" _vl 0.99.1 "" merged
assert_eq "IT-7 Z merged PRs complete with their links" "$_vl_rc/$(grep -c example.invalid <<< "$_vl_out")" "0/5"

# Through the real conductor and tracker writes, with fake Jira: a Y-stream that
# is already right completes without dispatching the repair helper, and is left
# alone after. The tracker has no versionLabels subtask, like Y trackers created
# before the step ran on Y (0.25's ACM-48292).
_IT7_STATE=$(mktemp) _IT7_JIRA=$(mktemp) _IT_LOG=$(mktemp)
export _IT7_STATE _IT_LOG
mkdir -p "$_IT_TMPDIR/.git"
# The real script marks the step in_progress; the stub only records that.
printf '#!/bin/bash\necho versionLabels >> "$_IT_LOG"\necho versionLabels:in_progress >> "$_IT7_STATE"\n' \
  > "$_IT_TMPDIR/scripts/update-version-labels.sh"
printf '%s:complete\n' createBranches configureDownstream tektonComponents tektonBundle \
  rpmLockfiles tektonTasks cveFixes ecFixes > "$_IT7_STATE"
_it7_run() (
  unset _AUTORELEASE_TESTING
  acli() {
    case "$*" in
      *"comment list"*)
        local pairs=()
        mapfile -t pairs < "$_IT7_STATE"
        _build_it_comments "${pairs[@]}" ;;
      *"comment create"*)
        while [ "$#" -gt 1 ] && [ "$1" != --body-file ]; do shift; done
        sed -n '/^```STEP_DATA$/{n;p}' "$2" | jq -r '.step + ":" + .status' >> "$_IT7_STATE" ;;
      *) echo "acli $*" >> "$_IT7_JIRA" ;;
    esac
  }
  query_jira() { echo "query_jira $*" >> "$_IT7_JIRA"; echo "[]"; }  # no subtasks
  gh() { _GH_RELEASE=0.99.0 _GH_WRONG="" _GH_PR=none _fake_gh "$@"; }
  tracker_is_open() { return 1; }
  try_auto_close() { return 1; }
  verify_upstreamRelease() { return 1; }
  VERSION=0.99.0 RELEASE_TYPE=y-stream TRACKER="FAKE-Y"
  GIT_ROOT="$_IT_TMPDIR"
  AUTORELEASE_PUSH_LOG=$(mktemp)
  export AUTORELEASE_PUSH_LOG
  ran_pr_step="" ran_release_yaml_step="" ran_direct_push_step=""
  declare -A step_statuses=() verified_steps=()
  _AUTORELEASE_QUIET=""
  run_conductor 2>&1
  rm -f "$AUTORELEASE_PUSH_LOG"
)
_it7_out=$(_it7_run)
assert_not_contains "IT-7 Y no-op: no repair dispatched" "$_it7_out" "Version label updates: REVIEW"
_it7_out=$(_it7_run)
assert_contains "IT-7 Y no-op: verified" "$(cat "$_IT7_STATE")" "versionLabels:complete"
assert_contains "IT-7 Y no-op: advances to the upstream release" "$_it7_out" "Cut upstream release: GATE"
assert_eq "IT-7 Y no-op: complete in tracker" "$(grep '^versionLabels:' "$_IT7_STATE" | tail -1)" "versionLabels:complete"
_it7_run >/dev/null
assert_eq "IT-7 Y no-op: no script over three runs" "$(grep -c versionLabels "$_IT_LOG" || true)" "0"
assert_eq "IT-7 Y no-op: missing subtask never transitioned" "$(grep -c transition "$_IT7_JIRA" || true)" "0"
assert_contains "IT-7 Y no-op: subtask looked up" "$(cat "$_IT7_JIRA")" "Version label updates"
rm -f "$_IT7_STATE" "$_IT7_JIRA" "$_IT_LOG" "$_GH_QUERIES"

echo ""
echo "IT-7: Fresh source-fix steps check evidence before dispatching repairs"

_IT_LOG="$_IT_TMPDIR/fresh-runs"; export _IT_LOG
for _it7_step in rpmLockfiles versionLabels tektonTasks cveFixes ecFixes; do
  _it7_done=()
  for _it7_prior in rpmLockfiles versionLabels tektonTasks cveFixes ecFixes; do
    [ "$_it7_prior" != "$_it7_step" ] || break
    _it7_done+=("$_it7_prior:complete")
  done
  _IT7_CMT=$(_build_it_comments "${_it7_done[@]}")
  _make_logging_stub "${STEP_SCRIPT[$_it7_step]}" "$_it7_step"
  _it7_cases=(3 2 1 retry)
  [ "$_it7_step" != ecFixes ] || _it7_cases+=(0)
  for _it7_case in "${_it7_cases[@]}"; do
    _it7_verify_rc="$_it7_case" _it7_write_fails=false
    [ "$_it7_case" != retry ] || { _it7_verify_rc=3; _it7_write_fails=true; }
    : > "$_IT_LOG"
    _it7_rc=0
    _it7_out=$(
      unset _AUTORELEASE_TESTING
      acli() { printf '%s' "$_IT7_CMT"; }
      verify_cveFixes() { return "$_it7_verify_rc"; }
      verify_ecFixes() { return "$_it7_verify_rc"; }
      verify_tektonTasks() { return "$_it7_verify_rc"; }
      verify_rpmLockfiles() { return "$_it7_verify_rc"; }
      verify_versionLabels() { return "$_it7_verify_rc"; }
      verify_upstreamRelease() { return 2; }  # Stop after verified EC, without live tag reads.
      update_step() {
        echo "$3:$2" >> "$_IT_LOG"
        if ! $_it7_write_fails; then
          _IT7_CMT=$(_build_it_comments "${_it7_done[@]}" "$2:$3")
        fi
      }
      VERSION='0.99.1' RELEASE_TYPE='z-stream' TRACKER='FAKE-123'
      GIT_ROOT="$_IT_TMPDIR"
      AUTORELEASE_PUSH_LOG="$_IT_TMPDIR/fresh-pushes"; : > "$AUTORELEASE_PUSH_LOG"
      ran_pr_step='' ran_release_yaml_step='' ran_direct_push_step=''
      declare -A step_statuses=() verified_steps=()
      _AUTORELEASE_QUIET=''
      run_conductor 2>&1
      if [ "$_it7_verify_rc" -eq 3 ]; then
        # A new invocation reads recorded status; a failed write remains fresh.
        step_statuses=() verified_steps=()
        _AUTORELEASE_NOFETCH=''
        run_conductor 2>&1
      fi
    ) || _it7_rc=$?
    assert_eq "IT-7 $_it7_step $_it7_case: safe stop exits 0" "$_it7_rc" 0
    case "$_it7_verify_rc" in
      0)
        assert_eq 'IT-7: passing EC completes without running repair' "$(cat "$_IT_LOG")" 'complete:ecFixes'
        assert_contains 'IT-7: verified EC advances to upstream gate' "$_it7_out" 'Cannot verify Cut upstream release' ;;
      1)
        assert_eq "IT-7 $_it7_step: absent evidence runs wrapper once" "$(cat "$_IT_LOG")" "$_it7_step"
        assert_contains 'IT-7: wrapper output needs review' "$_it7_out" REVIEW ;;
      3)
        _it7_expected="in_progress:$_it7_step"
        if $_it7_write_fails; then
          _it7_expected+=$'\n'"in_progress:$_it7_step"
        fi
        assert_eq "IT-7 $_it7_step $_it7_case: pending status recorded without repair" "$(cat "$_IT_LOG")" "$_it7_expected"
        assert_contains 'IT-7: open fixes wait for merge' "$_it7_out" 'waiting for merge' ;;
      2)
        assert_eq "IT-7 $_it7_step: child and tracker untouched" "$(wc -c < "$_IT_LOG")" 0
        assert_contains 'IT-7: failed verification blocks dispatch' "$_it7_out" 'Cannot verify' ;;
    esac
  done
done

echo ""
echo 'IT-8: PR publication records Jira evidence before the review stop'
git init -q "$_IT_TMPDIR"
cat > "$_IT_TMPDIR/scripts/update-version-labels.sh" <<'STUB'
#!/bin/bash
echo versionLabels >> "$_IT_LOG"
echo '# publication queued' >> "$AUTORELEASE_PUSH_LOG"
STUB
chmod +x "$_IT_TMPDIR/scripts/update-version-labels.sh"
for _it8_case in fresh resumed push-fails; do
  _IT_LOG="$_IT_TMPDIR/jira-$_it8_case"; export _IT_LOG
  : > "$_IT_LOG"
  _it8_marker="$_IT_TMPDIR/published-$_it8_case"
  _it8_url="https://example.invalid/$_it8_case/labels"
  _it8_out=$(
    unset _AUTORELEASE_TESTING
    acli() {
      local pairs=('rpmLockfiles:complete')
      [ "$_it8_case" != resumed ] || pairs+=('versionLabels:in_progress')
      _build_it_comments "${pairs[@]}"
    }
    _try_auto_push() {
      [ "$_it8_case" != push-fails ] || return 1
      touch "$_it8_marker"
    }
    verify_versionLabels() {
      [ -f "$_it8_marker" ] || return 1
      echo "$_it8_url"
      return 3
    }
    _add_comment() { printf 'comment:%s\n' "$2" >> "$_IT_LOG"; }
    update_subtask_description() { printf 'description:%s\n' "$3" >> "$_IT_LOG"; }
    update_step() { printf 'complete:%s\n' "$2" >> "$_IT_LOG"; }
    VERSION='0.99.1' RELEASE_TYPE=z-stream TRACKER=FAKE-123 GIT_ROOT="$_IT_TMPDIR"
    AUTORELEASE_PUSH_LOG="$_IT_TMPDIR/pushes-$_it8_case"; : > "$AUTORELEASE_PUSH_LOG"
    export AUTORELEASE_PUSH_LOG
    ran_pr_step='' ran_release_yaml_step='' ran_direct_push_step=''
    declare -A step_statuses=() verified_steps=()
    _AUTORELEASE_QUIET=''
    run_conductor 2>&1
  )
  _it8_log=$(cat "$_IT_LOG")
  assert_contains "IT-8 $_it8_case: labels ran" "$_it8_log" versionLabels
  assert_contains "IT-8 $_it8_case: stops at review" "$_it8_out" REVIEW
  assert_not_contains "IT-8 $_it8_case: pending PRs stay incomplete" "$_it8_log" complete:
  if [ "$_it8_case" = push-fails ]; then
    assert_not_contains 'IT-8: failed publication creates no evidence' "$_it8_log" comment:
  else
    assert_contains "IT-8 $_it8_case: PR comment recorded" "$_it8_log" "comment:$_it8_url"
    assert_contains "IT-8 $_it8_case: subtask description recorded" "$_it8_log" 'description:## PRs'
  fi
done

echo "IT-9: Failed Jira completion cannot dispatch the next source helper"
_make_logging_stub "${STEP_SCRIPT[tektonTasks]}" tektonTasks
for _it9_case in comment-fails transition-fails success; do
  _IT_LOG="$_IT_TMPDIR/durable-$_it9_case"; export _IT_LOG
  : > "$_IT_LOG"
  _it9_out=$(
    unset _AUTORELEASE_TESTING
    eval "$_REAL_UPDATE_STEP"
    _it9_failure="$_it9_case"
    _IT9_CMT=$(_build_it_comments rpmLockfiles:complete versionLabels:in_progress)
    acli() { printf '%s' "$_IT9_CMT"; }
    verify_versionLabels() { echo 'Merged https://example.invalid/labels/1'; }
    verify_tektonTasks() { return 1; }
    update_subtask_description() { :; }
    _find_subtask() { echo TEST-SUBTASK; }
    _transition_issue() { [ "$_it9_failure" != transition-fails ]; }
    _add_comment() {
      if [[ "$2" == *STEP_DATA* ]]; then
        [ "$_it9_failure" != comment-fails ] || return 1
        echo completion >> "$_IT_LOG"
        _IT9_CMT=$(_build_it_comments rpmLockfiles:complete versionLabels:complete)
      fi
    }
    VERSION=0.99.1 RELEASE_TYPE=z-stream TRACKER=FAKE-123 GIT_ROOT="$_IT_TMPDIR"
    AUTORELEASE_PUSH_LOG="$_IT_TMPDIR/durable-pushes"; : > "$AUTORELEASE_PUSH_LOG"
    ran_pr_step='' ran_release_yaml_step='' ran_direct_push_step=''
    declare -A step_statuses=() verified_steps=()
    _AUTORELEASE_NOFETCH='' _AUTORELEASE_QUIET=''
    run_conductor 2>&1
    if [ "$_it9_case" != success ]; then
      printf 'first-run-bytes=%s\n' "$(wc -c < "$_IT_LOG")"
      _it9_failure=success
      step_statuses=() verified_steps=()
      _AUTORELEASE_NOFETCH=''
      run_conductor 2>&1
    fi
  )
  if [ "$_it9_case" != success ]; then
    assert_contains "IT-9 $_it9_case: no completion or next helper before retry" "$_it9_out" first-run-bytes=0
    assert_contains "IT-9 $_it9_case: failed completion stops" "$_it9_out" 'Cannot verify'
  fi
  assert_eq "IT-9 $_it9_case: completion precedes one helper dispatch" "$(cat "$_IT_LOG")" $'completion\ntektonTasks'
done

echo "IT-10: Real CLI reports tracker selection and override write failures"
_IT10_BIN="$_IT_TMPDIR/cli-bin"; mkdir -p "$_IT10_BIN"
export _IT10_RESPONSE="$_IT_TMPDIR/cli-response" _IT10_WRITES="$_IT_TMPDIR/cli-writes"
export _IT10_FALLBACK="$_IT_TMPDIR/cli-fallback"
export _IT10_ROOT="$_IT_TMPDIR" _IT_LOG="$_IT10_WRITES"
# Even a regression past the rejection boundary may only dispatch harmless stubs.
for _it10_step in "${STEP_ORDER[@]}"; do
  _it10_script="${STEP_SCRIPT[$_it10_step]:-}"
  [ -z "$_it10_script" ] || _make_logging_stub "$_it10_script" "dispatch:$_it10_step"
done
cat > "$_IT10_BIN/acli" <<'MOCK'
#!/usr/bin/env bash
case "${0##*/}:$*" in
  'acli:jira workitem search '*'parent = TEST-CLI AND summary ~ '*)
    echo '[{"key":"TEST-RPM","fields":{"summary":"RPM lockfile updates"}},{"key":"TEST-TEKTON","fields":{"summary":"Tekton task updates"}}]' ;;
  'acli:jira workitem search '*'key = TEST-'*) echo '[]' ;;
  'acli:jira workitem search '*)
    [ "$_IT10_CASE" != query-fails ] || exit 1
    cat "$_IT10_RESPONSE" ;;
  'acli:jira workitem comment list '*) echo '[]' ;;
  'gh:api --paginate repos/submariner-io/releases/releases '*)
    echo upstream >> "$_IT10_FALLBACK"; echo 'v0.99.1' ;;
  'git:rev-parse --show-toplevel') echo "$_IT10_ROOT" ;;
  *) printf '%s: %s\n' "${0##*/}" "$*" >> "$_IT10_WRITES"; exit 1 ;;
esac
MOCK
chmod +x "$_IT10_BIN/acli"
for _it10_tool in gh oc skopeo git; do cp "$_IT10_BIN/acli" "$_IT10_BIN/$_it10_tool"; done
for _it10_case in query-fails malformed empty-summary concatenated abandoned-upstream open-preview refresh-fails refresh-tekton-fails complete-fails; do
  case "$_it10_case" in
    query-fails) printf '[]' > "$_IT10_RESPONSE" ;;
    malformed) printf '{}' > "$_IT10_RESPONSE" ;;
    *)
      _it10_category='done' _it10_status=Closed
      _it10_title='Release Submariner 0.99.1'
      if [[ "$_it10_case" =~ ^(open-preview|empty-summary|refresh-fails|refresh-tekton-fails|complete-fails)$ ]]; then
        _it10_category=indeterminate; _it10_status='In Progress'
      fi
      [ "$_it10_case" != empty-summary ] || _it10_title=''
      jq -cn --arg category "$_it10_category" --arg status "$_it10_status" --arg title "$_it10_title" \
        '[{key:"TEST-CLI",fields:{summary:$title,status:{name:$status,statusCategory:{key:$category}}}}]' \
        > "$_IT10_RESPONSE"
      [ "$_it10_case" != concatenated ] || printf '\n[]\n' >> "$_IT10_RESPONSE" ;;
  esac
  : > "$_IT10_WRITES"
  : > "$_IT10_FALLBACK"
  _it10_args=(0.99)
  case "$_it10_case" in
    open-preview) _it10_args+=(--dry-run) ;;
    refresh-fails) _it10_args+=(--refresh rpmLockfiles) ;;
    refresh-tekton-fails) _it10_args+=(--refresh tektonTasks) ;;
    complete-fails) _it10_args+=(--complete rpmLockfiles) ;;
  esac
  _it10_rc=0
  _it10_out=$(cd "$_IT10_ROOT" && env -u _AUTORELEASE_TESTING _IT10_CASE="$_it10_case" PATH="$_IT10_BIN:$PATH" \
    bash "$_LIB_DIR/../autorelease.sh" "${_it10_args[@]}" 2>&1) || _it10_rc=$?
  _it10_expected=1
  [ "$_it10_case" != open-preview ] || _it10_expected=0
  assert_eq "IT-10 $_it10_case: exit status" "$_it10_rc" "$_it10_expected"
  if [[ "${_it10_args[1]:-}" = --refresh || "${_it10_args[1]:-}" = --complete ]]; then
    _it10_key=TEST-RPM _it10_status=$JIRA_STATUS_IN_PROGRESS _it10_action=in_progress
    [ "$_it10_case" != refresh-tekton-fails ] || _it10_key=TEST-TEKTON
    if [ "$_it10_case" = complete-fails ]; then
      _it10_status=$JIRA_STATUS_RESOLVED _it10_action=complete
    fi
    assert_eq "IT-10 $_it10_case: failed strict transition stops before writing the comment" \
      "$(cat "$_IT10_WRITES")" "acli: jira workitem transition --key $_it10_key --status $_it10_status --yes"
    assert_contains "IT-10 $_it10_case: failed override reports a write error" "$_it10_out" "Could not record ${_it10_args[2]} as $_it10_action in Jira"
    assert_not_contains "IT-10 $_it10_case: failed override does not report success" "$_it10_out" "marked as $_it10_action"
    continue
  fi
  assert_eq "IT-10 $_it10_case: no writes or release dispatch" "$(cat "$_IT10_WRITES")" ''
  if [ "$_it10_case" != abandoned-upstream ]; then
    assert_eq "IT-10 $_it10_case: no upstream fallback" "$(cat "$_IT10_FALLBACK")" ''
  fi
  if [ "$_it10_case" = open-preview ]; then
    assert_contains 'IT-10: valid open tracker reaches preview' "$_it10_out" 'Dry run: Submariner 0.99.1'
  else
    assert_not_contains "IT-10 $_it10_case: no tracker creation" "$_it10_out" 'creating one now'
  fi
done

echo 'IT-11: Refresh forces a fresh RPM check after existing PRs merge'
cat > "$_IT_TMPDIR/scripts/rpm-lockfile-update.sh" <<'STUB'
#!/bin/bash
echo rpmLockfiles >> "$_IT_LOG"
case "$_IT11_CASE" in
  post-push) echo '# publication queued' >> "$AUTORELEASE_PUSH_LOG" ;;
  no-op) echo rpmLockfiles:complete >> "$_IT11_STATE" ;;
  updater-fails) echo 'Every repo reported no changes. Jira write failed.' >&2; exit 1 ;;
esac
STUB
chmod +x "$_IT_TMPDIR/scripts/rpm-lockfile-update.sh"
export _IT_LOG="$_IT_TMPDIR/rpm-runs" _IT11_STATE="$_IT_TMPDIR/rpm-state" _IT11_CASE
_IT11_PENDING='rpmLockfiles:in_progress:{"refresh":true}'
_IT11_CLEARED='rpmLockfiles:in_progress:{"refresh":false}'
for _IT11_CASE in merged open legacy-data completed post-push no-op updater-fails cleared requested-again; do
  : > "$_IT_LOG"
  _it11_records=(rpmLockfiles:complete "$_IT11_PENDING")
  case "$_IT11_CASE" in
    legacy-data) _it11_records+=('rpmLockfiles:in_progress:"legacy"') ;;
    completed) _it11_records+=(rpmLockfiles:complete rpmLockfiles:in_progress) ;;
    cleared) _it11_records+=("$_IT11_CLEARED") ;;
    requested-again) _it11_records=(rpmLockfiles:complete "$_IT11_CLEARED" "$_IT11_PENDING") ;;
  esac
  printf '%s\n' "${_it11_records[@]}" > "$_IT11_STATE"
  _it11_run() (
    unset _AUTORELEASE_TESTING
    acli() {
      local records=()
      mapfile -t records < "$_IT11_STATE"
      _build_it_comments "${records[@]}"
    }
    verify_rpmLockfiles() {
      if [ "$_IT11_CASE" = open ]; then
        echo 'Open https://example.invalid/rpm/1'
        return 3
      fi
      [ "$_IT11_CASE" != post-push ] || echo verify-rpm >> "$_IT_LOG"
      echo 'Merged https://example.invalid/rpm/1'
    }
    verify_versionLabels() { return 2; }  # Stop before any live verification.
    _add_comment() { :; }
    update_subtask_description() { :; }
    _try_auto_push() {
      [ "$_IT11_CASE" = post-push ] || return 1
      echo auto-push >> "$_IT_LOG"
    }
    update_step() {
      printf '%s:%s\n' "$2" "$3" >> "$_IT_LOG"
      printf '%s:%s:%s\n' "$2" "$3" "$4" >> "$_IT11_STATE"
    }
    VERSION=0.99.1 RELEASE_TYPE=z-stream TRACKER=FAKE-123 GIT_ROOT="$_IT_TMPDIR"
    AUTORELEASE_PUSH_LOG="$_IT_TMPDIR/rpm-pushes"; : > "$AUTORELEASE_PUSH_LOG"
    export AUTORELEASE_PUSH_LOG
    ran_pr_step='' ran_release_yaml_step='' ran_direct_push_step=''
    declare -A step_statuses=() verified_steps=()
    _AUTORELEASE_NOFETCH='' _AUTORELEASE_QUIET=''
    run_conductor 2>&1
  )
  _it11_rc=0
  _it11_out=$(_it11_run) || _it11_rc=$?
  case "$_IT11_CASE" in
    merged)
      assert_eq 'IT-11: successful updater exit leaves refresh pending' "$(tail -1 "$_IT11_STATE")" "$_IT11_PENDING"
      assert_eq 'IT-11: refresh runs the updater once' "$(cat "$_IT_LOG")" 'rpmLockfiles'
      assert_eq 'IT-11: refresh run exits successfully' "$_it11_rc" 0
      assert_contains 'IT-11: refresh run stops for review' "$_it11_out" 'REVIEW'
      assert_contains 'IT-11: unrecorded no-change run has a manual fallback' "$_it11_out" \
        'If every repo reported no changes but the step was not recorded'
      assert_contains 'IT-11: fallback names the completion command' "$_it11_out" '/autorelease 0.99.1 --complete rpmLockfiles'
      _IT11_CASE=no-op
      _it11_out=$(_it11_run)
      assert_eq 'IT-11: post-merge run dispatches the updater again' "$(cat "$_IT_LOG")" $'rpmLockfiles\nrpmLockfiles'
      assert_eq 'IT-11: post-merge no-op records completion' "$(tail -1 "$_IT11_STATE")" 'rpmLockfiles:complete' ;;
    open)
      assert_eq 'IT-11: refreshed RPM with open PRs does not dispatch or complete' "$(cat "$_IT_LOG")" ''
      assert_contains 'IT-11: refreshed RPM waits for open PRs' "$_it11_out" 'waiting for merge' ;;
    legacy-data)
      assert_eq 'IT-11: refresh survives a later record with non-object data' \
        "$(cat "$_IT_LOG")" 'rpmLockfiles' ;;
    completed)
      assert_eq 'IT-11: completion clears the refresh for a later ordinary in_progress record' \
        "$(cat "$_IT_LOG")" 'rpmLockfiles:complete' ;;
    post-push)
      assert_eq 'IT-11: post-push RPM recheck does not complete from old merges' \
        "$(cat "$_IT_LOG")" $'verify-rpm\nrpmLockfiles\nauto-push\nverify-rpm' ;;
    no-op)
      assert_eq 'IT-11: no-op updater records completion' "$(tail -1 "$_IT11_STATE")" 'rpmLockfiles:complete'
      _it11_out=$(_it11_run)
      assert_contains 'IT-11: next run advances past completed RPM' "$_it11_out" 'Cannot verify Version label updates'
      assert_eq 'IT-11: next run skips the completed RPM updater' "$(cat "$_IT_LOG")" 'rpmLockfiles' ;;
    updater-fails)
      assert_eq 'IT-11: updater failure propagates' "$_it11_rc" 1
      assert_eq 'IT-11: failed updater runs once' "$(cat "$_IT_LOG")" 'rpmLockfiles'
      assert_contains 'IT-11: a no-change run that fails to record completion has a fallback' "$_it11_out" '--complete rpmLockfiles'
      assert_not_contains 'IT-11: failed updater leaves refresh pending' "$(cat "$_IT11_STATE")" "$_IT11_CLEARED" ;;
    cleared)
      assert_eq 'IT-11: refresh:true followed by refresh:false is cleared' "$(cat "$_IT_LOG")" 'rpmLockfiles:complete' ;;
    requested-again)
      assert_eq 'IT-11: refresh:false followed by refresh:true dispatches the updater' \
        "$(head -1 "$_IT_LOG")" 'rpmLockfiles' ;;
  esac
done

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then echo "All $PASS tests passed"
else echo "$FAIL FAILED, $PASS passed"; fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
[ "$FAIL" -eq 0 ] || exit 1
