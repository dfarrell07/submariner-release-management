#!/usr/bin/env bash
# Autorelease conductor: find the next ready release step and run it
#
# Usage: autorelease.sh <version> [--complete STEP | --refresh STEP | --close]
#
# <version> may be a full patch (0.25.1) or a 2-segment stream (0.25), which is
# auto-resolved to the target patch version. Walks the release dependency graph,
# finds the first step that is ready (all deps complete, step not done), and
# either runs it or prints guidance. Chains consecutive auto steps. Stops at
# gate, review, hint, or manual steps.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/platform.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_ROOT="$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel 2>/dev/null || echo "")"
_LIB_DIR="$SCRIPT_DIR/lib"
# shellcheck source=lib/jira-tracker.sh
source "$_LIB_DIR/jira-tracker.sh"
# shellcheck source=lib/dockerfile-version.sh
source "$_LIB_DIR/dockerfile-version.sh"
# Registry-only shipped signals for auto-close (no cluster login): prod bundle
# tag check + operator-index bundle content check, and the per-release OCP scope.
# shellcheck source=lib/prod-bundle.sh
source "$_LIB_DIR/prod-bundle.sh"
# shellcheck source=lib/fbc-scope.sh
source "$_LIB_DIR/fbc-scope.sh"

usage() {
  echo "Usage: $0 <version> [--complete STEP | --refresh STEP | --close]"
  echo "  Run ready release steps, chaining consecutive auto steps"
  echo "  Stops at gate, hint, review, or manual steps"
  echo ""
  echo "Options:"
  echo "  --dry-run         Preview what would run next and what it would write,"
  echo "                    without executing or writing anything (read-only)"
  echo "  --complete STEP   Mark STEP as complete (skip the conductor loop)"
  echo "  --refresh STEP    Reset STEP to in_progress (re-run on next invocation)"
  echo "  --close           Mark the release done: resolve the tracker and its"
  echo "                    subtasks. Run only after confirming the prod releases"
  echo "                    shipped — the conductor can't verify that itself"
  echo ""
  echo "Example: $0 0.25.1"
  echo "         $0 0.25     # auto-detects the target patch version"
  echo "         $0 0.25.1 --complete cveFixes"
  echo "         $0 0.25.1 --refresh bundleShas"
  echo "         $0 0.25.1 --dry-run  # preview the chain, run/write nothing"
  echo "         $0 0.25.1 --close    # after the release has shipped"
}

# Resolve a 2-segment version (0.24) to a specific patch version.
# Strategy: 1) Jira tracker, 2) downstream in-progress, 3) latest released
#           (downstream prod YAMLs + upstream GitHub Releases), 4) default .0
# Output: "version:source" where source is tracker, in-progress, upstream, released, or default.
_resolve_version() {
  local major_minor="$1"

  # Keep terminal history so fallback cannot select a completed/abandoned attempt.
  # An outage is not evidence that no open tracker exists.
  local tracker_result
  tracker_result=$(query_jira --jql "project = ACM AND labels = release-tracking AND labels = submariner AND issuetype = Task" --fields "summary,status" 2>/dev/null) || {
    echo "ERROR: Could not read Jira release trackers; refusing to infer a release version." >&2
    return 1
  }
  if ! jq -es 'length == 1 and (.[0] | type == "array" and all(.[];
    (.fields.summary | type == "string" and length > 0) and
    (.fields.status.statusCategory.key | . == "new" or . == "indeterminate" or . == "done")))' \
      <<< "$tracker_result" >/dev/null 2>&1; then
    echo "ERROR: Invalid Jira release tracker response; refusing to infer a release version." >&2
    return 1
  fi

  local candidate
  candidate=$(_resolve_version_candidate "$major_minor" "$tracker_result") || return 1
  if ! jq -e --arg title "Release Submariner ${candidate%%:*}" '
    all(.[]; .fields.summary != $title or .fields.status.statusCategory.key != "done")' \
      <<< "$tracker_result" >/dev/null; then
    echo "ERROR: Cannot safely select ${candidate%%:*}: completed/abandoned tracker or failed state check. Choose the full release version explicitly." >&2
    return 1
  fi
  printf '%s\n' "$candidate"
}

# Resolve from validated Jira data and read-only downstream/upstream sources.
_resolve_version_candidate() {
  local major_minor="$1" tracker_result="$2"
  local tracked
  tracked=$(jq -r --arg mm "$major_minor" '
    [.[] | select(.fields.status.statusCategory.key != "done") | .fields.summary |
     select(startswith("Release Submariner " + $mm + ".")) |
     capture("^Release Submariner (?<ver>[0-9]+\\.[0-9]+\\.[0-9]+)\\z") |
     .ver] |
    sort_by(split(".") | map(tonumber)) |
    last // empty
  ' <<< "$tracker_result") || return 1

  if [ -n "$tracked" ]; then
    echo "${tracked}:tracker"
    return 0
  fi

  # Strategy 2: downstream in-progress (stage YAML exists, no matching prod)
  local ds_result
  ds_result=$(_latest_downstream_version "$major_minor")
  if [ -n "$ds_result" ]; then
    local ds_ver="${ds_result%%:*}"
    local ds_state="${ds_result#*:}"
    if [ "$ds_state" = "in-progress" ]; then
      echo "${ds_ver}:in-progress"
      return 0
    fi
  fi

  # Strategy 3: latest released (downstream prod vs upstream GitHub Releases)
  local ds_prod=""
  [ -n "$ds_result" ] && ds_prod="${ds_result%%:*}"

  local upstream
  upstream=$(_latest_upstream_release "$major_minor")

  if [ -z "$ds_prod" ] && [ -z "$upstream" ]; then
    echo "${major_minor}.0:default"
    return 0
  fi

  local latest
  if [ -z "$ds_prod" ]; then
    latest="$upstream"
  elif [ -z "$upstream" ]; then
    latest="$ds_prod"
  else
    latest=$(printf '%s\n%s\n' "$ds_prod" "$upstream" | sort -V | tail -1)
  fi

  # upstream > ds_prod: a GitHub release exists that hasn't shipped through Konflux yet — target it.
  # Otherwise: latest shipped, so bump to the next patch as the new target.
  if [ -n "$upstream" ] && [ "$upstream" != "$ds_prod" ] && [ "$latest" = "$upstream" ]; then
    echo "${upstream}:upstream"
    return 0
  fi

  local patch="${latest##*.}"
  local next=$((patch + 1))
  echo "${major_minor}.${next}:released"
}

_latest_downstream_version() {
  local mm="$1"
  local stage_vers prod_vers
  stage_vers=$(find "$GIT_ROOT/releases/$mm/stage/" -maxdepth 1 \
    -name "submariner-*-stage-*.yaml" -type f 2>/dev/null | \
    sed -nE 's/.*submariner-([0-9]+-[0-9]+-[0-9]+)-stage-.*/\1/p' | \
    tr '-' '.' | sort -V -u) || true
  prod_vers=$(find "$GIT_ROOT/releases/$mm/prod/" -maxdepth 1 \
    -name "submariner-*-prod-*.yaml" -type f 2>/dev/null | \
    sed -nE 's/.*submariner-([0-9]+-[0-9]+-[0-9]+)-prod-.*/\1/p' | \
    tr '-' '.' | sort -V -u) || true

  [ -z "$stage_vers" ] && [ -z "$prod_vers" ] && return 0

  local latest_stage
  latest_stage=$(echo "$stage_vers" | tail -1)
  if [ -n "$latest_stage" ] && ! echo "$prod_vers" | grep -qxF "$latest_stage"; then
    echo "${latest_stage}:in-progress"
    return 0
  fi

  local latest_prod
  latest_prod=$(echo "$prod_vers" | tail -1)
  [ -n "$latest_prod" ] && echo "${latest_prod}:complete"
}

_latest_upstream_release() {
  local mm="$1"
  local version
  version=$(timeout 30 gh api --paginate "repos/submariner-io/releases/releases" \
    --jq ".[] | select(.prerelease == false and .draft == false) | .tag_name | select(startswith(\"v${mm}.\"))" \
    2>/dev/null | sed 's/^v//' | sort -V | tail -1) || return 0
  if echo "$version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "$version"
  fi
}

# --- Core logic: find_next_step ---
# Sets globals: NEXT_STEP, NEXT_REASON.
# Uses globals: step_statuses (associative array, pre-populated by caller or fetched here).
NEXT_STEP=""
NEXT_REASON=""

# step_statuses is populated by find_next_step (fetched from Jira) or seeded by
# the caller (tests, run_dry_run). Declared -A at file scope — OUTSIDE the main
# _AUTORELEASE_TESTING guard — because run_dry_run dispatches from the one-shot
# block (before the main loop's own `declare -A`) and writes string keys into it;
# under `set -u` a string subscript on an array never declared -A would
# arithmetic-evaluate an unset key and abort. Tests seed it before every walk.
declare -A step_statuses=()
declare -A step_refresh=()
# Per-step snapshot cache (populated alongside step_statuses from all_comments).
# Enables inline staleness checks in the complete arm without extra Jira fetches.
declare -A step_snaps=()
# Per-step timestamp cache (populated alongside step_statuses from all_comments).
# Enables inline time-based staleness checks in the complete arm.
declare -A step_timestamps=()

find_next_step() {
  # version/release_type/tracker are all used below (error hints, step_applies_to_release,
  # and the acli fetch key respectively) — no suppression needed.
  local version="$1"
  local release_type="$2"
  local tracker="$3"

  # Safety: jq -e 'type=="array"' rejects null/object returns from acli
  # (jq empty would accept them), preventing re-dispatch from step 1 on
  # partial reads, rate-limits, or auth failures.
  # Skip entirely under _AUTORELEASE_TESTING/NOFETCH — seeded state must not be wiped.
  if [ "${_AUTORELEASE_TESTING:-}" != "true" ] && [ "${_AUTORELEASE_NOFETCH:-}" != "1" ]; then
    local all_comments fetch_rc=0
    all_comments=$(_fetch_tracker_comments "$tracker") || fetch_rc=$?
    if [ "$fetch_rc" -ne 0 ]; then
      echo "" >&2
      echo "❌ Could not read tracker state from Jira (acli exit $fetch_rc)" >&2
      echo "   Refusing to proceed — re-running steps from an empty read is unsafe." >&2
      echo "   Check Jira auth/network, then re-run: /autorelease $version" >&2
      exit 1
    fi

    if [ -z "$all_comments" ] || ! printf '%s' "$all_comments" | jq -e 'type=="array"' >/dev/null 2>&1; then
      echo "" >&2
      echo "❌ Tracker read from Jira was empty or not a JSON array" >&2
      echo "   Refusing to proceed — re-running steps from a bad read is unsafe." >&2
      echo "   Check Jira auth/network, then re-run: /autorelease $version" >&2
      exit 1
    fi

    # MUST stay inside the fetch guard: NOFETCH/dry-run relies on the preserved
    # in-memory array to advance the sim across re-walks.
    step_statuses=()
    step_refresh=()
    step_snaps=()
    # Keep the nonempty refresh column before snapshot: read collapses empty TSV fields.
    while IFS=$'\t' read -r skey sstatus srefresh ssnap ststamp; do
      [ -n "$skey" ] || continue
      step_statuses[$skey]="$sstatus"
      [ "$srefresh" = true ] && step_refresh[$skey]=true
      [ -n "$ssnap" ] && step_snaps[$skey]="$ssnap"
      [ -n "$ststamp" ] && step_timestamps[$skey]="$ststamp"
    done < <(printf '%s' "$all_comments" | jq -r '
      [.[] | .body // empty |
       capture("```STEP_DATA\\n(?<json>\\{[^`]+)\\n```"; "g") // empty |
       .json] |
      map(fromjson? // empty) |
      map(select(._t == "STEP_DATA")) |
      group_by(.step)[] |
      (reduce .[] as $record (false;
        ($record.data | (objects // {}) | .refresh) as $requested |
        if $record.status == "complete" then false
        elif ($requested | type) == "boolean" then $requested
        else . end)) as $refresh |
      last | [.step, .status, $refresh, ((.data | objects | .snapshot) // ""), (.timestamp // "")] | @tsv
    ' 2>/dev/null)
  fi

  for step in "${STEP_ORDER[@]}"; do
    step_applies_to_release "$step" "$release_type" || continue

    local status="${step_statuses[$step]:-}"

    if [ "$status" = "complete" ]; then
      [ "${_AUTORELEASE_QUIET:-}" != "true" ] && echo "  ✓ ${STEP_TITLES[$step]:-$step}: done" >&2
      # Advisory snapshot-staleness check (uses cached step_snaps — no extra
      # Jira fetch). If bundleShas recorded a newer snapshot since this step
      # completed, warn so the operator knows to --refresh before proceeding.
      if [ "${_AUTORELEASE_QUIET:-}" != "true" ] && \
         [ "${STALENESS_RULES[$step]:-}" = "snapshot" ]; then
        local _step_snap="${step_snaps[$step]:-}"
        local _bundle_snap="${step_snaps[bundleShas]:-}"
        if [ -n "$_step_snap" ] && [ -n "$_bundle_snap" ] && \
           [ "$_step_snap" != "$_bundle_snap" ]; then
          echo "  ⚠ ${STEP_TITLES[$step]:-$step}: stale — snapshot changed since completion" >&2
          echo "    Consider: /autorelease $version --refresh $step" >&2
        fi
      fi
      # Advisory time-based staleness check (uses cached step_timestamps — no
      # extra Jira fetch). cveFixes and rpmLockfiles have a 3d rule; warn when
      # the step was completed more than that many days ago so the operator
      # knows to --refresh before proceeding.
      if [ "${_AUTORELEASE_QUIET:-}" != "true" ]; then
        local _rule="${STALENESS_RULES[$step]:-}"
        # Once upstreamRelease is complete the tag exists, so CVE fixes are not redone
        # (retarget/re-release/retry; see .agents/workflows/skip-completed-steps.md).
        # A --refresh suggestion there would be wrong, so don't raise the age warning.
        if [ "$step" = "cveFixes" ] && [ "${step_statuses[upstreamRelease]:-}" = "complete" ]; then
          _rule=""
        fi
        if [[ "$_rule" =~ ^[0-9]+d$ ]]; then
          local _ts="${step_timestamps[$step]:-}"
          if [ -n "$_ts" ]; then
            local _days="${_rule%d}"
            local _ep _now _age _max
            _ep=$(date -d "$_ts" +%s 2>/dev/null || echo 0)
            _now=$(date +%s 2>/dev/null || echo 0)
            _age=$((_now - _ep))
            _max=$((_days * 86400))
            if [ "$_age" -gt "$_max" ]; then
              local _age_d=$((_age / 86400))
              echo "  ⚠ ${STEP_TITLES[$step]:-$step}: stale — completed ${_age_d}d ago (limit: ${_days}d)" >&2
              echo "    Consider: /autorelease $version --refresh $step" >&2
            fi
          fi
        fi
      fi
      continue
    fi

    # Check if all deps are satisfied
    local deps="${STEP_DEPENDENCIES[$step]:-}"
    local all_deps_met=true
    if [ -n "$deps" ]; then
      IFS=',' read -ra dep_arr <<< "$deps"
      for dep in "${dep_arr[@]}"; do
        [ -z "$dep" ] && continue
        step_applies_to_release "$dep" "$release_type" || continue
        local dep_status="${step_statuses[$dep]:-}"
        if [ "$dep_status" != "complete" ]; then
          all_deps_met=false
          break
        fi
      done
    fi

    if [ "$all_deps_met" = "false" ]; then
      continue
    fi

    # Found the next ready step
    NEXT_STEP="$step"
    local level="${AUTOMATION_LEVEL[$step]:-auto}"
    local script="${STEP_SCRIPT[$step]:-}"
    local hint="${STEP_SKILL_HINT[$step]:-}"

    if [ "$level" = "gate" ]; then
      NEXT_REASON="gate"
    elif [ -n "$script" ]; then
      NEXT_REASON="run"
    elif [ -n "$hint" ]; then
      NEXT_REASON="hint"
    else
      NEXT_REASON="manual"
    fi
    return 0
  done

  NEXT_STEP=""
  NEXT_REASON="all_done"
  return 0
}

# --- Step override: --complete / --refresh ---
# Callable from tests (outside the _AUTORELEASE_TESTING guard).
handle_step_override() {
  local version="$1"
  local step_key="$2"
  local action="$3"   # "complete" or "in_progress"
  local tracker="$4"

  if [ -z "$step_key" ]; then
    echo "ERROR: Step key must not be empty" >&2
    return 1
  fi

  # Validate step_key exists in STEP_TITLES
  if [ -z "${STEP_TITLES[$step_key]+_}" ]; then
    echo "ERROR: Unknown step key '$step_key'" >&2
    echo "Valid step keys:" >&2
    for k in "${STEP_ORDER[@]}"; do
      echo "  $k  (${STEP_TITLES[$k]})" >&2
    done
    return 1
  fi

  # Snapshot-staleness steps completed by hand (e.g. qeValidation via --complete)
  # must record the bundleShas snapshot they signed off against, or their
  # STALENESS_RULES entry is dead (an empty .data.snapshot always reads "fresh").
  local data="{}"
  if [ "$action" = "complete" ] && [ "${STALENESS_RULES[$step_key]:-}" = "snapshot" ]; then
    data=$(snapshot_step_data "$version" "$tracker")
  elif [ "$action" = "in_progress" ] && [ "$step_key" = "rpmLockfiles" ]; then
    # Merged PRs alone must not complete a refreshed RPM step; see find_next_step.
    data='{"refresh":true}'
  fi

  # Manual completion must keep the PR's pre-rebuild baseline for componentStage.
  # Take the shipping snapshot from this strict read too: the read above warns and
  # returns {} on a Jira failure.
  if [ "$action" = "complete" ] && [ "$step_key" = "bundleShas" ]; then
    local bundle_data
    bundle_data=$(get_step "$version" "$step_key" "$tracker") || return 1
    data=$(jq -cs '.[0].data |
      (if ((.snapshot? // null) | type == "string" and length > 0) then {snapshot} else {} end) +
      {sourceSnapshot: (.sourceSnapshot? // null)}' <<< "$bundle_data") || return 1
  fi

  # Release-YAML steps (componentStage, componentProd) need releaseName stored so
  # downstream steps (fbcCatalogUpdate) can verify the release Succeeded. When
  # completing by hand, auto-detect the latest YAML for the full version and type.
  if [ "$action" = "complete" ]; then
    local _rel_type=""
    case "$step_key" in
      componentStage) _rel_type="stage" ;;
      componentProd)  _rel_type="prod" ;;
    esac
    if [ -n "$_rel_type" ]; then
      local _ver_stream="${version%.*}"
      local _ver_full_dash="${version//./-}"
      local _rel_dir="$GIT_ROOT/releases/$_ver_stream/$_rel_type"
      local _rel_pattern="submariner-${_ver_full_dash}-${_rel_type}-*.yaml"
      local _yaml=""
      # Match create-component-release.sh's filename order; checkout mtimes are arbitrary.
      _yaml=$(find "$_rel_dir" -maxdepth 1 -name "$_rel_pattern" -type f 2>/dev/null | sort | tail -1 || true)
      if [ -z "$_yaml" ]; then
        echo "ERROR: No release YAML matches $_rel_dir/$_rel_pattern" >&2
        echo "  Please update your checkout or generate the release, apply it and wait for Released=True before retrying --complete $step_key." >&2
        return 1
      fi
      local _rel_name _snap
      if ! _rel_name=$(yq -r '.metadata.name // ""' "$_yaml") || [ "$_rel_name" != "$(basename "$_yaml" .yaml)" ]; then
        echo "ERROR: .metadata.name in $_yaml must match the filename without .yaml" >&2
        return 1
      fi
      if ! _snap=$(yq -r '.spec.snapshot // ""' "$_yaml") || [ -z "$_snap" ]; then
        echo "ERROR: $_yaml must contain a non-empty .spec.snapshot" >&2
        return 1
      fi
      data=$(jq -n --arg name "$_rel_name" --arg snap "$_snap" --arg type "$_rel_type" \
        '{releaseName:$name,snapshot:$snap,type:$type}' | jq -c .) || data="{}"
      echo "  (releaseName: $_rel_name, snapshot: $_snap)" >&2
    fi
  fi

  update_step "$version" "$step_key" "$action" "$data" "$tracker" --strict || {
    echo "ERROR: Could not record $step_key as $action in Jira for $version (tracker: $tracker)" >&2
    return 1
  }
  if [ "$step_key" = bundleShas ] && [ "$action" = complete ] && ! jq -e '.snapshot' <<< "$data" >/dev/null; then
    echo "WARNING: Without a recorded shipping snapshot, earlier stage and QE results will not be flagged stale." >&2
    echo "Rerun the bundle SHA update after the rebuild to record the shipping snapshot." >&2
  fi
  echo "Step '$step_key' marked as $action for $version (tracker: $tracker)" >&2

  return 0
}

# --- Mark a finished release's tracker done (resolve parent + subtasks) ---
# Explicit, human-invoked (--close). The manual fallback for auto-close: a
# deliberate human action — same principle as apply/push — for when the operator
# knows the release shipped but the registry probes can't confirm it (auth/network
# gaps, or a scope the date-window heuristic can't resolve).
handle_close() {
  local version="$1"

  echo "" >&2
  close_release_tracker "$version" "Release $version complete"
  return 0
}

# --- Auto-close: resolve the tracker IFF the release provably shipped ---
# Pure verdict (no I/O, unit-tested): close only when the component bundle is
# confirmed live AND we resolved a non-empty OCP scope AND every scoped operator
# index lists the bundle. Any shortfall -> skip, the safe direction: a false
# "skip" just leaves the tracker for manual --close, whereas a false "close"
# would wrongly resolve an unshipped release.
# Args: $1 bundle_verdict (shipped|...), $2 scope_count, $3 present_count.
# Echoes: close | skip
auto_close_verdict() {
  local bundle_verdict="$1" scope_count="$2" present_count="$3"
  if [ "$bundle_verdict" = shipped ] && [ "$scope_count" -gt 0 ] && [ "$present_count" -eq "$scope_count" ]; then
    echo close
  else
    echo skip
  fi
}

# I/O wrapper (item 9): at a successful release end, resolve the tracker IFF the
# release is provably live in production. Registry-only, no cluster login:
#   1. prod_bundle_shipped   — component prod bundle live (skopeo; cheap gate)
#   2. get_fbc_ocp_scope     — which OCP versions THIS release targeted (files)
#   3. prod_index_has_bundle — every in-scope operator index lists bundle-vX.Y.Z
#      (oc image extract; the user-facing "installable via OperatorHub" signal)
# Probe-failure != absence: any unknown (missing tools, unreachable registry, an
# index not yet carrying the bundle) -> hold off and leave --close to the human.
# The expensive per-index probes run only after the cheap bundle gate passes.
# Prints its evidence to stderr. Returns 0 if it closed the tracker, 1 otherwise
# (caller then prints the standard terminal summary). Uses globals GIT_ROOT,
# FBC_OCP_VERSIONS, and (via close_release_tracker) the Jira helpers. Defined
# outside the _AUTORELEASE_TESTING guard so tests can drive auto_close_verdict.
try_auto_close() {
  local version="$1"

  # Need the probe tools; without them we can't confirm shipped, so hold off.
  local missing=()
  command -v skopeo >/dev/null 2>&1 || missing+=(skopeo)
  command -v jq >/dev/null 2>&1 || missing+=(jq)
  command -v oc >/dev/null 2>&1 || missing+=(oc)
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "" >&2
    echo "ℹ️  Auto-close skipped: need ${missing[*]} to verify the release shipped." >&2
    echo "    Once shipped, close manually: /autorelease $version --close" >&2
    return 1
  fi

  # Cheap gate first: is the component prod bundle live? (sets PROD_BUNDLE_*)
  prod_bundle_shipped "$version"
  if [ "$PROD_BUNDLE_VERDICT" != shipped ]; then
    echo "" >&2
    case "$PROD_BUNDLE_VERDICT" in
      not-shipped) echo "ℹ️  Auto-close skipped: prod bundle for $version not live in the registry yet." >&2 ;;
      *)           echo "ℹ️  Auto-close skipped: could not reach the prod bundle registry to verify $version." >&2 ;;
    esac
    echo "    Once shipped, close manually: /autorelease $version --close" >&2
    return 1
  fi

  # Which OCP versions did THIS release target? (date-window match, files only)
  local mm="${version%.*}" dash="${version//./-}" scope
  scope=$(get_fbc_ocp_scope "$GIT_ROOT" "$mm" "$dash" prod "$FBC_OCP_VERSIONS")
  if [ -z "$scope" ]; then
    echo "" >&2
    echo "ℹ️  Auto-close skipped: could not determine $version's OCP scope from releases/fbc/*/prod." >&2
    echo "    Once shipped, close manually: /autorelease $version --close" >&2
    return 1
  fi

  # Every in-scope operator index must list bundle-v$version before we close.
  local ocp verdict present=() pending=()
  for ocp in $scope; do
    verdict=$(prod_index_has_bundle "$ocp" "$version")
    case "$verdict" in
      present) present+=("${ocp//-/.}") ;;
      *)       pending+=("${ocp//-/.}($verdict)") ;;
    esac
  done

  local scope_count present_count
  scope_count=$(echo "$scope" | wc -w)
  present_count=${#present[@]}

  if [ "$(auto_close_verdict "$PROD_BUNDLE_VERDICT" "$scope_count" "$present_count")" != close ]; then
    echo "" >&2
    echo "ℹ️  Auto-close skipped: could not confirm bundle-v$version in every in-scope prod index." >&2
    echo "    Present: ${present[*]:-none}" >&2
    echo "    Pending: ${pending[*]:-none}" >&2
    if printf '%s' "${pending[*]:-}" | grep -q '(unreachable)'; then
      echo "    ⚠ Some index probes failed (timeout, network or registry auth; cause above)." >&2
      echo "      On a timeout, raise PROD_INDEX_EXTRACT_TIMEOUT (seconds, default $PROD_INDEX_EXTRACT_TIMEOUT_DEFAULT);" >&2
      echo "      on auth errors: docker login registry.redhat.io" >&2
    fi
    echo "    Re-run later, or close manually once shipped: /autorelease $version --close" >&2
    return 1
  fi

  # Provably shipped: resolve the tracker (parent + subtasks), mirroring --close.
  echo "" >&2
  echo "✅ $version is live in production:" >&2
  echo "    Component bundle: ${PROD_BUNDLE_TAG} (${PROD_BUNDLE_DIGEST:7:12})" >&2
  echo "    Operator indexes: ${present[*]}" >&2
  echo "" >&2
  close_release_tracker "$version" "Release $version shipped (bundle live; in prod operator indexes for OCP ${present[*]})"
  return 0
}

# --- Auto-verify a gate/hint step and chain past it if it already happened ---
# Returns 0 if the step was externally verified and marked complete (caller
# should `continue` the walk); 1 if not (caller stops or handles terminals).
# Reads/sets the `verified_steps` guard so each step is auto-verified at most
# once per run — this is what stops the walk from looping forever on a step
# whose verifier keeps failing. Uses globals VERSION, TRACKER, verified_steps,
# STEP_VERIFIER, STEP_TITLES. Callable from tests (outside the
# _AUTORELEASE_TESTING guard).
try_auto_verify() {
  local step="$1"
  local refresh="${2:-}"
  local verifier="${STEP_VERIFIER[$step]:-}"
  [ -n "$verifier" ] || return 1
  [ -n "${verified_steps[$step]:-}" ] && return 1
  verified_steps[$step]=1

  # Verifiers print the evidence they checked (snapshot/tag/bundle) on stdout;
  # record it as STEP_DATA so snapshot-staleness rules and the tracker see what
  # was verified, falling back to "{}" if empty. TRACKER is passed for verifiers
  # that cross-check the tracker (verify_ecFixes verifies EC on the recorded
  # bundleShas snapshot); others ignore it.
  #
  # Exit-code contract:
  #   0  — step verified complete; caller should `continue` the walk
  #   1  — step not yet complete (no evidence of work); caller runs script or stops
  #   2  — precondition failure (no oc, no network, missing repo); cannot tell
  #          whether step is done — caller should surface a diagnostic and stop
  #   3  — work in progress (PRs open, not merged); caller should wait, not re-run
  local vdata="" verify_rc=0
  vdata=$("$verifier" "$VERSION" "$TRACKER") || verify_rc=$?
  if [ "$verify_rc" -eq 2 ]; then
    return 2
  fi
  if [ "$verify_rc" -eq 3 ]; then
    # Work in progress (PRs open). The verifier returns evidence on stdout;
    # record it in Jira here, after verification.
    # Only post if the open PR set has changed since the last run (dedup via
    # local cache file — avoids an extra Jira write just to store the hash).
    if [ -n "$vdata" ] && [ -n "$TRACKER" ]; then
      local new_hash
      new_hash=$(printf '%s' "$vdata" | md5sum | cut -d' ' -f1)
      local cache_file
      cache_file=$(git -C "$GIT_ROOT" rev-parse --path-format=absolute \
        --git-path "autorelease-pr-hash-${VERSION}-${step}") || return 2
      local cached_hash=""
      [ -f "$cache_file" ] && cached_hash=$(cat "$cache_file")
      if [ "$new_hash" != "$cached_hash" ]; then
        local jira_written=true
        _add_comment "$TRACKER" "$vdata" || jira_written=false
        update_subtask_description "$VERSION" "$step" \
          "$(printf '## PRs\n\n%s\n\n## Status\n\nPRs open — waiting for merge and Konflux rebuild.' "$vdata")" \
          "$TRACKER" || jira_written=false
        if $jira_written; then
          printf '%s' "$new_hash" > "$cache_file" || echo "  Could not cache pending PR evidence" >&2
        fi
      fi
    fi
    return 3
  fi
  if [ "$verify_rc" -eq 0 ]; then
    # Merged PRs can predate a refresh request and do not prove a fresh RPM check.
    if [ "$step" = rpmLockfiles ] && [ "$refresh" = true ]; then
      echo "  rpmLockfiles was refreshed; re-running the lockfile update instead of accepting merged PRs" >&2
      return 1
    fi
    echo "  ✓ ${STEP_TITLES[$step]:-$step}: verified externally" >&2
    # PR-merge verifiers emit Jira comment text on stdout (not JSON) so they can
    # run in this subshell context. Post the comment now, then record "{}" as the
    # tracker data (PR URLs already in the Jira comment; JSON tracker data is
    # secondary). Other verifiers emit structured JSON directly.
    if [ -n "$vdata" ] && [ -n "$TRACKER" ]; then
      if ! printf '%s' "$vdata" | jq -e . >/dev/null 2>&1; then
        # Plain text output: PR-merge verifiers (tektonTasks, rpmLockfiles, etc.)
        _add_comment "$TRACKER" "$vdata" || return 2
        update_subtask_description "$VERSION" "$step" \
          "$(printf '## PRs\n\n%s\n\n## Status\n\nAll PRs merged ✓' "$vdata")" \
          "$TRACKER" || return 2
        vdata="{}"
      fi
    fi
    [ -n "$vdata" ] || vdata="{}"
    update_step "$VERSION" "$step" "complete" "$vdata" "$TRACKER" --strict || {
      echo "  Could not record Jira completion for $step; retry before advancing" >&2
      return 2
    }
    _AUTORELEASE_QUIET=true
    return 0
  fi
  return 1
}

# --- Step verifiers: detect completion from external state ---
# Returns 0 if the step is verified complete, 1 otherwise.
# Callable from tests (outside the _AUTORELEASE_TESTING guard).

readonly SUBMARINER_UPSTREAM_REPOS="submariner-operator submariner lighthouse shipyard subctl admiral cloud-prepare"

# _git_ls_remote and verify_upstreamRelease: shared with the scripts that
# stop when the upstream tag is missing.
# shellcheck source=lib/upstream-tags.sh
source "$SCRIPT_DIR/lib/upstream-tags.sh"

verify_createBranches() {
  local major_minor="${1%.*}"
  local operator_sha=""
  for repo in $SUBMARINER_UPSTREAM_REPOS; do
    local ls_out ref ls_rc=0
    ls_out=$(_git_ls_remote --heads "https://github.com/submariner-io/$repo" "refs/heads/release-$major_minor" 2>/dev/null) || ls_rc=$?
    if [ "$ls_rc" -ne 0 ]; then
      echo "  ls-remote failed (exit $ls_rc) — network, rate-limit, or timeout issue for submariner-io/$repo" >&2
      return 2
    fi
    ref=$(echo "$ls_out" | grep -o "refs/heads/release-$major_minor" || true)
    if [ -z "$ref" ]; then
      echo "  could not confirm refs/heads/release-$major_minor on submariner-io/$repo — re-run to retry" >&2
      return 1
    fi
    [ "$repo" = "submariner-operator" ] && operator_sha=$(echo "$ls_out" | awk 'NR==1{print $1}')
  done
  # Record the branch and the operator-repo head so the tracker shows what was seen.
  jq -cn --arg branch "release-$major_minor" --arg sha "$operator_sha" '{branch:$branch,operatorSha:$sha}'
  return 0
}

# shellcheck source=lib/integration-tests.sh
source "$SCRIPT_DIR/lib/integration-tests.sh"
_ec_status_from_snap() { ec_status_from_snapshot; }

# Read every PR page for one target branch; query/schema failures cannot prove
# absence or completion. Return a flat array for the caller's head-ref filter.
_read_prs() {
  local repo="$1" base="$2" state="$3" pages
  command -v gh &>/dev/null || { echo "  gh not installed" >&2; return 2; }
  if ! pages=$(gh api --paginate --slurp \
      "repos/$repo/pulls?state=$state&base=$base&per_page=100"); then
    echo "  Could not read PRs for $repo" >&2
    return 2
  fi
  printf '%s' "$pages" | jq -ce --arg state "$state" '
    if type != "array" or length == 0 or any(.[]; type != "array") or
       any(.[][]; type != "object" or (.head.ref | type) != "string" or
         (.base.ref | type) != "string" or (.html_url | type) != "string" or .html_url == "" or
         (.state != "open" and .state != "closed") or ($state != "all" and .state != $state) or
         (.merged_at != null and (.merged_at | type) != "string"))
    then error("invalid PR response") else add end' || {
    echo "  Invalid PR response for $repo" >&2
    return 2
  }
}

# The suffix applies after a literal branch prefix, so dots are not regexes.
_open_automation_prs() {
  local branch="$1" suffix="$2" repos="$3" version="$4"
  local repo base prs urls open_urls=()
  for repo in $repos; do
    base="release-${version%.*}"
    [ "$repo" = "stolostron/submariner-operator-fbc" ] && base="main"
    prs=$(_read_prs "$repo" "$base" open) || return 2
    urls=$(printf '%s' "$prs" | jq -r --arg branch "$branch" --arg suffix "$suffix" --arg base "$base" '
      [.[] | select(.base.ref == $base) |
        select(.head.ref | startswith($branch) and
          (ltrimstr($branch) | test($suffix))) | .html_url] | join("\n")
    ') || return 2
    [ -n "$urls" ] && open_urls+=("$urls")
  done
  if [ "${#open_urls[@]}" -gt 0 ]; then
    printf '%s\n' "${open_urls[@]}"
    return 3
  fi
  return 0
}

_verify_ec_open_prs() {
  local version="$1" urls="" rc=0
  urls=$(_open_automation_prs "fix-tekton-tasks-${version%.*}" "^(-v[0-9]+|\\.${version##*.})?$" \
    'submariner-io/submariner-operator submariner-io/submariner submariner-io/lighthouse submariner-io/shipyard submariner-io/subctl stolostron/submariner-operator-fbc' \
    "$version") || rc=$?
  [ "$rc" -eq 3 ] && printf 'EC repair PRs open for %s:\n%s' "$version" "$urls"
  return "$rc"
}

verify_ecFixes() {
  local version="$1"
  local tracker="${2:-}"
  local dash_mm="${version%.*}"
  dash_mm="${dash_mm//./-}"

  # EC repairs may affect only one repo and use a -vN retry branch. Check
  # pending work independently of historical merges or missing PRs elsewhere.
  local pr_out="" pr_rc=0
  pr_out=$(_verify_ec_open_prs "$version") || pr_rc=$?
  if [ "$pr_rc" -ne 0 ]; then
    [ "$pr_rc" -eq 3 ] && printf '%s' "$pr_out"
    return "$pr_rc"
  fi

  if ! command -v oc &>/dev/null; then
    echo "  oc not installed — install OpenShift CLI first" >&2
    return 2
  fi
  if ! oc whoami &>/dev/null 2>&1; then
    echo "  Not logged in — run: oc login --web https://api.kflux-prd-rh02.0fk9.p1.openshiftapps.com:6443/" >&2
    return 2
  fi
  local snaps snap_name oc_snaps_rc=0
  snaps=$(oc get snapshots -n submariner-tenant --sort-by=.metadata.creationTimestamp -o json --request-timeout=60s 2>/dev/null) || oc_snaps_rc=$?
  if [ "$oc_snaps_rc" -ne 0 ]; then
    echo "  oc get snapshots failed (exit $oc_snaps_rc) — check context: $(oc config current-context 2>/dev/null || echo unknown)" >&2
    echo "  Expected namespace: submariner-tenant on kflux-prd-rh02" >&2
    return 2
  fi
  if ! jq -e '(.items | type) == "array"' >/dev/null 2>&1 <<< "$snaps"; then
    echo "  Invalid snapshot list — cannot verify EC" >&2
    return 2
  fi

  # If bundleShas has already chosen the component build we're shipping, verify EC
  # on THAT exact snapshot and record its name. This keeps the ecFixes
  # snapshot-staleness rule (compared against bundleShas) reconcilable: it reads
  # fresh iff EC passed on the snapshot actually being released, and re-verifying
  # after bundleShas advances lands on the new snapshot. Before bundleShas exists
  # (Step 4, the first pass), fall back to the latest main-branch EC-passing
  # snapshot purely as evidence.
  local target_snap=""
  if [ -n "$tracker" ]; then
    local bundleShas_data bundleShas_rc=0
    bundleShas_data=$(get_step "$version" "bundleShas" "$tracker" 2>/dev/null) || bundleShas_rc=$?
    # A FAILED tracker read must not fall through to the "latest snapshot"
    # branch — that would verify EC on, and record, a build other than the one
    # bundleShas anchors. Decline to auto-verify (return 2); the conductor stops
    # and the human re-runs once Jira is readable. A good read with no snapshot
    # yet (rc 0, empty) is the legitimate pre-bundleShas first pass → fall back.
    if [ "$bundleShas_rc" -ne 0 ]; then
      echo "verify_ecFixes: Jira read failed for bundleShas (rc $bundleShas_rc) — re-run once Jira is reachable" >&2
      return 2
    fi
    target_snap=$(printf '%s' "$bundleShas_data" | jq -r '.data.snapshot // empty' 2>/dev/null) || {
      echo "verify_ecFixes: Invalid bundleShas data — cannot select the candidate" >&2
      return 2
    }
  fi

  local snap_json ec_status evidence_label="Latest snapshot"
  if [ -n "$target_snap" ]; then
    snap_json=$(jq -c --arg name "$target_snap" --arg app "submariner-${dash_mm}" \
      '.items[] | select(.metadata.name == $name and .spec.application == $app)' <<< "$snaps") || return 2
    snap_name="$target_snap"
    evidence_label="bundleShas snapshot"
    if [ -z "$snap_json" ]; then
      echo "  Snapshot $target_snap (from bundleShas) not found on cluster" >&2
      return 2
    fi
  else
    snap_json=$(latest_component_snapshot "submariner-${dash_mm}" <<< "$snaps") || snap_json=""
    snap_name=$(jq -r '.metadata.name // empty' <<< "$snap_json")
    if [ -z "$snap_name" ]; then
      echo "  No qualifying main-branch snapshot for prefix submariner-${dash_mm}-" >&2
      return 2
    fi
  fi
  ec_status=$(printf '%s' "$snap_json" | _ec_status_from_snap)
  case "$ec_status" in
    TestPassed|TestWarning|BuildPLRInProgress) ;;
    *)
      echo "ecFixes: $evidence_label: $snap_name (ec: $ec_status)" >&2
      echo "  View EC details: https://konflux-ui.apps.kflux-prd-rh02.0fk9.p1.openshiftapps.com/ns/submariner-tenant/applications/submariner-${dash_mm}/snapshots/${snap_name}" >&2
      case "$ec_status" in
        TestFail|TestFailed|TestError)
          echo "  If Tekton task refs are already current, EC is failing for a different reason." >&2
          echo "  Investigate the EC log, fix the root cause, then re-run: /autorelease $version" >&2
          return 1 ;;
        *)
          echo "  EC evidence is unavailable or unfinished; wait or restore access before attempting repairs." >&2
          return 2 ;;
      esac ;;
  esac
  jq -cn --arg snap "$snap_name" --arg ver "$version" \
    '{snapshot:$snap, version:$ver, prs:null}'
}

verify_fbcProdUrls() {
  local version="$1"
  # Completion requires the conversion on canonical upstream main. Pin that
  # revision before reading the template; local edits or unpublished commits
  # must neither certify completion nor be changed by this read-only check.
  local repo=stolostron/submariner-operator-fbc revision template
  command -v gh &>/dev/null || { echo "  gh not installed — cannot verify upstream FBC template" >&2; return 2; }
  if ! revision=$(gh api "repos/$repo/commits/main" --jq '.sha') ||
     [[ ! "$revision" =~ ^[a-f0-9]{40}$ ]]; then
    echo "  Could not resolve upstream FBC main revision" >&2
    return 2
  fi
  if ! template=$(gh api -H 'Accept: application/vnd.github.raw+json' \
      "repos/$repo/contents/catalog-template.yaml?ref=$revision"); then
    echo "  Could not read upstream FBC template at $revision" >&2
    return 2
  fi

  # Read the actual bundle entry, independent of YAML layout or channel entries.
  local entries bundle_image
  if ! entries=$(yq -o=json -I=0 '.entries' <<< "$template" 2>/dev/null |
      jq -ces 'if length == 1 and (.[0] | type) == "array" and
        (.[0] | all(.[]; type == "object")) then .[0]
        else error("Invalid catalog template") end'); then
    echo "  Could not parse upstream FBC template at $revision" >&2
    return 2
  fi
  if ! bundle_image=$(jq -er --arg name "submariner.v${version}" '
      [.[] | select(.schema == "olm.bundle" and .name == $name)] |
      select(length == 1) | .[0].image |
      select(type == "string" and
        test("^registry[.]redhat[.]io/rhacm2/submariner-operator-bundle@sha256:[a-f0-9]{64}$"))
    ' <<< "$entries"); then
    echo "  No unique production bundle entry for submariner.v${version} in upstream FBC template at $revision" >&2
    return 1
  fi

  # This proves the template conversion was published in source. Registry
  # publication remains a separate production-delivery check.
  jq -cn --arg img "$bundle_image" --arg ver "$version" --arg rev "$revision" \
    '{bundleImage:$img,version:$ver,templateRevision:$rev}'
}

# --- PR-merge verifiers for review-level steps ---
# Each checks that all expected PRs on a fix branch are merged and returns
# comment text; try_auto_verify records it in Jira.
# Exit codes: 0=verified complete, 1=source recheck needed (missing/abandoned PRs),
#             2=precondition failure, 3=PRs open but not merged yet (wait).

# _verify_prs_merged: shared helper used by tektonTasks/rpmLockfiles/versionLabels.
# Args: $1=version $2=tracker $3=branch_name $4=space-separated "org/repo" list
#       $5=optional additional branch to check for open PRs
# Stdout: comment text on success/pending. Stderr: human-readable status.
_verify_prs_merged() {
  local version="$1"
  local tracker="$2"
  local branch="$3"
  local repos="$4"
  local open_branch="${5:-$branch}"

  local all_merged=true
  local any_open=false
  local merged_urls=()
  local open_urls=()

  for repo in $repos; do
    local pr_json base="release-${version%.*}"
    [ "$repo" != stolostron/submariner-operator-fbc ] || base=main
    pr_json=$(_read_prs "$repo" "$base" all) || return 2
    pr_json=$(printf '%s' "$pr_json" | jq -c --arg branch "$branch" --arg open_branch "$open_branch" --arg base "$base" \
      '[.[] | select(.base.ref == $base and (.head.ref == $branch or (.state == "open" and .head.ref == $open_branch)))]') || return 2

    # Pending work takes precedence over an earlier merge on the same branch.
    local open_url
    open_url=$(printf '%s' "$pr_json" | \
      jq -r '[.[] | select(.state=="open")] | last | .html_url // empty') || return 2
    if [ -n "$open_url" ]; then
      echo "  PR open, not yet merged: $open_url" >&2
      open_urls+=("$open_url")
      any_open=true
      all_merged=false
      continue
    fi

    # An abandoned attempt cannot be certified by a historical merge. Recheck
    # current source; a clean full no-op can record completion without a new PR.
    if printf '%s' "$pr_json" | jq -e 'any(.[]; .state == "closed" and .merged_at == null)' >/dev/null; then
      echo "  Closed, unmerged PR on $repo (branch: $branch); recheck current source" >&2
      all_merged=false
      continue
    fi

    local merged_url
    merged_url=$(printf '%s' "$pr_json" | \
      jq -r '[.[] | select(.merged_at != null)] | sort_by(.merged_at) | last | .html_url // empty') || return 2

    if [ -n "$merged_url" ]; then
      merged_urls+=("$merged_url")
    else
      echo "  No PR found on $repo (branch: $branch)" >&2
      all_merged=false
    fi
  done

  if ! $all_merged; then
    # Wait for existing reviews even when another repo needed no PR. Rerunning
    # now would reset and force-push pending repair branches. Once these merge,
    # missing PRs request a fresh-base check (which may legitimately be a no-op).
    if $any_open; then
      # Emit open (and any already-merged) URLs for try_auto_verify to record
      # in Jira after verification.
      local open_list merged_list=""
      open_list=$(printf '%s\n' "${open_urls[@]}")
      [ "${#merged_urls[@]}" -gt 0 ] && merged_list=$(printf '%s\n' "${merged_urls[@]}")
      if [ -n "$merged_list" ]; then
        printf 'PRs proposed for %s (some still open):\nOpen:\n%s\nMerged:\n%s' \
          "$branch" "$open_list" "$merged_list"
      else
        printf 'PRs proposed for %s:\n%s' "$branch" "$open_list"
      fi
      return 3
    fi
    return 1
  fi

  # All merged — emit comment text on stdout for try_auto_verify to post to Jira.
  # Tracker data recorded as '{}'; PR URLs are captured in the Jira comment.
  local url_list
  url_list=$(printf '%s\n' "${merged_urls[@]}")
  printf 'All PRs merged for %s:\n%s' "$branch" "$url_list"
  return 0
}

verify_tektonTasks() {
  local version="$1"
  local tracker="${2:-}"
  local branch="fix-tekton-tasks-${version}"
  # 5 component repos + FBC repo (stolostron org)
  local repos="submariner-io/submariner-operator submariner-io/submariner submariner-io/lighthouse submariner-io/shipyard submariner-io/subctl stolostron/submariner-operator-fbc"
  _verify_prs_merged "$version" "$tracker" "$branch" "$repos"
}

verify_rpmLockfiles() {
  local version="$1"
  local tracker="${2:-}"
  local branch="update-rpm-lockfiles-${version}"
  # RPM lockfiles only apply to submariner and shipyard
  local repos="submariner-io/submariner submariner-io/shipyard"
  # For X.Y.0, also wait for the branch created by invoking the updater with X.Y.
  _verify_prs_merged "$version" "$tracker" "$branch" "$repos" "${branch%.0}"
}

# Only repos whose release branch is still wrong get PRs. Y-stream setup usually
# leaves some or all of them right, and a run with nothing to change opens none,
# so the branch decides completion and only the stale repos' PRs are awaited.
verify_versionLabels() {
  local version="$1"
  local tracker="${2:-}"
  local branch="fix-version-labels-${version}"
  local stale repos evidence rc=0
  stale=$(stale_release_component_repos "$version") || return $?
  if [ -z "$stale" ]; then
    # Keep the merged PR links when every repo had one, as on most Z-streams.
    # shellcheck disable=SC2086  # one repo per word
    repos=$(printf 'submariner-io/%s ' $COMPONENT_VERSION_REPOS)
    evidence=$(_verify_prs_merged "$version" "$tracker" "$branch" "$repos" 2>/dev/null) ||
      evidence="Component versions match v$version on release-${version%.*}"
    printf '%s\n' "$evidence"
    return 0
  fi
  # shellcheck disable=SC2086  # one repo per line
  repos=$(printf 'submariner-io/%s ' $stale)
  evidence=$(_verify_prs_merged "$version" "$tracker" "$branch" "$repos") || rc=$?
  # Wait for open PRs; otherwise rerun the script, even if merged ones left it wrong.
  [ "$rc" -ne 3 ] || printf '%s\n' "$evidence"
  return $((rc < 2 ? 1 : rc))
}

# Wait for CVE fixes to merge, then let the wrapper rescan all seven repos.
# A historical merged PR cannot prove that today's upstream sources are clean.
# rc=3 waits, rc=2 cannot verify, rc=1 requests the authoritative clean rescan.
verify_cveFixes() {
  local version="$1" urls="" rc=0
  # Existing review branches may end in -pr instead of a numbered retry.
  urls=$(_open_automation_prs "fix-${version%.*}-cves" \
    '^-[0-9]{4}-[0-9]{2}-[0-9]{2}(-v[0-9]+|-pr)?$' \
    'submariner-io/submariner-operator submariner-io/submariner submariner-io/lighthouse submariner-io/shipyard submariner-io/subctl submariner-io/admiral submariner-io/cloud-prepare' \
    "$version") || rc=$?
  if [ "$rc" -eq 3 ]; then
    printf 'CVE fix PRs open for %s:\n%s' "$version" "$urls"
    return 3
  fi
  [ "$rc" -eq 0 ] && return 1
  return "$rc"
}

# Map step keys to verifier functions (only steps with external verifiers)
declare -A STEP_VERIFIER=(
  ["createBranches"]="verify_createBranches"
  ["upstreamRelease"]="verify_upstreamRelease"
  ["ecFixes"]="verify_ecFixes"
  ["fbcProdUrls"]="verify_fbcProdUrls"
  ["tektonTasks"]="verify_tektonTasks"
  ["rpmLockfiles"]="verify_rpmLockfiles"
  ["versionLabels"]="verify_versionLabels"
  ["cveFixes"]="verify_cveFixes"
)

# RELEASE_YAML_STEPS and DIRECT_PUSH_STEPS are defined in jira-tracker.sh
# (sourced above) alongside the other step metadata.
#
# NOTE: a single conductor run can in principle produce BOTH kinds of pending
# work (a PR-based git-push block AND a release-YAML apply/watch block), so the
# two block types are NOT mutually exclusive per invocation — the trailer is
# classified by which kinds of work actually grew the push log (see the run
# branch), not by a single flag, and both trailer lines are emitted when both
# occurred. (The original concrete trigger was bundleShas auto-chaining straight
# into componentStage; bundleShas is now `review` (AUTOMATION_LEVEL), so it stops
# the chain — the two-flag design is kept as the correct defensive shape.)

# Classify a step's push-log growth and echo the trailer flag it should set:
# "ran_release_yaml_step" (apply/watch block), "ran_direct_push_step" (direct
# push block — no PR, just git push then wait for rebuild),
# "ran_pr_step" (PR push block), or "" (no growth). This is the SINGLE source
# of truth for the main-loop dispatch — the caller just does
# `printf -v "$flag" 1`, so there are no case arms to swap and tests exercise
# the identical mapping. Multiple flags can be set across one run. Defined
# outside the testing guard so it is unit-testable.
# Args: $1=step key  $2=log size before  $3=log size after
classify_log_growth() {
  local step="$1" before="$2" after="$3"
  [ "$after" -gt "$before" ] || { echo ""; return 0; }
  if [ -n "${RELEASE_YAML_STEPS[$step]:-}" ]; then echo "ran_release_yaml_step"
  elif [ -n "${DIRECT_PUSH_STEPS[$step]:-}" ]; then echo "ran_direct_push_step"
  else echo "ran_pr_step"
  fi
}

# Emit the re-run trailer line(s) for the pending-actions summary, based on which
# kinds of pending work the run produced. Multiple flags can be set in one run,
# so multiple lines may print. Defined outside the testing guard so it is
# unit-testable.
# Args: $1=ran_pr_step (non-empty if a PR-based block was written)
#       $2=ran_release_yaml_step (non-empty if a release-YAML block was written)
#       $3=version
#       $4=ran_direct_push_step (non-empty if a direct-push block was written)
print_pending_trailer() {
  local pr="$1" yaml="$2" version="$3" direct="${4:-}"
  [ -n "$pr" ] && echo "After PRs merge, wait for Konflux to rebuild (~15-30 min), then re-run: /autorelease $version"
  [ -n "$yaml" ] && echo "After apply/watch succeeds, re-run: /autorelease $version"
  [ -n "$direct" ] && echo "After push + rebuild completes (~15-30 min), re-run: /autorelease $version"
  if [ -z "$pr" ] && [ -z "$yaml" ] && [ -z "$direct" ]; then
    echo "After the actions above complete, re-run: /autorelease $version"
  fi
}

# Emit the stop guidance for a review step. If the run queued any pending
# push/apply actions, the Pending Actions trailer owns the re-run instruction
# (and states the correct precondition), so defer to it rather than print a
# premature "re-run now" that would contradict it. Keyed on the push log — the
# same condition the EXIT-trap trailer uses — so the two never disagree, even
# when an earlier chained auto step (not this review step) grew the log.
# Defined outside the testing guard so it is unit-testable.
# Args: $1=push-log path  $2=version
print_review_stop() {
  local push_log="$1" version="$2"
  if [ -s "$push_log" ]; then
    echo "  Review the output above, then complete the Pending Actions below."
  else
    echo "  Review the output above, then re-run: /autorelease $version"
  fi
}

# --- Auto-push: execute push/PR commands from the push log automatically ---
# Attempts to run the git-push and gh-pr commands that a review script wrote to
# AUTORELEASE_PUSH_LOG, so the operator does not have to copy-paste them. Lines
# that require manual oversight (make apply, make watch) are skipped — they
# remain in the push log as pending actions for the operator.
#
# Strategy: extract only the content this step added (bytes _log_before..end),
# build a shell script from it that omits make-apply/watch lines, execute it
# with bash -e in a subshell. On success, rewrite the push log to keep only
# the skipped (manual) lines — the Pending Actions trailer will show just what
# still needs human action. On failure, leave the log untouched so the full
# human-readable fallback prints as before.
#
# Returns 0 if all pushable commands succeeded; non-zero on any failure.
# Args: $1=push-log path  $2=step key  $3=log-size-before (bytes, from wc -c)
_try_auto_push() {
  local push_log="$1" step="$2" log_before="${3:-0}"
  [ -s "$push_log" ] || return 0  # nothing to push

  # Extract only the content this step added
  local step_content
  step_content=$(tail -c +"$((log_before + 1))" "$push_log" 2>/dev/null) || return 1
  [ -z "$step_content" ] && return 0  # this step added nothing

  # Split into push-executable lines and manual-only lines.
  # make-apply and make-watch require cluster access and are intentionally manual.
  local exec_script="" manual_lines="" current_cd=""
  while IFS= read -r line; do
    case "$line" in
      *'make apply'*|*'make watch'*)
        if [ -n "$current_cd" ]; then
          manual_lines="${manual_lines}${current_cd}"$'\n'
          current_cd=""
        fi
        manual_lines="${manual_lines}${line}"$'\n' ;;
      *)
        # Retain the directory context for deferred apply/watch commands too;
        # cd in the push subprocess cannot change the operator's shell.
        if [[ "$line" =~ ^[[:space:]]*cd[[:space:]] ]]; then current_cd="$line"; fi
        exec_script="${exec_script}${line}"$'\n' ;;
    esac
  done <<< "$step_content"

  # Nothing executable (e.g. a pure release-yaml step with only apply/watch)
  if [ -z "$(printf '%s' "$exec_script" | tr -d '[:space:]')" ]; then
    return 1
  fi

  # Write the executable portion to a temp script and run it
  local tmp_script
  tmp_script=$(mktemp --suffix=.sh) || return 1
  { printf '#!/usr/bin/env bash\nset -euo pipefail\n'; printf '%s\n' "$exec_script"; } > "$tmp_script"
  chmod +x "$tmp_script"

  echo "  ↪ Attempting automatic push/PR..." >&2
  local push_rc=0
  bash "$tmp_script" 2>&1 || push_rc=$?
  rm -f "$tmp_script"

  if [ "$push_rc" -ne 0 ]; then
    echo "  ↪ Auto-push failed (exit $push_rc) — see Pending Actions below" >&2
    return 1
  fi

  # Success: rewrite push log to contain only the manual (apply/watch) lines.
  # Keep content from before this step's block, then append the manual-only lines.
  local remaining_log
  remaining_log=$(mktemp "${push_log}.XXXXXX") || return 1
  # Preserve the preceding block byte-for-byte, including its trailing newlines.
  if ! { head -c "$log_before" "$push_log" && printf '%s' "$manual_lines"; } > "$remaining_log"; then
    rm -f "$remaining_log"
    return 1
  fi
  if ! mv "$remaining_log" "$push_log"; then
    rm -f "$remaining_log"
    return 1
  fi
  echo "  ✓ Push and PR creation succeeded automatically" >&2
  return 0
}

# --- Propagation note: guidance when a step is blocked on an unpushed dep ---
# Many steps produce LOCAL commits that must be pushed, merged, and (for
# build-consuming steps) rebuilt in Konflux/FBC before a *downstream* step can
# run — the "propagation gap" (see the plan). When a downstream script fails, a
# raw "❌ failed" says nothing about that gap: the common cause isn't a bug but a
# dependency whose changes haven't propagated yet. If STEP has an immediate
# dependency, print a conditional note naming it so the operator checks
# propagation before hunting a phantom bug. Dependency-less steps print nothing
# (their failures are never a propagation wait — no upstream to blame), which is
# why gating on STEP_DEPENDENCIES alone is honest without a second map. Output to
# stdout; callers redirect to stderr. Testable helper, mirroring print_review_stop.
print_propagation_note() {
  local step="$1"
  local deps="${STEP_DEPENDENCIES[$step]:-}"
  [ -n "$deps" ] || return 0
  # Split on comma the same way find_next_step does (IFS=',' read -ra), so the
  # two dependency readers stay consistent and neither relies on glob-unsafe
  # word-splitting.
  local titles="" dep dep_arr
  IFS=',' read -ra dep_arr <<< "$deps"
  for dep in "${dep_arr[@]}"; do
    [ -z "$dep" ] && continue
    titles="${titles:+$titles, }${STEP_TITLES[$dep]:-$dep}"
  done
  echo "  If blocked on an earlier step, make sure the changes from"
  echo "  ${titles} are pushed, merged, and rebuilt, then re-run."
}

# --- Terminal summary: the end-of-release message ---
# Printed when only the last step (fbcProdUrls) remains: every release-shipping
# step is done and only the quay.io→registry.redhat.io FBC prod URL conversion is
# left. verify_fbcProdUrls returns 1 until that conversion lands in the FBC
# template, so the walk stops here — this is a real next action, not a blocker.
# Once the operator does the conversion and re-runs, the verifier passes, the
# walk reaches all_done, and the tracker auto-closes. Shared by the real loop and
# run_dry_run so the wording never diverges. Param-free (reads the VERSION global;
# no Jira I/O). Owns the last-step title/hint lookup via ${STEP_ORDER[-1]} so the
# terminal step name lives in one place. Defined outside the testing guard so
# tests and run_dry_run call it directly. All output to stderr.
print_terminal_summary() {
  local last_step="${STEP_ORDER[-1]}"
  echo "" >&2
  echo "✅ All automated steps complete for $VERSION" >&2
  echo "" >&2
  echo "  Before announcing, confirm the prod component and FBC releases" >&2
  echo "  were applied (make apply) and their pipelines succeeded — the" >&2
  echo "  conductor does not apply prod release CRs itself." >&2
  echo "" >&2
  echo "  One step remains — '${STEP_TITLES[$last_step]:-$last_step}':" >&2
  echo "  convert the temporary quay.io bundle URLs to permanent" >&2
  echo "  registry.redhat.io URLs in the FBC template." >&2
  local hint="${STEP_SKILL_HINT[$last_step]:-}"
  [ -n "$hint" ] && echo "  $hint" >&2
  echo "" >&2
  echo "  Re-run once done to close the release: /autorelease $VERSION" >&2
}

# --- --dry-run: preview the auto-chain without executing or writing anything ---
# Answers "what would /autorelease do next, and what would it write?" purely as a
# simulation. Fetch real tracker state ONCE (via a normal find_next_step call —
# reusing its acli/jq error handling: a bad Jira read refuses the dry run too),
# then re-walk the DAG in memory, marking each would-run/auto step complete in the
# file-scope step_statuses array (NEVER update_step) until the first stop.
#
# Consumes-and-mutates the caller's step_statuses global (find_next_step reads
# it). Reads globals VERSION, RELEASE_TYPE, TRACKER. Defined outside the testing
# guard so tests call it directly. All output to stderr (matches find_next_step's
# ✓ lines; `--dry-run >file` never splits). NEVER calls update_step,
# handle_step_override, any per-step script, or any verifier.
run_dry_run() {
  # Freeze boundary (explicit): shadow both flags EMPTY so they are
  # function-scoped and auto-reset on return (nothing leaks into later tests),
  # call find_next_step once genuinely UNFROZEN (real fetch + error handling +
  # step_statuses seed + the free `✓ done` echoes), THEN freeze before re-walking.
  local _AUTORELEASE_NOFETCH='' _AUTORELEASE_QUIET=''

  # No tracker yet: treat as a fresh release (all steps pending), skip real fetch.
  if [ -z "$TRACKER" ]; then
    TRACKER="(no tracker — all steps pending)"
    _AUTORELEASE_NOFETCH=1
  fi

  echo "Dry run: Submariner $VERSION ($RELEASE_TYPE) · tracker $TRACKER" >&2
  echo "No scripts run, nothing written to Jira." >&2
  echo "" >&2

  # Seed call: genuine fetch (skipped when no tracker, NOFETCH=1 set above).
  # A bad read exits 1 here via find_next_step's own refusal — the dry run
  # declines too, exactly like a real run.
  # find_next_step sets NEXT_STEP and NEXT_REASON as side effects.
  find_next_step "$VERSION" "$RELEASE_TYPE" "$TRACKER"

  # Freeze: every later walk runs against the in-memory step_statuses array, and
  # QUIET suppresses re-printing the completed-steps list on each re-walk.
  _AUTORELEASE_NOFETCH=1 _AUTORELEASE_QUIET=true

  # Note any in_progress steps so the operator knows partial work may exist.
  local _ip_step
  for _ip_step in "${STEP_ORDER[@]}"; do
    if [ "${step_statuses[$_ip_step]:-}" = "in_progress" ]; then
      if [ -n "${STEP_VERIFIER[$_ip_step]:-}" ]; then
        echo "ℹ ${STEP_TITLES[$_ip_step]:-$_ip_step}: in_progress — a real run verifies existing work before rerunning" >&2
      else
        echo "⚠ ${STEP_TITLES[$_ip_step]:-$_ip_step}: in_progress — inspect existing work before rerunning" >&2
      fi
    fi
  done

  local n=0 printed_header=""
  local stop="" stop_title="" stop_reason=""
  local first_gate="" first_gate_title=""
  local gate_prefix="" script="" args="" level=""

  while true; do
    case "$NEXT_REASON" in
      all_done)
        echo "" >&2
        echo "✅ Nothing left to run for $VERSION" >&2
        break
        ;;

      gate|hint)
        # Arm (a) MUST precede the verifier arm: dry-run can't invoke
        # verify_fbcProdUrls (which returns 1 until the prod-URL conversion lands
        # in the FBC template), so the last step is always the terminal summary
        # here, never an optimistic chain.
        if [ "$NEXT_STEP" = "${STEP_ORDER[-1]}" ]; then
          print_terminal_summary
          echo "" >&2
          echo "  (dry run: cannot confirm whether the conversion has happened)" >&2
          echo "  (dry run: once this prod-URL step completes, a real run would" >&2
          echo "   verify the prod bundle + in-scope operator indexes and" >&2
          echo "   auto-resolve the tracker if $VERSION shipped)" >&2
          break
        fi
        # Arm (b): a verifier-backed step chains optimistically (dry-run stays
        # offline — invoking the verifier would need oc login and defeat the quick
        # preview), labeled conditional so the numbered step never reads as a
        # promise. `gate ·` prefix only when NEXT_REASON=gate (upstreamRelease);
        # createBranches/ecFixes reach here as hint → plain label.
        if [ -n "${STEP_VERIFIER[$NEXT_STEP]:-}" ]; then
          n=$((n + 1))
          [ -z "$printed_header" ] && { echo "Would run next:" >&2; printed_header=1; }
          gate_prefix=""
          [ "$NEXT_REASON" = "gate" ] && gate_prefix="gate · "
          echo "  $n. ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}" >&2
          local _vdesc
          case "$NEXT_STEP" in
            createBranches)  _vdesc="release-${VERSION%.*} branches exist on all upstream repos" ;;
            upstreamRelease) _vdesc="v$VERSION tag exists on all upstream component repos (submariner-operator, submariner, lighthouse, shipyard, subctl)" ;;
            ecFixes)         _vdesc="EC passes on Konflux snapshot" ;;
            *)               _vdesc="${STEP_VERIFIER[$NEXT_STEP]}" ;;
          esac
          echo "       ${gate_prefix}auto-verifies: ${_vdesc} (${STEP_VERIFIER[$NEXT_STEP]}; chains if passes, breaks if preconditions unmet)" >&2
          local _hint="${STEP_SKILL_HINT[$NEXT_STEP]:-}"
          [ -n "$_hint" ] && echo "       hint: $_hint" >&2
          if [ -z "$first_gate" ]; then
            first_gate="$_vdesc"
            first_gate_title="${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}"
          fi
          step_statuses[$NEXT_STEP]=complete
          # find_next_step sets NEXT_STEP and NEXT_REASON as side effects.
          find_next_step "$VERSION" "$RELEASE_TYPE" "$TRACKER"
          continue
        fi
        # Arm (c): no verifier → hard stop with the step's skill hint.
        stop="$NEXT_STEP"
        stop_title="${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}"
        stop_reason="${STEP_SKILL_HINT[$NEXT_STEP]:-complete this step manually}"
        break
        ;;

      run)
        n=$((n + 1))
        [ -z "$printed_header" ] && { echo "Would run next:" >&2; printed_header=1; }
        script="${STEP_SCRIPT[$NEXT_STEP]:-}"
        args="${STEP_EXTRA_ARGS[$NEXT_STEP]:-}"
        level="${AUTOMATION_LEVEL[$NEXT_STEP]:-auto}"
        # Annotate in_progress steps so the numbered entry visually connects
        # to the upfront ⚠ warning — otherwise the operator must mentally
        # match the step name across two separate blocks.
        local _dr_note=""
        [ "${step_statuses[$NEXT_STEP]:-}" = "in_progress" ] && \
          _dr_note=" (in_progress)"
        echo "  $n. ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}${_dr_note}" >&2
        local _dr_dispatch="run"
        local _dr_stop_reason="runs the script then pauses for review — re-run /autorelease $VERSION to execute"
        if [ "$NEXT_STEP" = rpmLockfiles ] && [ "${step_refresh[$NEXT_STEP]:-}" = true ]; then
          echo "       first: ${STEP_VERIFIER[$NEXT_STEP]} (refresh pending — may wait for PRs or require repair)" >&2
          _dr_dispatch="once no PRs are open, run"
          _dr_stop_reason="runs the updater once no PRs are open, then pauses for review"
        elif [ -n "${STEP_VERIFIER[$NEXT_STEP]:-}" ]; then
          echo "       first: ${STEP_VERIFIER[$NEXT_STEP]} (may wait for PRs, advance, or require repair)" >&2
          _dr_dispatch="if needed after verification, run"
          _dr_stop_reason="verifies existing work first; may wait, advance, or run the script and pause for review"
        fi
        if [ -n "$args" ]; then
          echo "       $_dr_dispatch: $script $VERSION $args" >&2
        else
          echo "       $_dr_dispatch: $script $VERSION" >&2
        fi
        # Side effect, statically — four-way, matching classify_log_growth's
        # domain: RELEASE_YAML_STEPS write a release CR (apply/watch);
        # DIRECT_PUSH_STEPS push directly to main (no PR); other run scripts
        # push a PR/MR; releaseNotes edits notes in-repo and grows no push log.
        if [ -n "${RELEASE_YAML_STEPS[$NEXT_STEP]:-}" ]; then
          echo "       → then: make apply/watch (release CR)" >&2
        elif [ -n "${DIRECT_PUSH_STEPS[$NEXT_STEP]:-}" ]; then
          echo "       → then: git push (direct push, no PR; wait ~15-30 min for rebuild)" >&2
        elif [ "$NEXT_STEP" = "cveFixes" ]; then
          echo "       → then: per-repo fork-remote PRs (see each repo's PR command: block in the output)" >&2
        elif [ "$NEXT_STEP" != "releaseNotes" ]; then
          echo "       → then: git push (opens PR/MR)" >&2
        fi
        step_statuses[$NEXT_STEP]=complete
        # A review run step is the stop point: it runs, then the real loop breaks.
        if [ "$level" = "review" ]; then
          stop="$NEXT_STEP"
          stop_title="${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}"
          stop_reason="$_dr_stop_reason"
          break
        fi
        # find_next_step sets NEXT_STEP and NEXT_REASON as side effects.
        find_next_step "$VERSION" "$RELEASE_TYPE" "$TRACKER"
        continue
        ;;

      manual)
        stop="$NEXT_STEP"
        stop_title="${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}"
        stop_reason="complete manually, then re-run /autorelease $VERSION"
        break
        ;;

      *)
        echo "❌ Unknown dispatch reason: $NEXT_REASON" >&2
        return 1
        ;;
    esac
  done

  # Epilogue: stop line + optimism footnote, only when the walk stopped AT a step.
  # The all_done / fbcProdUrls terminals carry their own wording and are gated out
  # here by the empty $stop.
  if [ -n "$stop" ]; then
    echo "" >&2
    if [ -n "$first_gate" ]; then
      # The path crossed a verifier gate — present the terminal as conditional so
      # it never reads as definitive (a passing gate would carry the walk further).
      echo "Earliest possible stop: $first_gate_title (verifier: $first_gate)" >&2
      echo "Otherwise stops at: $stop_title — $stop_reason" >&2
    else
      echo "Stops at: $stop_title — $stop_reason" >&2
    fi
    echo "Note: this offline preview is optimistic — verifier gates proceed only" >&2
    echo "      if their live check passes; run steps assume their inputs are" >&2
    echo "      already pushed/merged/rebuilt and that each script succeeds and" >&2
    echo "      self-completes; side effects are best-effort predictions." >&2
  fi
}

# --- Preflight: report tool/cred readiness before a full run ---
# Purely additive and read-only: it NEVER blocks. A failed probe prints a ⚠ with
# the fix and the run proceeds — a run may not reach the step that needs the
# missing tool, and oc-dependent verifiers already fail closed (the gate just
# won't chain). It exists to turn two bad failure modes into one up-front line:
# gh-unauthed (today a cryptic mid-run script failure) and oc-not-logged-in
# (today a *silent* verifier that stops at a gate that should have chained). Runs
# only on the full-run path (after the one-shot --flag dispatches), so --dry-run
# and the --complete/--refresh/--close modes stay fast and offline.
# Callable from tests (outside the _AUTORELEASE_TESTING guard).
run_preflight() {
  echo "Preflight:" >&2
  local tool oc_user

  # jq, git — required by the conductor itself; presence only (no auth). Proven
  # present by the time we reach here (tracker read + GIT_ROOT succeeded), so the
  # ⚠ arms are defensive; listing them keeps the readiness report complete.
  for tool in jq git; do
    if command -v "$tool" >/dev/null 2>&1; then
      echo "  ✓ $tool" >&2
    else
      echo "  ⚠ $tool not found — install it ($tool is required)" >&2
    fi
  done

  # acli — Jira reads drive step detection.  Exit-code-only probe: run
  # "acli jira auth status" and trust its exit code (0 = authenticated, non-zero
  # = not authenticated).  All output is discarded so substring matches in negation
  # messages (e.g., "Unauthenticated" contains "authenticated"; "You are not logged
  # in" contains "logged in") cannot produce false positives.  This is also a simple
  # command rather than a pipeline, so set -o pipefail does not interfere.
  if ! command -v acli >/dev/null 2>&1; then
    echo "  ⚠ acli not found — install it (Jira reads drive step detection)" >&2
  elif acli jira auth status </dev/null >/dev/null 2>&1; then
    echo "  ✓ acli — Jira authenticated" >&2
  else
    echo "  ⚠ acli — not authenticated to Jira; see 'Jira login' in README.md" >&2
  fi

  # gh — push/PR steps (bundleShas, retest comments, …) call it. Unauthed today
  # surfaces as a cryptic mid-run failure deep inside a step script.
  if ! command -v gh >/dev/null 2>&1; then
    echo "  ⚠ gh not found — install it (needed for push/PR steps)" >&2
  elif gh auth status >/dev/null 2>&1; then
    echo "  ✓ gh — authenticated" >&2
  else
    echo "  ⚠ gh — not authenticated; run: gh auth login (needed for push/PR steps)" >&2
  fi

  # oc — verifiers `oc get` to confirm gate/hint steps. Not logged in means they
  # fail closed: the gate stops for manual completion instead of chaining, which
  # reads as a confusing early stop unless flagged here.
  if ! command -v oc >/dev/null 2>&1; then
    echo "  ⚠ oc not found — verifier gate steps can't self-confirm (they'll stop for manual completion)" >&2
  elif oc_user=$(oc whoami 2>/dev/null); then
    echo "  ✓ oc — logged in ($oc_user)" >&2
  else
    echo "  ⚠ oc — not logged in; verifier gate steps can't self-confirm until you run: oc login --web <cluster>" >&2
  fi

  # registry.redhat.io / ~/.docker/config.json — prod index probes (auto-close) use
  # "oc image extract" (reads ~/.docker/config.json) and "skopeo inspect" (reads
  # /run/containers/auth.json, then falls back to ~/.docker/config.json). Checking
  # ~/.docker/config.json covers both tools; podman users who ran "podman login"
  # without --authfile wrote to /run/containers/auth.json only, so the warning fires
  # for them — the fix includes the podman-compatible alternative below.
  # Warn-only: blocking on registry auth would prevent all pre-prod steps from running.
  # _PREFLIGHT_DOCKER_CFG may be set by tests to override the default path.
  local _docker_cfg="${_PREFLIGHT_DOCKER_CFG:-$HOME/.docker/config.json}"
  if [ ! -f "$_docker_cfg" ]; then
    echo "  ⚠ registry.redhat.io: $_docker_cfg not found — prod index probes will" >&2
    echo "    return unreachable. To fix: docker login registry.redhat.io" >&2
    echo "    (or podman: podman login --authfile ~/.docker/config.json registry.redhat.io)" >&2
  elif ! command -v jq >/dev/null 2>&1; then
    : # jq absent — jq-missing warning already emitted above; skip registry check
  elif ! jq -e '.auths["registry.redhat.io"]' "$_docker_cfg" >/dev/null 2>&1; then
    echo "  ⚠ registry.redhat.io: not in $_docker_cfg — prod index probes will" >&2
    echo "    return unreachable. To fix: docker login registry.redhat.io" >&2
    echo "    (or podman: podman login --authfile ~/.docker/config.json registry.redhat.io)" >&2
  elif ! jq -e '.auths["registry.redhat.io"] | (.auth // .identitytoken // "") | length > 0' \
         "$_docker_cfg" >/dev/null 2>&1; then
    echo "  ⚠ registry.redhat.io: credentials empty in $_docker_cfg — prod index probes will" >&2
    echo "    return unreachable. To fix: docker login registry.redhat.io" >&2
    echo "    (or podman: podman login --authfile ~/.docker/config.json registry.redhat.io)" >&2
  else
    echo "  ✓ registry.redhat.io — credentials in $_docker_cfg" >&2
  fi

  echo "" >&2
  return 0
}

# _print_step_hint: display a gate/hint stop line with its skill hint and
# the appropriate re-run or --complete instruction.
# Args: $1=step_key  $2=reason ("gate"|"hint")
# Reads globals: STEP_TITLES, STEP_SKILL_HINT, STEP_VERIFIER, VERSION.
# All output to stderr.
_print_step_hint() {
  local step="$1" reason="$2"
  if [ "$reason" = "gate" ]; then
    echo "⏸ ${STEP_TITLES[$step]:-$step}: GATE" >&2
  else
    echo "→ ${STEP_TITLES[$step]:-$step}" >&2
  fi
  echo "  ${STEP_SKILL_HINT[$step]:-Complete this step manually}" >&2
  # Verifier-backed steps can be re-detected on the next run; --complete is the
  # manual escape. Steps without verifiers ONLY advance via --complete.
  if [ -n "${STEP_VERIFIER[$step]:-}" ]; then
    echo "  Re-run once done: /autorelease $VERSION" >&2
    echo "  Or mark done manually: /autorelease $VERSION --complete $step" >&2
  else
    echo "  When done: /autorelease $VERSION --complete $step" >&2
  fi
}

# run_conductor: multi-step dispatch loop.
# Callable from tests (outside the _AUTORELEASE_TESTING guard).
# Caller must set globals: VERSION, RELEASE_TYPE, TRACKER, AUTORELEASE_PUSH_LOG,
#   ran_pr_step, ran_release_yaml_step, ran_direct_push_step.
# Caller must declare+initialize: step_statuses, verified_steps (assoc arrays).
run_conductor() {
  local prev_step="" _tav_rc=0
  local local_script="" local_args="" local_title="" local_level="" local_exit=0
  local _log_before=0 _log_after=0 _growth_flag="" _rstep_status=""

  while true; do
    # find_next_step sets NEXT_STEP and NEXT_REASON as side effects.
    find_next_step "$VERSION" "$RELEASE_TYPE" "$TRACKER"

    case "$NEXT_REASON" in
      all_done)
        # Item 9: every tracked step — including fbcProdUrls, the prod-URL FBC
        # conversion — is complete, so the prod-URL step always precedes the epic
        # close. Now, and only now, auto-resolve the tracker if the release is
        # provably live in production (bundle + every in-scope operator index) —
        # the automated equivalent of the manual --close. On any shortfall
        # (not-shipped/unreachable) try_auto_close prints why and we fall through
        # to the standard message, which never claims the release shipped.
        #
        # tracker_is_open gates this so re-runs on an already-resolved release
        # skip the registry probes and the (comment-adding) re-close entirely.
        if tracker_is_open "$VERSION" && try_auto_close "$VERSION"; then
          break
        fi
        echo "" >&2
        echo "✅ All steps complete for $VERSION" >&2
        break
        ;;

      gate|hint)
        # Chain past the step if an external verifier confirms it already happened.
        # Exit codes: 0=verified, 1=not done, 2=precondition failure, 3=work in progress.
        _tav_rc=0; try_auto_verify "$NEXT_STEP" || _tav_rc=$?
        if [ "$_tav_rc" -eq 0 ]; then
          step_statuses[$NEXT_STEP]='complete'
          _AUTORELEASE_NOFETCH=1
          continue
        fi
        if [ "$_tav_rc" -eq 2 ]; then
          echo "  ⚠ Cannot verify ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP} — check preconditions above" >&2
          echo "  Re-run once done: /autorelease $VERSION" >&2
          break
        fi
        # Terminal-message special case: fbcProdUrls is last in STEP_ORDER and
        # its deps cover every other step, so reaching it here means every
        # release-shipping step is complete and only the prod-URL conversion
        # remains. verify_fbcProdUrls returns 1 until that conversion lands in the
        # FBC template — a real next action, not a blocker. The epic is NOT
        # auto-closed here: once the operator does the conversion and re-runs, the
        # verifier passes, the walk reaches all_done, and auto-close resolves the
        # tracker there. Print a distinct message (which points at the conversion
        # and says to re-run when done).
        if [ "$NEXT_STEP" = "${STEP_ORDER[-1]}" ]; then
          print_terminal_summary
          break
        fi

        # Verifier failed or doesn't exist — stop with hint
        echo "" >&2
        _print_step_hint "$NEXT_STEP" "$NEXT_REASON"
        break
        ;;

      run)
        # Same-step guard: the script ran (exit 0) but the tracker still shows the
        # step incomplete. First try the verifier — for review-level steps this
        # checks that PRs are merged and auto-advances if so. Only fall through
        # to the warning if the verifier says not done yet.
        if [ "$NEXT_STEP" = "$prev_step" ]; then
          _tav_rc=0; try_auto_verify "$NEXT_STEP" || _tav_rc=$?
          if [ "$_tav_rc" -eq 0 ]; then
            step_statuses[$NEXT_STEP]='complete'
            _AUTORELEASE_NOFETCH=1
            continue
          fi
          if [ "$_tav_rc" -eq 2 ]; then
            echo "  ⚠ Cannot verify ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP} — check preconditions above" >&2
            echo "  Re-run once done: /autorelease $VERSION" >&2
            break
          fi
          if [ "$_tav_rc" -eq 3 ]; then
            echo "" >&2
            echo "⏳ ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}: PRs open, waiting for merge" >&2
            echo "  Re-run after PRs merge: /autorelease $VERSION" >&2
            break
          fi
          echo "" >&2
          echo "⚠️  ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}: ran, but isn't complete yet" >&2
          echo "  Its changes likely need to propagate first — push any commits," >&2
          echo "  merge the PR(s), and wait for the rebuild, then:" >&2
          echo "  Re-run: /autorelease $VERSION" >&2
          echo "  Or, if the step is actually done: /autorelease $VERSION --complete $NEXT_STEP" >&2
          break
        fi
        prev_step="$NEXT_STEP"

        # Check existing work even with a fresh tracker or a failed earlier Jira
        # start write. Pending repairs must not be reset or regenerated.
        local_status="${step_statuses[$NEXT_STEP]:-}"
        if [ -n "${STEP_VERIFIER[$NEXT_STEP]:-}" ]; then
          _tav_rc=0; try_auto_verify "$NEXT_STEP" "${step_refresh[$NEXT_STEP]:-}" || _tav_rc=$?
          if [ "$_tav_rc" -eq 0 ]; then
            step_statuses[$NEXT_STEP]='complete'
            _AUTORELEASE_NOFETCH=1
            continue
          fi
          if [ "$_tav_rc" -eq 2 ]; then
            echo "  ⚠ Cannot verify ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP} — check preconditions above" >&2
            echo "  Re-run once done: /autorelease $VERSION" >&2
            break
          fi
          if [ "$_tav_rc" -eq 3 ]; then
            if [ "$local_status" != in_progress ]; then
              update_step "$VERSION" "$NEXT_STEP" in_progress '{}' "$TRACKER"
            fi
            echo "" >&2
            echo "⏳ ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}: PRs open, waiting for merge" >&2
            echo "  Re-run after PRs merge: /autorelease $VERSION" >&2
            break
          fi
          # No completion accepted — fall through to run the script.
        fi

        local_script="${STEP_SCRIPT[$NEXT_STEP]:-}"
        local_args="${STEP_EXTRA_ARGS[$NEXT_STEP]:-}"
        local_title="${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}"
        local_level="${AUTOMATION_LEVEL[$NEXT_STEP]:-auto}"

        echo "→ $local_title: running $local_script $VERSION $local_args..." >&2
        echo "" >&2

        _log_before=$(wc -c < "$AUTORELEASE_PUSH_LOG" 2>/dev/null || echo 0)
        local_exit=0
        if [ -n "$GIT_ROOT" ]; then
          # shellcheck disable=SC2086  # Intentional word splitting on local_args
          (cd "$GIT_ROOT" && AUTORELEASE_TRACKER_STEP="$NEXT_STEP" "$GIT_ROOT/$local_script" "$VERSION" $local_args) >&2 || local_exit=$?
        else
          # shellcheck disable=SC2086
          AUTORELEASE_TRACKER_STEP="$NEXT_STEP" "$local_script" "$VERSION" $local_args >&2 || local_exit=$?
        fi

        # Classify any push-log growth this step produced. Both kinds can occur
        # across one run (a PR block plus a release-YAML apply/watch block — the
        # retired bundleShas → componentStage auto-chain was the classic case),
        # so set whichever flag matches the step that actually grew the log.
        _log_after=$(wc -c < "$AUTORELEASE_PUSH_LOG" 2>/dev/null || echo 0)
        # classify_log_growth echoes the flag name to set (or "" for no growth);
        # printf -v sets it, so the mapping lives entirely in the tested helper.
        # ran_direct_push_step is in scope (set to "" above).
        _growth_flag=$(classify_log_growth "$NEXT_STEP" "$_log_before" "$_log_after")
        [ -n "$_growth_flag" ] && printf -v "$_growth_flag" '%s' 1

        echo "" >&2
        if [ "$NEXT_STEP" = rpmLockfiles ] && [ "${step_refresh[rpmLockfiles]:-}" = true ]; then
          echo "  If every repo reported no changes but the step was not recorded in Jira (for example, on the macOS VM), run:" >&2
          echo "  /autorelease $VERSION --complete rpmLockfiles" >&2
        fi
        if [ "$local_exit" -eq 2 ]; then
          # No supported automatic repair was found. Source checks cannot
          # diagnose every signed-image or release-policy failure.
          echo "⏸ ${local_title}: NOTHING TO UPDATE" >&2
          echo "  Inspect the exact snapshot's EC report and repair its demonstrated violation." >&2
          echo "  After repair and rebuild, re-run: /autorelease $VERSION" >&2
          break
        fi

        if [ "$local_exit" -ne 0 ]; then
          echo "❌ ${local_title} failed (exit $local_exit)" >&2
          echo "  Fix the issue, then re-run: /autorelease $VERSION" >&2
          # Most common cause of a downstream-step failure isn't a bug — it's an
          # earlier step's commits not yet pushed/merged/rebuilt. Name the dep so
          # the operator checks propagation first (no-op for dep-less steps).
          print_propagation_note "$NEXT_STEP" >&2
          exit 1
        fi

        if [ "$local_level" = "review" ]; then
          echo "⏸ ${local_title}: REVIEW" >&2
          # Attempt automatic push/PR creation; fall back to manual pending actions
          # on failure. _try_auto_push rewrites the push log on success so the
          # Pending Actions trailer shows only the remaining manual steps (apply/watch).
          if _try_auto_push "$AUTORELEASE_PUSH_LOG" "$NEXT_STEP" "$_log_before" >&2; then
            if [ "$_growth_flag" = ran_pr_step ]; then
              # Publication changed the evidence since any pre-dispatch check.
              # Record PR links now, while retaining this review boundary.
              unset "verified_steps[$NEXT_STEP]"
              try_auto_verify "$NEXT_STEP" "${step_refresh[$NEXT_STEP]:-}" || true
            fi
          fi
          print_review_stop "$AUTORELEASE_PUSH_LOG" "$VERSION" >&2
          # Review-level steps intentionally stay in_progress until the verifier
          # confirms external state (PRs merged, etc.).
          break
        fi

        # State only what we observed — the script exited 0. Whether it marked
        # itself complete is confirmed by the next find_next_step re-walk (which
        # either advances or trips the same-step guard above); claiming
        # "complete" here would pre-empt that check.
        echo "✓ ${local_title}: script succeeded" >&2
        # Quiet the next find_next_step: it re-fetches and would otherwise
        # reprint the whole completed-steps list on every chained iteration.
        _AUTORELEASE_QUIET=true
        # Clear NOFETCH so find_next_step re-fetches fresh Jira state on the
        # next iteration (NOFETCH may have been set by a prior gate-arm chain).
        _AUTORELEASE_NOFETCH=
        # Continue loop — find_next_step will re-fetch comments
        ;;

      manual)
        # A manual step has no script, hint, or verifier, so re-running just
        # stops here again — --complete is the only way to advance.
        echo "" >&2
        echo "→ ${STEP_TITLES[$NEXT_STEP]:-$NEXT_STEP}: manual step" >&2
        echo "  Complete this step manually, then mark it done:" >&2
        echo "  /autorelease $VERSION --complete $NEXT_STEP" >&2
        break
        ;;

      *)
        echo "❌ Unknown dispatch reason: $NEXT_REASON" >&2
        exit 1
        ;;
    esac
  done
}

# =================================================================
# Main execution — functions above are the testable unit; this block
# is the real entrypoint, skipped under _AUTORELEASE_TESTING=true.
# =================================================================

if [ "${_AUTORELEASE_TESTING:-}" != "true" ]; then

  # Arg handling
  COMPLETE_STEP=""
  REFRESH_STEP=""
  CLOSE=""
  DRY_RUN=""
  VERSION=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --complete)
        [ $# -lt 2 ] && { echo "ERROR: --complete requires a STEP argument" >&2; exit 1; }
        COMPLETE_STEP="$2"; shift 2 ;;
      --refresh)
        [ $# -lt 2 ] && { echo "ERROR: --refresh requires a STEP argument" >&2; exit 1; }
        REFRESH_STEP="$2"; shift 2 ;;
      --close)
        CLOSE=true; shift ;;
      --dry-run)
        DRY_RUN=true; shift ;;
      -*)
        echo "ERROR: Unknown flag '$1'" >&2; usage >&2; exit 1 ;;
      *)
        [ -n "$VERSION" ] && { echo "ERROR: Too many arguments" >&2; usage >&2; exit 1; }
        VERSION="$1"; shift ;;
    esac
  done

  if [ -z "$VERSION" ]; then
    usage >&2
    exit 1
  fi

  # --complete / --refresh / --close / --dry-run are all mutually
  # exclusive one-shot actions.
  _action_count=0
  [ -n "$COMPLETE_STEP" ] && _action_count=$((_action_count + 1))
  [ -n "$REFRESH_STEP" ] && _action_count=$((_action_count + 1))
  [ -n "$CLOSE" ] && _action_count=$((_action_count + 1))
  [ -n "$DRY_RUN" ] && _action_count=$((_action_count + 1))
  if [ "$_action_count" -gt 1 ]; then
    echo "ERROR: --complete, --refresh, --close, and --dry-run are mutually exclusive" >&2
    exit 1
  fi

  # If 2-segment version, resolve to specific patch
  if [[ "$VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
    ORIGINAL="$VERSION"
    RESOLVED=$(_resolve_version "$VERSION")
    VERSION="${RESOLVED%%:*}"
    RESOLVE_SOURCE="${RESOLVED#*:}"
    case "$RESOLVE_SOURCE" in
      tracker)     echo "Resolved $ORIGINAL → $VERSION (from Jira release tracker)" >&2 ;;
      in-progress) echo "Resolved $ORIGINAL → $VERSION (in-progress release)" >&2 ;;
      upstream)    echo "Resolved $ORIGINAL → $VERSION (released on GitHub, Konflux release pending)" >&2 ;;
      released)    echo "Resolved $ORIGINAL → $VERSION (next after ${ORIGINAL}.$(( ${VERSION##*.} - 1 )))" >&2 ;;
      default)     echo "Resolved $ORIGINAL → $VERSION (no prior releases, starting at .0)" >&2 ;;
    esac
  fi

  VERSION=$(_normalize_version "$VERSION")
  _validate_version "$VERSION" || exit 1

  RELEASE_TYPE=$(_detect_release_type "$VERSION")

  # Find tracker (required for completion detection). A Jira query failure
  # (auth/network) returns 2 — report it distinctly so a transient outage never
  # steers the user to create a tracker that may already exist. A genuinely
  # absent tracker (return 0, empty) keeps the "create one first" path.
  TRACKER=$(find_release_tracker "$VERSION") || {
    echo "❌ Could not reach Jira (auth/network) — cannot resolve tracker for $VERSION" >&2
    echo "   Check Jira auth/network, then re-run: /autorelease $VERSION" >&2
    exit 1
  }
  # Dispatch --dry-run BEFORE the tracker guard: a preview must work even when
  # no tracker exists yet (fresh release). run_dry_run handles the empty-TRACKER
  # case itself by treating it as all-steps-pending. Must still be BEFORE the
  # header echo and AUTORELEASE_PUSH_LOG mktemp/trap — a "nothing written"
  # preview must not create a temp file or arm the EXIT trap.
  if [ -n "$DRY_RUN" ]; then
    run_dry_run
    exit $?
  fi

  if [ -z "$TRACKER" ]; then
    echo "No release tracker found for $VERSION — creating one now (~15s)..." >&2
    _new_tracker=$(create_release_tracker "$VERSION" "$RELEASE_TYPE" "pyadav@redhat.com") || {
      echo "❌ Failed to create release tracker for $VERSION" >&2
      echo "   Run manually: /create-release-tracker $VERSION" >&2
      exit 1
    }
    TRACKER="$_new_tracker"
    echo "✓ Tracker created: $TRACKER" >&2
    echo "" >&2
  fi

  # Validate --complete / --refresh step keys before use (fast-fail with helpful
  # error; handle_step_override would also reject unknown keys, but its message
  # comes after a Jira fetch — this surfaces the typo immediately).
  if [ -n "$COMPLETE_STEP" ]; then
    if ! printf '%s\n' "${STEP_ORDER[@]}" | grep -qxF "$COMPLETE_STEP"; then
      echo "❌ Unknown step: $COMPLETE_STEP" >&2
      echo "   Valid steps: ${STEP_ORDER[*]}" >&2
      exit 1
    fi
  fi
  if [ -n "$REFRESH_STEP" ]; then
    if ! printf '%s\n' "${STEP_ORDER[@]}" | grep -qxF "$REFRESH_STEP"; then
      echo "❌ Unknown step: $REFRESH_STEP" >&2
      echo "   Valid steps: ${STEP_ORDER[*]}" >&2
      exit 1
    fi
  fi

  # Handle step overrides (--complete / --refresh) before entering the loop
  if [ -n "$COMPLETE_STEP" ]; then
    handle_step_override "$VERSION" "$COMPLETE_STEP" "complete" "$TRACKER"
    exit $?
  fi
  if [ -n "$REFRESH_STEP" ]; then
    handle_step_override "$VERSION" "$REFRESH_STEP" "in_progress" "$TRACKER"
    exit $?
  fi
  if [ -n "$CLOSE" ]; then
    handle_close "$VERSION"
    exit $?
  fi

  echo "Submariner $VERSION ($RELEASE_TYPE)" >&2
  echo "Tracker: $TRACKER" >&2
  echo "" >&2

  # Readiness report (never blocks) — surfaces gh/oc cred gaps up front instead
  # of as a cryptic mid-run failure or a silently non-chaining verifier gate.
  run_preflight

  # Source updates can run from a feature checkout. Later release YAML and
  # release-note helpers require main; do not switch away from tooling fixes
  # before the source steps have exercised them.
  _cur_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
  if [ -n "$_cur_branch" ] && [ "$_cur_branch" != "main" ] && [ -z "${DRY_RUN:-}" ]; then
    echo "  ⚠ You are on branch '$_cur_branch', not 'main'." >&2
    echo "    Source updates can run here; release YAMLs and release notes require main." >&2
    echo "    Before those steps, finish review and resume from an updated main checkout." >&2
    echo "" >&2
  fi

  # --- Push summary: temp file for scripts to append push/PR commands ---
  AUTORELEASE_PUSH_LOG=$(mktemp "${TMPDIR:-/tmp}/autorelease-pushes-XXXXXX")
  export AUTORELEASE_PUSH_LOG

  # Track which kinds of pending work grew the push log this run (both can occur
  # in one run — see RELEASE_YAML_STEPS note). Drives the trailer line(s).
  ran_pr_step=""
  ran_release_yaml_step=""
  ran_direct_push_step=""

  _autorelease_cleanup() {
    local _exit_code=$?
    set +e
    if [ -s "$AUTORELEASE_PUSH_LOG" ]; then
      echo "" >&2
      echo "━━━ Pending Actions ━━━" >&2
      cat "$AUTORELEASE_PUSH_LOG" >&2
      echo "" >&2
      if [ "$_exit_code" -ne 0 ]; then
        echo "Note: the step above also failed — fix that error before re-running." >&2
      else
        print_pending_trailer "$ran_pr_step" "$ran_release_yaml_step" "$VERSION" "$ran_direct_push_step" >&2
      fi
    fi
    rm -f "$AUTORELEASE_PUSH_LOG"
  }
  trap _autorelease_cleanup EXIT

  # --- Multi-step loop with same-step guard ---
  declare -A step_statuses=()
  declare -A verified_steps=()
  run_conductor

fi
