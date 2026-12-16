#!/usr/bin/env bash
# Exercise branch restoration against disposable repositories, never real releases.
# shellcheck disable=SC2034  # Globals are read by the sourced implementation.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

LABEL_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/update-version-labels.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

# A pre-commit hook can export an absolute index path. Fixture git commands must
# not use the caller's index or object database.
while IFS= read -r git_env; do
  unset "$git_env"
done < <(git rev-parse --local-env-vars)

assert_eq() {
  if [ "$2" != "$3" ]; then
    printf 'FAIL: %s (got: %s; want: %s)\n' "$1" "$2" "$3" >&2
    exit 1
  fi
}

run_case() (
  scenario="$1"
  SUBMARINER_BASE="$TEST_ROOT/$scenario"
  # shellcheck source=../update-version-labels.sh
  source "$LABEL_SCRIPT"
  VERSION=0.25.1
  MAJOR_MINOR=0.25
  RELEASE_BRANCH=release-0.25
  repo=submariner
  [[ "$scenario" == bundle-* ]] && repo=submariner-operator
  repo_dir="$SUBMARINER_BASE/$repo"
  mkdir -p "$repo_dir/package"
  git init -q -b original "$repo_dir"
  cd "$repo_dir"
  git config user.name 'Version Label Test'
  git config user.email 'test@example.invalid'
  git config core.hooksPath /dev/null
  git config commit.gpgsign false
  # Cleanup must notice untracked files even when the user normally hides them.
  git config status.showUntrackedFiles no

  initial_version=0.25.0
  [[ "$scenario" == no-op* || "$scenario" == binary-only ]] && initial_version="$VERSION"
  read -ra files <<< "${COMPONENT_DOCKERFILES[$repo]}"
  first="${files[0]}"
  second="${files[1]:-$first}"
  binary_version='${BASE_BRANCH}'
  [[ "$scenario" != no-op* ]] || binary_version="v$VERSION"
  [ "$scenario" != literal-version ] || binary_version=v0.25.0
  for file in "${files[@]}"; do
    printf 'ARG BASE_BRANCH=release-0.25\nFROM scratch\nARG BASE_BRANCH\nRUN go build -ldflags "-X main.version=%s -X main.gitCommitHash=preserved"\nLABEL version="v%s"\n' \
      "$binary_version" "$initial_version" > "$file"
  done
  if [ "$repo" = submariner-operator ]; then
    printf 'FROM scratch\nLABEL csv-version="0.25.0"\nLABEL release="v0.25.0"\nLABEL version="v0.25.0"\n' \
      > bundle.Dockerfile.konflux
  fi
  printf 'baseline work\n' > payload
  git add -A
  git commit -qm base
  git checkout -qb "$RELEASE_BRANCH"

  case "$scenario" in
    missing-first) git rm -q -- "$first" ;;
    missing-later*) git rm -q -- "$second" ;;
    malformed-first) printf 'LABEL version="vlatest"\n' > "$first" ;;
    malformed-later) printf 'LABEL version="vlatest"\n' > "$second" ;;
    missing-flags-first) sed -i 's/main.version=/main.buildTag=/' "$first" ;;
    missing-flags-later) sed -i 's/main.version=/main.buildTag=/' "$second" ;;
    bundle-malformed) printf 'LABEL csv-version="invalid"\n' > bundle.Dockerfile.konflux ;;
    arg-*)
      for file in "${files[@]}"; do set_component_version "$file" 0.25.0 arg; done
      if [ "$scenario" = arg-overridden ]; then
        mkdir -p .tekton
        printf 'SUBMARINER_VERSION=v0.0.0\n' > .tekton/konflux.args
      fi ;;
  esac
  git add -A
  if ! git diff --cached --quiet; then git commit -qm 'Failure fixture'; fi
  git checkout -q original
  # Divergent branches make checkout reject partial edits. The same-content
  # variant also verifies that we refuse to carry edits even when Git permits it.
  if [ "$scenario" != missing-later-same ]; then
    printf 'FROM scratch\nLABEL version="v0.26.0"\n' > "$first"
    git add -- "$first"
    git commit -qm 'Original branch differs from release'
  fi
  original_sha=$(git rev-parse HEAD)
  if [ "$scenario" = ignored-tracked ]; then
    git checkout -q "$RELEASE_BRANCH"
    mkdir -p local-cache
    printf 'upstream tracked content\n' > local-cache/grype
    git add local-cache/grype
    git commit -qm 'Tracked only on release'
    git checkout -q original
  fi
  if [[ "$scenario" == ignored-* ]]; then
    printf 'local-cache/\n' > .gitignore
    git add .gitignore
    git commit -qm 'Ignore local cache only on original branch'
    original_sha=$(git rev-parse HEAD)
    mkdir local-cache
    printf 'private cached binary\n' > local-cache/grype
  fi
  git init -q --bare "$SUBMARINER_BASE/origin.git"
  git remote add origin "$SUBMARINER_BASE/origin.git"
  if [ "$scenario" = local-base ]; then
    git push -q origin original:devel
  else
    git push -q origin "$RELEASE_BRANCH"
  fi
  if [ "$scenario" = stale-origin ]; then
    # Default fetches in a single-branch clone do not refresh the release ref.
    git push -q origin original:devel
    git config remote.origin.fetch '+refs/heads/devel:refs/remotes/origin/devel'
    stale_sha=$(git rev-parse "origin/$RELEASE_BRANCH")
    git checkout -q "$RELEASE_BRANCH"
    printf 'new upstream change\n' > upstream-change
    git add upstream-change
    git commit -qm 'New upstream release work'
    upstream_sha=$(git rev-parse HEAD)
    git push -q origin "$RELEASE_BRANCH"
    git update-ref "refs/remotes/origin/$RELEASE_BRANCH" "$stale_sha"
    git checkout -q original
  fi
  if [ "$scenario" = dirty ]; then
    printf 'staged work\n' >> payload
    git add payload
    printf 'unstaged work\n' >> payload
    printf 'private untracked notes\n' > notes
    initial_status=$(git status --porcelain --untracked-files=all)
    initial_index=$(git show :payload)
    initial_payload=$(< payload)
  fi
  expected_branch=original
  if [ "$scenario" = detached ]; then
    git checkout -q --detach
    expected_branch=HEAD
  fi

  # Failure injection only: all successful git and sed operations are real.
  git() {
    if [ "$scenario" = untracked-after-commit ] && [ "${1:-}" = commit ]; then
      command git "$@" || return
      printf 'Simulated commit-hook artifact\n' > hook-artifact
      return
    fi
    if [ "$scenario" = commit-failure ] && [ "${1:-}" = commit ]; then
      return 1
    fi
    if [ "$scenario" = stage-failure ] && [ "${1:-}" = add ]; then return 1; fi
    if [[ "$scenario" == *checkout-failure ]] &&
       [ "${1:-}" = checkout ] && [ "${3:-}" = original ]; then
      echo 'Injected checkout failure' >&2
      return 1
    fi
    if [ "${1:-}" = status ] &&
       { [ "$scenario" = initial-status-failure ] ||
         { [ "$scenario" = status-failure ] && [ "$(command git branch --show-current)" = fix-version-labels-0.25.1 ]; }; }; then
      echo 'Injected status failure' >&2
      return 1
    fi
    if [ "$scenario" = fetch-failure ] && [ "${1:-}" = fetch ]; then return 1; fi
    command git "$@"
  }
  sed() {
    case "$scenario:${*: -1}" in
      "sed-first:$first"|"sed-later:$second")
        echo 'Injected sed failure' >&2
        return 1 ;;
    esac
    command sed "$@"
  }

  if [ "$scenario" = pending-fix ]; then
    git checkout -qb fix-version-labels-0.25.1 "$RELEASE_BRANCH"
    printf 'unpublished review correction\n' > pending-repair
    git add pending-repair; git commit -qm 'Preserve pending repair'
    pending_sha=$(git rev-parse HEAD)
    git checkout -q original
  fi

  log="$SUBMARINER_BASE/output.log"
  # Do not invoke conditionally: keep production's set -e behavior active so
  # unhandled command failures cannot look like successfully tested cleanup.
  update_repo "$repo" > "$log" 2>&1
  branch=$(command git rev-parse --abbrev-ref HEAD)
  dirty=$(command git status --porcelain --untracked-files=all)
  assert_eq 'original branch commit preserved' "$(command git rev-parse original)" "$original_sha"
  if [[ "$scenario" == ignored-* ]]; then
    assert_eq 'formerly ignored files excluded from commit' \
      "${#REPOS_UPDATED[@]}" 0
    assert_eq 'local cache content preserved' "$(< local-cache/grype)" 'private cached binary'
  fi

  case "$scenario" in
    success|detached|stale-origin|local-base|bundle-preserved|bundle-malformed|literal-version|binary-only)
      assert_eq 'restored branch' "$branch" "$expected_branch"
      assert_eq 'restored original commit' "$(command git rev-parse HEAD)" "$original_sha"
      assert_eq 'clean after success' "$dirty" ''
      assert_eq 'success recorded' "${#REPOS_UPDATED[@]}" 1
      assert_eq 'no failures' "${#REPOS_FAILED[@]}" 0
      command git show "fix-version-labels-0.25.1:$first" | grep -q 'version="v0.25.1"'
      assert_eq 'compiled version matches the image version' \
        "$(command git show "fix-version-labels-0.25.1:$first" | grep -oE -- '-X main.version=[^ ]+')" \
        '-X main.version=v0.25.1'
      command git show "fix-version-labels-0.25.1:$first" | grep -qF -- '-X main.gitCommitHash=preserved'
      if [[ "$scenario" == bundle-* ]]; then
        assert_eq 'bundle metadata deferred unchanged to bundle generation' \
          "$(command git show fix-version-labels-0.25.1:bundle.Dockerfile.konflux)" \
          "$(command git show release-0.25:bundle.Dockerfile.konflux)"
      fi
      if [ "$scenario" = stale-origin ]; then
        assert_eq 'fix includes current upstream' \
          "$(command git merge-base "$upstream_sha" fix-version-labels-0.25.1)" "$upstream_sha"
      fi
      ;;
    arg-form)
      assert_eq 'build-argument update restored branch' "$branch" original
      assert_eq 'build-argument update clean' "$dirty" ''
      assert_eq 'build-argument update recorded' "${#REPOS_UPDATED[@]}:${#REPOS_FAILED[@]}" 1:0
      assert_eq 'build-argument update changes only the default' \
        "$(command git diff release-0.25 fix-version-labels-0.25.1 -- "$first" | grep '^[-+][^-+]')" \
        $'-ARG SUBMARINER_VERSION=v0.25.0\n+ARG SUBMARINER_VERSION=v0.25.1'
      command git show "fix-version-labels-0.25.1:$first" > "$SUBMARINER_BASE/updated.Dockerfile"
      component_version_matches "$SUBMARINER_BASE/updated.Dockerfile" 0.25.1
      ;;
    arg-overridden)
      assert_eq 'overridden version leaves original branch' "$branch" original
      assert_eq 'overridden version clean' "$dirty" ''
      assert_eq 'overridden version recorded' "${REPOS_FAILED[0]:-}" "$repo:version-arg-overridden"
      assert_eq 'overridden version makes no fix branch' "$(command git branch --list fix-version-labels-0.25.1)" ''
      grep -qF '.tekton/konflux.args' "$log"
      ;;
    pending-fix)
      assert_eq 'pending repair leaves original checkout' "$branch" original
      assert_eq 'pending repair branch commit preserved' "$(command git rev-parse fix-version-labels-0.25.1)" "$pending_sha"
      assert_eq 'pending repair records failure' "${REPOS_FAILED[0]:-}" "$repo:existing-fix-branch"
      ;;
    dirty|initial-status-failure|fetch-failure|status-failure|ignored-artifact|ignored-tracked)
      assert_eq 'unsafe update leaves original branch' "$branch" original
      assert_eq 'unsafe update records failure' "${#REPOS_FAILED[@]}" 1
      assert_eq 'unsafe update makes no fix branch' "$(command git branch --list fix-version-labels-0.25.1)" ''
      if [ "$scenario" = dirty ]; then
        assert_eq 'dirty status preserved' "$dirty" "$initial_status"
        assert_eq 'staged content preserved' "$(command git show :payload)" "$initial_index"
        assert_eq 'unstaged content preserved' "$(< payload)" "$initial_payload"
        assert_eq 'untracked content preserved' "$(< notes)" 'private untracked notes'
      fi
      if [ "$scenario" = ignored-artifact ] || [ "$scenario" = status-failure ]; then
        assert_eq 'unsafe target checkout reported' "${REPOS_FAILED[0]:-}" "$repo:unsafe-checkout"
      fi
      ;;
    no-op)
      assert_eq 'no-op restored branch' "$branch" original
      assert_eq 'no-op clean' "$dirty" ''
      assert_eq 'no-op recorded' "${REPOS_SKIPPED[0]:-}" "$repo:no-changes"
      assert_eq 'no-op no failures' "${#REPOS_FAILED[@]}" 0
      if command git show-ref --verify --quiet refs/heads/fix-version-labels-0.25.1; then
        echo 'FAIL: no-op fix branch was not removed' >&2
        exit 1
      fi
      ;;
    missing-first|malformed-first|sed-first|missing-flags-first)
      assert_eq 'clean failure restored branch' "$branch" original
      assert_eq 'clean failure preserved commit' "$(command git rev-parse HEAD)" "$original_sha"
      assert_eq 'clean failure no edits' "$dirty" ''
      assert_eq 'failure recorded' "${#REPOS_FAILED[@]}" 1
      assert_eq 'no success' "${#REPOS_UPDATED[@]}" 0
      ;;
    missing-later*|malformed-later|sed-later|missing-flags-later|commit-failure|stage-failure)
      assert_eq 'partial work stays on fix branch' "$branch" fix-version-labels-0.25.1
      if [ -z "$dirty" ]; then echo 'FAIL: partial changes lost' >&2; exit 1; fi
      grep -q 'version="v0.25.1"' "$first"
      grep -q 'Review and commit or stash' "$log"
      assert_eq 'failure recorded once' "${#REPOS_FAILED[@]}" 1
      assert_eq 'no success' "${#REPOS_UPDATED[@]}" 0
      ;;
    *checkout-failure|untracked-after-commit)
      assert_eq 'failed restore keeps fix branch' "$branch" fix-version-labels-0.25.1
      if [ "$scenario" = untracked-after-commit ]; then
        expected_artifact='?? hook-artifact'
        assert_eq 'untracked work preserved' "$dirty" "$expected_artifact"
        grep -q 'Review and commit or stash' "$log"
      else
        assert_eq 'failed restore stays clean' "$dirty" ''
        grep -Eq 'Failed to restore|Cannot inspect worktree' "$log"
      fi
      assert_eq 'restore failure recorded' "${REPOS_FAILED[0]:-}" "$repo:restore-failed"
      assert_eq 'not recorded as skipped' "${#REPOS_SKIPPED[@]}" 0
      ;;
  esac

  # A cleanup failure must remain a nonzero overall result, not mark the step done.
  get_gh_user() { :; }
  summary_rc=0
  print_summary > /dev/null || summary_rc=$?
  if [ "${#REPOS_FAILED[@]}" -gt 0 ]; then
    assert_eq 'summary reports failure' "$summary_rc" 1
  else
    assert_eq 'summary reports success' "$summary_rc" 0
  fi
  echo "  ✓ $scenario"
)

cases=(pending-fix dirty stale-origin local-base fetch-failure initial-status-failure
       success detached no-op missing-first missing-later missing-later-same
       malformed-first malformed-later sed-first sed-later missing-flags-first missing-flags-later
       bundle-malformed bundle-preserved literal-version binary-only commit-failure stage-failure checkout-failure no-op-checkout-failure status-failure
       untracked-after-commit ignored-artifact ignored-tracked arg-form arg-overridden)
for scenario in "${cases[@]}"; do run_case "$scenario"; done

# Exercise main against the complete repo set; only Jira is replaced by a log.
main_case() (
  local scenario="$1" repo file repo_dir rc
  SUBMARINER_BASE="$TEST_ROOT/main-$scenario"
  # shellcheck source=../update-version-labels.sh
  source "$LABEL_SCRIPT"
  mkdir -p "$SUBMARINER_BASE"
  export LABEL_TRACKER_LOG="$SUBMARINER_BASE/tracker.log"
  : > "$LABEL_TRACKER_LOG"
  TRACKER_LIB="$SUBMARINER_BASE/tracker.sh"
  cat > "$TRACKER_LIB" <<'TRACKER'
find_release_tracker() { printf 'TEST-1\n'; }
update_step() { printf '%s\n' "$3" >> "$LABEL_TRACKER_LOG"; }
TRACKER
  for repo in $COMPONENT_VERSION_REPOS; do
    [ "$scenario:$repo" != missing:subctl ] || continue
    repo_dir="$SUBMARINER_BASE/$repo"
    mkdir -p "$repo_dir/package"
    git init -q -b original "$repo_dir"
    cd "$repo_dir"
    git config user.name 'Version Label Test'
    git config user.email test@example.invalid
    git config core.hooksPath /dev/null
    git config commit.gpgsign false
    for file in ${COMPONENT_DOCKERFILES[$repo]}; do
      if [ "$scenario" = updated ]; then
        printf 'LABEL version="v0.25.0"\n' > "$file"
      else
        printf 'LABEL version="v0.25.1"\n' > "$file"
      fi
      if [ "$repo" != shipyard ]; then
        binary_version=v0.25.1
        [ "$scenario" != updated ] || binary_version='${BASE_BRANCH}'
        printf 'RUN go build -ldflags "-X main.version=%s"\n' "$binary_version" >> "$file"
      fi
    done
    git add -A
    git commit -qm base
    git branch release-0.25
    git init -q --bare "$SUBMARINER_BASE/$repo.git"
    git remote add origin "$SUBMARINER_BASE/$repo.git"
    git push -q origin release-0.25
  done
  git() {
    if [ "$scenario" = failed ] && [ "${1:-}" = fetch ] && [ "${PWD##*/}" = subctl ]; then return 1; fi
    command git "$@"
  }
  get_gh_user() { printf 'test-user\n'; }
  local -a args=(0.25.1)
  [ "$scenario" != filtered ] || args+=(submariner)
  set +e
  (set -e; main "${args[@]}") > "$SUBMARINER_BASE/output.log" 2>&1
  rc=$?
  set -e
  case "$scenario" in
    noop)
      assert_eq 'all-current succeeds' "$rc" 0
      assert_eq 'all-current completes' "$(< "$LABEL_TRACKER_LOG")" $'in_progress\ncomplete' ;;
    filtered)
      assert_eq 'filtered no-op succeeds' "$rc" 0
      assert_eq 'filtered run leaves whole tracker alone' "$(< "$LABEL_TRACKER_LOG")" '' ;;
    updated)
      assert_eq 'changed run succeeds' "$rc" 0
      assert_eq 'changed run awaits PRs' "$(< "$LABEL_TRACKER_LOG")" in_progress ;;
    missing|failed)
      assert_eq 'incomplete run fails' "$rc" 1
      assert_eq 'incomplete run cannot complete' "$(< "$LABEL_TRACKER_LOG")" in_progress ;;
  esac
  echo "  ✓ main / $scenario"
)
main_cases=(noop updated missing failed filtered)
for scenario in "${main_cases[@]}"; do main_case "$scenario"; done

semantic_case() (
  # Exercise effective build arguments, not just matching replacement strings.
  source "${LABEL_SCRIPT%/*}/lib/dockerfile-version.sh"
  local file="$TEST_ROOT/compiled.Dockerfile"
  cat > "$file" <<'DOCKERFILE'
ARG BASE_BRANCH=release-0.25
FROM scratch
ARG BASE_BRANCH
RUN go build -ldflags "-X main.version=${BASE_BRANCH} -X github.com/submariner-io/submariner-operator/api/v1alpha1.DefaultSubmarinerVersion=v0.24.2 -X=github.com/submariner-io/submariner-operator/api/v1alpha1.DefaultLighthouseVersion=v0.24.2 -X main.gitCommitHash=preserved -X example.org/dependency.Version=v9.0.0"
LABEL version="v0.25.0"
DOCKERFILE
  set_component_version "$file" 0.25.1
  export VERSION_FLAGS_LOG="$TEST_ROOT/effective-flags"
  go() { printf '%s\n' "$@" > "$VERSION_FLAGS_LOG"; }
  export -f go
  BASE_BRANCH=devel bash -c "$(sed -n 's/^RUN //p' "$file")"
  assert_eq 'all binary/default-image versions ignore pipeline branch overrides' \
    "$(grep -oE '[vV]ersion=v0.25.1' "$VERSION_FLAGS_LOG" | wc -l)" 3
  grep -qF 'main.gitCommitHash=preserved' "$VERSION_FLAGS_LOG"
  grep -qF 'example.org/dependency.Version=v9.0.0' "$VERSION_FLAGS_LOG"
  grep -qF 'ARG BASE_BRANCH=release-0.25' "$file"
  set_component_version "$file" 0.26.0
  component_version_matches "$file" 0.26.0
  assert_eq 'literal versions support the next Y-stream setup' "$?" 0
  echo '  ✓ effective build versions'
)
semantic_case

completion_case() (
  export _AUTORELEASE_TESTING=true
  source "${LABEL_SCRIPT%/*}/autorelease.sh"
  _verify_prs_merged() { echo 'All PRs merged'; return 0; }
  local mode content rc
  gh() {
    [ "$mode" != unreadable ] || return 1
    content=$'LABEL version="v0.25.1"\nRUN go build -ldflags "-X main.version=v0.25.1"'
    [ "$mode" != stale ] || content=$'LABEL version="v0.25.1"\nRUN go build -ldflags "-X main.version=v0.24.2"'
    printf '%s\n' "$content"
  }
  for mode in correct stale unreadable; do
    rc=0; verify_versionLabels 0.25.1 TEST-1 > "$TEST_ROOT/complete-$mode" 2>/dev/null || rc=$?
    case "$mode" in correct) expected=0 ;; stale) expected=1 ;; unreadable) expected=2 ;; esac
    assert_eq "merged PR completion checks source versions: $mode" "$rc" "$expected"
  done
  local pending_evidence=$'PRs proposed:\nhttps://github.com/submariner-io/subctl/pull/123'
  _verify_prs_merged() { printf '%s\n' "$pending_evidence"; return 3; }
  mode=stale
  local actual_evidence
  rc=0; actual_evidence=$(verify_versionLabels 0.25.1 TEST-1) || rc=$?
  assert_eq 'open version PRs still wait for review' "$rc" 3
  assert_eq 'pending version PR evidence reaches the conductor' "$actual_evidence" "$pending_evidence"

  # The actual verifier must retain evidence used by the conductor's Jira path.
  GIT_ROOT="$TEST_ROOT/pending-evidence"
  git init -q "$GIT_ROOT"
  VERSION=0.25.1 TRACKER=TEST-1
  declare -A verified_steps=()
  _add_comment() { printf '%s' "$2" > "$TEST_ROOT/pending-comment"; }
  update_subtask_description() { printf '%s' "$3" > "$TEST_ROOT/pending-description"; }
  update_step() { echo 'FAIL: pending PRs must not complete' >&2; exit 1; }
  rc=0; try_auto_verify versionLabels || rc=$?
  assert_eq 'pending version verification stops the conductor' "$rc" 3
  assert_eq 'pending PRs reach the Jira comment' "$(cat "$TEST_ROOT/pending-comment")" "$pending_evidence"
  grep -qF 'https://github.com/submariner-io/subctl/pull/123' "$TEST_ROOT/pending-description"

  # shellcheck disable=SC1090  # Load the status checks without live cluster queries.
  source <(awk '/^check_component_version\(\)/,/^}/; /^check_step_5b\(\)/,/^}/' "${LABEL_SCRIPT%/*}/release-status.sh")
  VERSION=0.25.1 MAJOR_MINOR=0.25
  gh() {
    [ "$mode" != unreadable ] || return 1
    content=$'LABEL version="v0.25.1"\nRUN go build -ldflags "-X main.version=v0.25.1"'
    [ "$mode" != stale ] || content=$'LABEL version="v0.25.1"\nRUN go build -ldflags "-X main.version=v0.24.2"'
    # shellcheck disable=SC2016  # the literal Dockerfile variable reference
    case "$mode" in arg*)
      content=$'ARG SUBMARINER_VERSION=v0.25.1\nFROM builder\nARG SUBMARINER_VERSION\nRUN go build -ldflags "-X main.version=${SUBMARINER_VERSION}"\nFROM final\nARG SUBMARINER_VERSION\nLABEL version="${SUBMARINER_VERSION}"'
      [ "$mode" != arg-stale ] || content="${content/=v0.25.1/=v0.24.2}" ;;
    esac
    printf '%s' "$content" | base64
  }
  for mode in correct stale unreadable arg arg-stale; do
    check_step_5b > "$TEST_ROOT/status-$mode" 2>/dev/null
    case "$mode" in
      arg) assert_eq 'status accepts a build-argument version' "$WRONG_COUNT:$FETCH_FAILED" 0:0 ;;
      arg-stale) assert_eq 'status rejects a stale build-argument version' "$WRONG_COUNT:$FETCH_FAILED" 8:0 ;;
      correct) assert_eq 'status accepts matching component versions' "$WRONG_COUNT:$FETCH_FAILED" 0:0 ;;
      stale) assert_eq 'status rejects all seven stale Go binaries' "$WRONG_COUNT:$FETCH_FAILED" 7:0 ;;
      unreadable) assert_eq 'status reports unavailable source without a false pass' "$WRONG_COUNT:$FETCH_FAILED" 0:8 ;;
    esac
  done
)
completion_case

# Every Go version assignment must change, and nothing else. These lines match the
# real operator and submariner Dockerfiles, not just the simplest form.
real_flags_case() (
  # shellcheck source=dockerfile-version.sh
  source "$(dirname "$LABEL_SCRIPT")/lib/dockerfile-version.sh"
  file="$TEST_ROOT/real.Dockerfile"
  cat > "$file" <<'DOCKERFILE'
RUN go build -ldflags "-s -w \
    -X main.version=v0.24.2 \
    -X github.com/submariner-io/submariner-operator/api/v1alpha1.DefaultRepo=registry.redhat.io/rhacm2 \
    -X github.com/submariner-io/submariner-operator/api/v1alpha1.DefaultSubmarinerVersion=${BASE_BRANCH} \
    -X github.com/submariner-io/submariner/pkg/versions.gitCommitHash=$(git rev-parse HEAD) \
    -X github.com/submariner-io/subctl/pkg/version.Version=${BASE_BRANCH}" \
    -o /app
LABEL version="v0.25.0"
DOCKERFILE
  set_component_version "$file" 0.25.1
  assert_eq 'all version assignments updated' "$(grep -c 'ersion=v0.25.1' "$file")" 3
  assert_eq 'label updated' "$(grep -c '^LABEL version="v0.25.1"$' "$file")" 1
  grep -qF 'DefaultRepo=registry.redhat.io/rhacm2' "$file"
  grep -qF 'gitCommitHash=$(git rev-parse HEAD)' "$file"
  sed -i 's/DefaultSubmarinerVersion=v0.25.1/DefaultSubmarinerVersion=v0.24.2/' "$file"
  rc=0
  component_version_matches "$file" 0.25.1 || rc=$?
  assert_eq 'any stale assignment is a mismatch' "$rc" 1
  # nettest has no binary, so only its label is versioned.
  file="$TEST_ROOT/Dockerfile.nettest.konflux"
  printf 'LABEL version="v0.25.0"\n' > "$file"
  set_component_version "$file" 0.25.1
  assert_eq 'nettest label updated' "$(grep -c '^LABEL version="v0.25.1"$' "$file")" 1
  echo "  ✓ real ldflags"
)
real_flags_case

# One global build argument feeding the label and every compiled version (#134),
# in the shape of the real release-0.25 gateway and operator Dockerfiles.
arg_form_case() (
  # shellcheck source=dockerfile-version.sh
  source "$(dirname "$LABEL_SCRIPT")/lib/dockerfile-version.sh"
  local file="$TEST_ROOT/Dockerfile.submariner-gateway.konflux" before after rc
  cat > "$file" <<'DOCKERFILE'
ARG BASE_BRANCH=release-0.25
ARG SOURCE=/go/src/github.com/submariner-io/submariner

FROM --platform=${BUILDPLATFORM} registry.redhat.io/ubi9/go-toolset:latest AS builder
ARG SOURCE
ARG TARGETPLATFORM
RUN GOARCH=${TARGETPLATFORM##*/} go build -trimpath -ldflags "-s -w \
    -X main.version=v0.25.0 \
    -X github.com/submariner-io/submariner-operator/api/v1alpha1.DefaultSubmarinerVersion=v0.25.0 \
    -X main.gitCommitHash=preserved" -o /gateway

FROM --platform=${TARGETPLATFORM} registry.redhat.io/ubi9/ubi-minimal:latest
COPY --from=builder /gateway /usr/local/bin/
LABEL com.github.url="https://github.com/submariner-io/submariner" \
      version="v0.25.0"
DOCKERFILE
  set_component_version "$file" 0.26.0 arg
  component_version_uses_arg "$(cat "$file")"
  assert_eq 'one global version line' "$(grep -c '^ARG SUBMARINER_VERSION=v0.26.0$' "$file")" 1
  assert_eq 'global version follows the global ARGs' "$(sed -n 3p "$file")" 'ARG SUBMARINER_VERSION=v0.26.0'
  assert_eq 'each using stage declares the argument' "$(grep -cx 'ARG SUBMARINER_VERSION' "$file")" 2
  assert_eq 'no literal version remains' "$(grep -cE 'v0\.2[56]\.0' "$file")" 1
  grep -qF 'version="${SUBMARINER_VERSION}"' "$file"
  grep -qF 'main.gitCommitHash=preserved' "$file"
  component_version_matches "$file" 0.26.0
  rc=0; component_version_matches "$file" 0.26.1 || rc=$?
  assert_eq 'argument default is the checked version' "$rc" 1

  # The builder's go-toolset base sets ENV VERSION to its Go version, which would
  # beat an ARG VERSION in RUN; this argument's name is free in the builder.
  export VERSION_FLAGS_LOG="$TEST_ROOT/arg-flags"
  go() { printf '%s\n' "$@" > "$VERSION_FLAGS_LOG"; }
  export -f go
  VERSION=1.27.5 SUBMARINER_VERSION=v0.26.0 TARGETPLATFORM=linux/amd64 \
    bash -c "$(sed -n '/^RUN /,/-o \/gateway$/p' "$file" | sed 's/^RUN //')"
  assert_eq 'build argument reaches every compiled version' \
    "$(grep -oE '[vV]ersion=[^ ]*' "$VERSION_FLAGS_LOG" | sed 's/^.//' | sort | uniq -c | tr -s ' ')" ' 2 ersion=v0.26.0'

  # A later bump changes only the default, and repeating it changes nothing.
  before=$(cat "$file")
  set_component_version "$file" 0.26.1
  after=$(cat "$file")
  assert_eq 'bump changes one line' "$(diff <(echo "$before") <(echo "$after") | grep -c '^[<>]')" 2
  set_component_version "$file" 0.26.1
  assert_eq 'bump is idempotent' "$(cat "$file")" "$after"
  set_component_version "$file" 0.26.1 arg
  assert_eq 'converting again changes nothing' "$(cat "$file")" "$after"
  rc=0; component_compiled_version_stale "$after" 0.26.1 || rc=$?
  assert_eq 'current argument is not stale' "$rc" 1
  component_compiled_version_stale "$after" 0.26.2
  component_label_matches "$after" 0.26.1

  # Forms that would build with an empty or different version must not pass.
  broken() {
    local name="$1" content="$2" update_rc="$3" rc
    printf '%s\n' "$content" > "$file"
    rc=0; component_version_matches "$file" 0.26.1 2>/dev/null || rc=$?
    assert_eq "$name is a mismatch" "$rc" 1
    component_compiled_version_stale "$content" 0.26.1 2>/dev/null
    rc=0; component_label_matches "$content" 0.26.1 2>/dev/null || rc=$?
    assert_eq "$name label is a mismatch" "$rc" 1
    rc=0; set_component_version "$file" 0.26.1 2>/dev/null || rc=$?
    assert_eq "$name update result" "$rc" "$update_rc"
  }
  broken 'stage without ARG' "$(grep -vx 'ARG SUBMARINER_VERSION' <<< "$after")" 1
  broken 'stage default' "$(sed 's/^ARG SUBMARINER_VERSION$/ARG SUBMARINER_VERSION=v0.26.1/' <<< "$after")" 1
  broken 'two globals' "$(sed '1i ARG SUBMARINER_VERSION=v0.26.1' <<< "$after")" 1
  # An update repairs a default that is not a version.
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  broken 'branch default' "$(sed 's/^ARG SUBMARINER_VERSION=v0.26.1$/ARG SUBMARINER_VERSION=${BASE_BRANCH}/' <<< "$after")" 0
  # Docker reads instructions, not lines: keywords are case-insensitive, a heredoc
  # body is not an instruction, and backslash continues an instruction.
  broken 'lowercase stage without ARG' \
    "$(sed '/^FROM --platform=${TARGETPLATFORM}/,$ { /^ARG SUBMARINER_VERSION$/d; s/^FROM /from / }' <<< "$after")" 1
  broken 'declaration in a heredoc body' \
    "$(sed '0,/^ARG SUBMARINER_VERSION$/ { /^ARG SUBMARINER_VERSION$/ { s/^/RUN <<EOF\n/; s/$/\nEOF/ } }' <<< "$after")" 1
  broken 'global continued from another ARG' \
    "$(sed -e '/^ARG SUBMARINER_VERSION=v0.26.1$/d' \
           -e 's|^ARG SOURCE=/go/src/github.com/submariner-io/submariner$|& \\\n    SUBMARINER_VERSION=v0.26.1|' <<< "$after")" 1
  component_version_uses_arg "$(cat "$file")"
  # The shell, not Docker, expands RUN: single quotes or a backslash keep the reference literal.
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  broken 'single-quoted reference' "$(sed 's/-ldflags "\(.*\)$/-ldflags '\''\1/; s/=preserved" -o/=preserved'\'' -o/' <<< "$after")" 1
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  broken 'escaped reference' "$(sed 's/main.version=\${SUBMARINER_VERSION}/main.version=\\${SUBMARINER_VERSION}/' <<< "$after")" 1
  # Only the literal form keeps the older branches' ${BASE_BRANCH} exception.
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  component_compiled_version_stale "$(sed 's/main.version=\${SUBMARINER_VERSION}/main.version=${BASE_BRANCH}/' <<< "$after")" 0.26.1
  # Forms Docker accepts pass: a continued stage declaration with a comment line
  # inside, a heredoc whose body starts with FROM, and a quote inside double quotes.
  cat > "$file" <<'DOCKERFILE'
ARG SUBMARINER_VERSION=v0.26.1
from go-toolset AS builder
arg SOURCE \
    # declared with SOURCE
    SUBMARINER_VERSION
RUN cat > /notes <<-EOF
	FROM here on, the build is hermetic
	EOF
RUN go build -ldflags "-s -w -X main.version=${SUBMARINER_VERSION} \
    -X 'main.gitCommitHash=it'\''s preserved'"
FROM ubi-minimal
ARG SUBMARINER_VERSION
LABEL version="${SUBMARINER_VERSION}"
DOCKERFILE
  component_version_matches "$file" 0.26.1
  before=$(cat "$file")
  set_component_version "$file" 0.26.2
  assert_eq 'accepted form bump changes one line' "$(diff <(echo "$before") "$file" | grep -c '^[<>]')" 2
  printf '%s\n' "$after" > "$file"

  # nettest: only its label takes the argument.
  file="$TEST_ROOT/Dockerfile.nettest.konflux"
  printf 'FROM ubi-minimal\nLABEL version="v0.25.0"\n' > "$file"
  set_component_version "$file" 0.26.0 arg
  assert_eq 'nettest label form' "$(cat "$file")" \
    $'ARG SUBMARINER_VERSION=v0.26.0\nFROM ubi-minimal\nARG SUBMARINER_VERSION\nLABEL version="${SUBMARINER_VERSION}"'

  # A Tekton build argument of the same name would replace the default.
  mkdir -p "$TEST_ROOT/arg-repo/.tekton"
  printf 'BASE_BRANCH=release-0.26\n' > "$TEST_ROOT/arg-repo/.tekton/konflux.args"
  rc=0; component_version_arg_overridden "$TEST_ROOT/arg-repo" 2>/dev/null || rc=$?
  assert_eq 'branch argument alone is no override' "$rc" 1
  printf 'SUBMARINER_VERSION=v0.0.0\n' >> "$TEST_ROOT/arg-repo/.tekton/konflux.args"
  component_version_arg_overridden "$TEST_ROOT/arg-repo" 2>/dev/null
  # A pipeline's build-args-file can live outside .tekton.
  printf 'BASE_BRANCH=release-0.26\n' > "$TEST_ROOT/arg-repo/.tekton/konflux.args"
  mkdir -p "$TEST_ROOT/arg-repo/build"
  printf 'SUBMARINER_VERSION=v0.0.0\n' > "$TEST_ROOT/arg-repo/build/version.args"
  printf 'spec:\n  params:\n  - name: dockerfile\n    value: package/Dockerfile.subctl.konflux\n  - name: build-args-file\n    value: build/version.args\n' \
    > "$TEST_ROOT/arg-repo/.tekton/subctl-0-26-push.yaml"
  component_version_arg_overridden "$TEST_ROOT/arg-repo" 2> "$TEST_ROOT/arg-override"
  grep -qF 'build/version.args' "$TEST_ROOT/arg-override"
  echo "  ✓ build-argument version"
)
arg_form_case

# Status must flag a stale literal without crying wolf on branches that haven't
# moved to literal versions yet, including ones that already shipped.
stale_case() (
  name="$1" want="$2" flags="$3"
  # shellcheck source=dockerfile-version.sh
  source "$(dirname "$LABEL_SCRIPT")/lib/dockerfile-version.sh"
  rc=0
  component_compiled_version_stale "RUN go build -ldflags \"$flags\"" 0.25.0 || rc=$?
  assert_eq "$name" "$rc" "$want"
  echo "  ✓ $name"
)
stale_case 'old literal is stale' 0 '-X main.version=v0.24.2'
stale_case 'one old literal among several is stale' 0 '-X main.version=v0.25.0 -X github.com/submariner-io/x/pkg/versions.version=v0.24.2'
stale_case 'current literal is not stale' 1 '-X main.version=v0.25.0'
# shellcheck disable=SC2016  # the literal Dockerfile variable reference
stale_case 'branch version is not stale' 1 '-X main.version=${BASE_BRANCH}'
stale_case 'no version flags is not stale' 1 '-X main.gitCommitHash=abc'

# A correct image label over a stale compiled version must fail: that is how
# v0.25.0 images came to report v0.24.2. The snapshot check reads each component's
# built revision, so a fixed branch head can't hide an image built before the fix.
version_check_case() (
  name="$1" want="$2" flags="$3" check="$4"
  other_component="${5:-}" comparison_status="${6:-}" changed_files="${7:-[]}"
  unreadable_component="${8:-}" unreadable_revision="${9-unreadable}"
  # shellcheck source=dockerfile-version.sh
  source "$(dirname "$LABEL_SCRIPT")/lib/dockerfile-version.sh"
  gh() {
    [ "$flags" != unreadable ] || return 1
    case "$*" in
      *commits/v0.25.0*)
        [ "$comparison_status" != missing-tag ] || return 1
        echo good ;;
      *compare/good...) touch "$TEST_ROOT/empty-revision-compare"; return 1 ;;
      *compare/good...unreadable) return 1 ;;
      *compare/good...other|*compare/good...unreadable-dockerfile)
        [ "$comparison_status" != unavailable ] || return 1
        jq -cn --arg status "$comparison_status" '{status: $status}' ;;
      *compare/other...good)
        printf '{"files":%s}\n' "$changed_files" ;;
      *contents/.tekton/submariner-gateway-0-25-push.yaml\?ref=good)
        cat <<'YAML'
metadata:
  annotations:
    pipelinesascode.tekton.dev/on-cel-expression: >-
      event == "push" && target_branch == "release-0.25" &&
      ("pkg/gateway/***".pathChanged() || "go.mod".pathChanged())
YAML
        ;;
      *contents/.tekton/submariner-operator-0-25-push.yaml\?ref=good)
        printf 'metadata:\n  annotations:\n    pipelinesascode.tekton.dev/on-cel-expression: event == "push" && (%s)\n' "${operator_filter:-\"${operator_path:-pkg/***}\".pathChanged()}" ;;
      *contents/.tekton/nettest-0-25-push.yaml\?ref=good)
        printf 'metadata:\n  annotations:\n    pipelinesascode.tekton.dev/on-cel-expression: event == "push"\n' ;;
      *contents/package/Dockerfile.*\?ref=unreadable-dockerfile) return 1 ;;
      *ref=stale-*) printf 'RUN go build -ldflags "-X main.version=v0.24.2"\nLABEL version="v0.25.0"\n' ;;
      *contents/package/Dockerfile.*) if [ "$flags" = LABEL-ONLY ]; then
           printf 'RUN go build -ldflags "-X main.version=v0.25.0"\nLABEL version="v0.24.2"\n'
         elif [[ "$flags" == ARG=* ]]; then
           # ARG=<default>[,undeclared]: the build-argument form, optionally with
           # the builder stage missing its declaration.
           local default="${flags#ARG=}" builder_arg='ARG SUBMARINER_VERSION'
           [[ "$default" != *,undeclared ]] || builder_arg='# none'
           default="${default%,undeclared}"
           # shellcheck disable=SC2016  # the literal Dockerfile variable reference
           printf 'ARG SUBMARINER_VERSION=%s\nFROM builder\n%s\nRUN go build -ldflags "-X main.version=${SUBMARINER_VERSION}"\nFROM final\nARG SUBMARINER_VERSION\nLABEL version="${SUBMARINER_VERSION}"\n' \
             "$default" "$builder_arg"
         else
           printf 'RUN go build -ldflags "%s"\nLABEL version="v0.25.0"\n' "$flags"
         fi ;;
      *) return 1 ;;
    esac
  }
  snapshot() {
    local revision="$1" repo file component source_revision
    for repo in $COMPONENT_VERSION_REPOS; do
      for file in ${COMPONENT_DOCKERFILES[$repo]}; do
        component="${file##*Dockerfile.}"
        component="${component%.konflux}-0-25"
        source_revision="$revision"
        [ "$component" != "$other_component" ] || source_revision=other
        [ "$component" != "$unreadable_component" ] || source_revision="$unreadable_revision"
        jq -n --arg name "$component" --arg revision "$source_revision" \
          '{name: $name, source: {git: {revision: $revision}}}'
      done
    done | jq -s '{spec: {components: .}}'
  }
  rc=0
  case "$check" in
    release)
      stale=$(stale_release_component_repos 0.25.0 2>/dev/null) || rc=$?
      [ "$rc" -ne 0 ] || [ -z "$stale" ] || rc=1 ;;
    stale-repos)
      # 0.25's pattern: only repos compiling a version were wrong, so shipyard
      # needs no PR.
      stale=$(stale_release_component_repos 0.25.0 2>/dev/null | tr '\n' ' ')
      [ "$stale" = 'submariner-operator submariner lighthouse subctl ' ] || rc=1 ;;
    snapshot) verify_snapshot_component_versions 0.25.0 "$(snapshot good)" 2>/dev/null || rc=$? ;;
    pre-tag) verify_snapshot_component_versions 0.25.0 "$(snapshot good)" false 2>/dev/null || rc=$? ;;
    prefix-build) verify_snapshot_component_versions 0.25.0 "$(snapshot stale-before-fix)" 2>/dev/null || rc=$? ;;
    missing) verify_snapshot_component_versions 0.25.0 '{"spec":{"components":[]}}' 2>/dev/null || rc=$? ;;
  esac
  assert_eq "$name" "$rc" "$want"
  if [ -e "$TEST_ROOT/empty-revision-compare" ]; then
    echo "FAIL: compared a missing source revision" >&2
    exit 1
  fi
  echo "  ✓ $name"
)
version_check_case 'matching versions pass' 0 '-X main.version=v0.25.0' release
version_check_case 'stale compiled version fails' 1 '-X main.version=v0.24.2' release
version_check_case 'only repos with stale versions are listed' 0 '-X main.version=v0.24.2' stale-repos
version_check_case 'older branch version passes' 0 '-X main.version=${BASE_BRANCH}' release
version_check_case 'unreadable Dockerfile is reported' 2 unreadable release
version_check_case 'wrong label fails' 1 'LABEL-ONLY' release
version_check_case 'snapshot revisions at the tag pass' 0 '-X main.version=v0.25.0' snapshot
version_check_case 'image built before the fix fails' 1 '-X main.version=v0.25.0' prefix-build
version_check_case 'snapshot without revisions cannot pass' 2 '-X main.version=v0.25.0' missing
version_check_case 'build-argument default at the release passes' 0 'ARG=v0.25.0' release
version_check_case 'stale build-argument default fails' 1 'ARG=v0.24.2' release
version_check_case 'build argument missing from a stage fails' 1 'ARG=v0.25.0,undeclared' release
version_check_case 'build-argument snapshot passes' 0 'ARG=v0.25.0' snapshot
version_check_case 'stale build-argument snapshot fails' 1 'ARG=v0.24.2' snapshot

flags='-X main.version=v0.25.0'
gateway=submariner-gateway-0-25 operator=submariner-operator-0-25
version_check_case 'gateway missing a tagged build input fails' 1 "$flags" snapshot "$gateway" behind \
  '[{"filename":"pkg/gateway/tunnel.go"}]'
version_check_case 'operator behind only by bundle changes passes' 0 "$flags" snapshot "$operator" behind \
  '[{"filename":"bundle/manifests/submariner.clusterserviceversion.yaml"}]'
for operator_path in 'pkg/*.go' 'pkg/file?.go' 'pkg/[ab].go' 'pkg/{a,b}.go' 'pkg/*/nested/***'; do
  version_check_case "unsupported filter $operator_path is unverified" 2 "$flags" snapshot "$operator" behind \
    '[{"filename":"pkg/a.go"}]'
done
unset operator_path
operator_filter="\"go.mod\".pathChanged() || 'cmd/***'.pathChanged()"
version_check_case 'partially parsed filter is unverified' 2 "$flags" snapshot "$operator" behind \
  '[{"filename":"cmd/main.go"}]'
version_check_case 'known path in a partially parsed filter still fails' 1 "$flags" snapshot "$operator" behind \
  '[{"filename":"go.mod"}]'
operator_filter='"go.mod".pathChanged() || "cmd/*.go".pathChanged()'
version_check_case 'known path alongside an unsupported glob still fails' 1 "$flags" snapshot "$operator" behind \
  '[{"filename":"go.mod"}]'
operator_filter="'cmd/***'.pathChanged()"
version_check_case 'wholly unparsed filter is unverified' 2 "$flags" snapshot "$operator" behind \
  '[{"filename":"README.md"}]'
unset operator_filter
version_check_case 'snapshot revision ahead of the tag passes' 0 "$flags" snapshot "$gateway" ahead
version_check_case 'snapshot revision diverged from the tag fails' 1 "$flags" snapshot "$operator" diverged \
  '[{"filename":"bundle/manifests/submariner.clusterserviceversion.yaml"}]'
version_check_case 'divergence fails even with unreadable changed files' 1 "$flags" snapshot "$operator" diverged null
version_check_case 'unavailable compare is unreadable' 2 "$flags" snapshot "$gateway" unavailable
version_check_case 'stale gateway fails after an unreadable operator compare' 1 "$flags" snapshot "$gateway" behind \
  '[{"filename":"pkg/gateway/tunnel.go"}]' "$operator"
version_check_case 'stale gateway fails after a missing operator revision' 1 "$flags" snapshot "$gateway" behind \
  '[{"filename":"pkg/gateway/tunnel.go"}]' "$operator" ""
version_check_case 'stale gateway fails after an unreadable operator Dockerfile' 1 "$flags" snapshot "$gateway" behind \
  '[{"filename":"pkg/gateway/tunnel.go"}]' "$operator" unreadable-dockerfile
version_check_case 'unreadable snapshot Dockerfile is reported' 2 "$flags" snapshot "" "" '[]' "$operator" unreadable-dockerfile
version_check_case 'diverged revision fails despite its unreadable Dockerfile' 1 "$flags" snapshot "" diverged \
  '[]' "$operator" unreadable-dockerfile
version_check_case 'missing compare files are unreadable' 2 "$flags" snapshot "$gateway" behind null
version_check_case 'missing tag is unreadable' 2 "$flags" snapshot "" missing-tag
version_check_case 'pre-tag candidate checks labels without the tag' 0 "$flags" pre-tag "" missing-tag
version_check_case 'pre-tag candidate rejects mismatched labels' 1 LABEL-ONLY pre-tag "" missing-tag
version_check_case 'renamed build input still makes the image stale' 1 "$flags" snapshot "$gateway" behind \
  '[{"filename":"tools/go.mod","previous_filename":"go.mod"}]'
version_check_case 'any change makes an unfiltered image stale' 1 "$flags" snapshot nettest-0-25 behind \
  '[{"filename":"README.md"}]'
changed_files=$(jq -cn '[range(299) | {filename: "bundle/manifest-\(.)"}]')
version_check_case '299 non-matching files are enough to pass' 0 "$flags" snapshot "$operator" behind "$changed_files"
changed_files=$(jq -c '. + [{filename: "bundle/manifest-299"}]' <<< "$changed_files")
version_check_case '300 non-matching files are unreadable' 2 "$flags" snapshot "$operator" behind "$changed_files"
changed_files=$(jq -c '.[299].filename = "pkg/gateway/tunnel.go"' <<< "$changed_files")
version_check_case 'matching change at the file cap still fails' 1 "$flags" snapshot "$gateway" behind "$changed_files"
echo "All tests passed"
