#!/usr/bin/env bash
# Tests for the branch guard of the scripts that commit release data here
# (create-component-release.sh, create-fbc-releases.sh, add-release-notes.sh).
# Release commits may be made on main or on a working branch cut from current
# upstream main that carries only release data; never on a stale or tooling branch.
# Run: ./scripts/lib/test-release-branch.sh
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
while IFS= read -r git_env; do unset "$git_env"; done < <(git rev-parse --local-env-vars)
for git_env in $(env | sed -n 's/^\(GIT_\(AUTHOR\|COMMITTER\)_[A-Z]*\)=.*/\1/p'); do unset "$git_env"; done

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
assert_contains() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (missing: '$3' in: '$2')"; FAIL=$((FAIL + 1)); fi
}

tgit() { git -c user.name='Branch Test' -c user.email=test@example.invalid \
  -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }

# Upstream lives at a path naming the canonical repository, so the guard picks
# it as upstream even when the clone's origin is the operator's fork.
UPSTREAM="$TEST_ROOT/github.com/stolostron/submariner-release-management.git"
FORK="$TEST_ROOT/github.com/someone/submariner-release-management.git"
SEED="$TEST_ROOT/seed"
mkdir -p "$SEED/scripts" "$SEED/releases/0.99/stage"
tgit init -q -b main "$SEED"
for helper in verify-component-release.sh generate-component-release.sh \
  verify-fbc-release.sh generate-fbc-release.sh; do
  printf '#!/bin/sh\n' > "$SEED/scripts/$helper"
  chmod +x "$SEED/scripts/$helper"
done
printf 'spec: {}\n' > "$SEED/releases/0.99/stage/submariner-0-99-0-stage-1.yaml"
tgit -C "$SEED" add -A
tgit -C "$SEED" commit -qm base
tgit clone -q --bare "$SEED" "$UPSTREAM"
tgit clone -q --bare "$SEED" "$FORK"

# Clone with the fork as origin and canonical upstream as "upstream".
new_clone() {  # <dir>
  tgit clone -q "$FORK" "$1"
  tgit -C "$1" remote add upstream "$UPSTREAM"
  tgit -C "$1" fetch -q upstream
}

advance_upstream() {  # <file> — land an unrelated commit on upstream main
  local work="$TEST_ROOT/advance-$RANDOM"
  tgit clone -q "$UPSTREAM" "$work"
  printf 'x\n' > "$work/$1"
  tgit -C "$work" add -A
  tgit -C "$work" commit -qm "advance $1"
  tgit -C "$work" push -q origin main
}

# shellcheck source=git-utils.sh
source "$SCRIPT_DIR/git-utils.sh"

GUARD_RC=0 GUARD_OUT=""
guard() {  # <repo>
  GUARD_RC=0
  GUARD_OUT=$(require_release_branch "$1" 2>&1) || GUARD_RC=$?
}

echo "=== require_release_branch ==="

R="$TEST_ROOT/r1"; new_clone "$R"
guard "$R"
assert_eq "main is accepted" "$GUARD_RC" 0

tgit -C "$R" switch -q -c create-prod-release-0.99.0 upstream/main
guard "$R"
assert_eq "working branch cut from upstream main is accepted" "$GUARD_RC" 0

mkdir -p "$R/releases/0.99/prod"
printf 'spec: {}\n' > "$R/releases/0.99/prod/submariner-0-99-0-prod-1.yaml"
tgit -C "$R" add -A; tgit -C "$R" commit -qm 'Add prod release'
guard "$R"
assert_eq "working branch with earlier release commits is accepted" "$GUARD_RC" 0

advance_upstream unrelated.txt
guard "$R"
assert_eq "branch behind upstream main is refused" "$GUARD_RC" 1
assert_contains "behind: says why" "$GUARD_OUT" "does not contain the latest upstream/main"
assert_contains "behind: shows the fix" "$GUARD_OUT" "git rebase upstream/main"
assert_eq "behind: guard fetched upstream" \
  "$(tgit -C "$R" rev-parse upstream/main)" "$(tgit --git-dir="$UPSTREAM" rev-parse main)"

tgit -C "$R" rebase -q upstream/main
guard "$R"
assert_eq "rebased working branch is accepted" "$GUARD_RC" 0

tgit -C "$R" switch -q -c tooling-fix upstream/main
printf 'echo fix\n' > "$R/scripts/verify-component-release.sh"
tgit -C "$R" commit -qam 'Fix tooling'
guard "$R"
assert_eq "tooling branch is refused" "$GUARD_RC" 1
assert_contains "tooling: names the file" "$GUARD_OUT" "scripts/verify-component-release.sh"
assert_contains "tooling: shows the fix" "$GUARD_OUT" "git switch -c"

tgit -C "$R" switch -q --detach upstream/main
guard "$R"
assert_eq "detached HEAD is refused" "$GUARD_RC" 1

# Without an upstream remote the guard falls back to origin.
R2="$TEST_ROOT/r2"; tgit clone -q "$UPSTREAM" "$R2"
tgit -C "$R2" switch -q -c create-stage-release-0.99.0
guard "$R2"
assert_eq "origin fallback: current branch accepted" "$GUARD_RC" 0
advance_upstream other.txt
guard "$R2"
assert_eq "origin fallback: stale branch refused" "$GUARD_RC" 1
assert_contains "origin fallback: names origin/main" "$GUARD_OUT" "origin/main"

# Offline: a failed fetch falls back to the cached ref, with a warning.
R3="$TEST_ROOT/r3"; new_clone "$R3"
tgit -C "$R3" switch -q -c create-stage-release-0.99.0 upstream/main
tgit -C "$R3" remote set-url upstream "$TEST_ROOT/offline/github.com/stolostron/submariner-release-management.git"
guard "$R3"
assert_eq "offline: cached upstream ref still checked" "$GUARD_RC" 0
assert_contains "offline: warns about the fetch" "$GUARD_OUT" "Could not fetch"

# A git error (not "not an ancestor") fails closed with its own message.
R5="$TEST_ROOT/r5"; new_clone "$R5"
tgit -C "$R5" switch -q -c create-stage-release-0.99.0 upstream/main
GUARD_RC=0
GUARD_OUT=$(
  git() {  # simulate missing/shallow history: merge-base errors with 128
    case " $* " in *" merge-base "*) return 128 ;; esac
    command git "$@"
  }
  require_release_branch "$R5" 2>&1
) || GUARD_RC=$?
assert_eq "git error: refused" "$GUARD_RC" 1
assert_contains "git error: says it cannot verify" "$GUARD_OUT" "Cannot verify"
case "$GUARD_OUT" in *"does not contain the latest"*) bad=yes ;; *) bad=no ;; esac
assert_eq "git error: not reported as stale" "$bad" no

# Fetch refspec narrowed to another branch must not leave upstream/main stale.
R6="$TEST_ROOT/r6"; new_clone "$R6"
tgit -C "$R6" switch -q -c create-stage-release-0.99.0 upstream/main
tgit -C "$R6" config remote.upstream.fetch '+refs/heads/other:refs/remotes/upstream/other'
advance_upstream narrowed.txt
guard "$R6"
assert_eq "narrow refspec: stale branch still refused" "$GUARD_RC" 1

echo ""
echo "=== release_upstream_remote ==="

R7="$TEST_ROOT/r7"; new_clone "$R7"
tgit -C "$R7" remote add aa "https://github.com/me/y"
tgit -C "$R7" remote set-url --push aa "git@github.com:stolostron/submariner-release-management.git"
assert_eq "push-only stolostron URL is not upstream" "$(release_upstream_remote "$R7")" upstream
R8="$TEST_ROOT/r8"; tgit clone -q "$FORK" "$R8"
for url in https://github.com/stolostron/submariner-release-management \
  https://github.com/stolostron/submariner-release-management/ \
  ssh://git@github.com/stolostron/submariner-release-management.git \
  git@github.com:stolostron/submariner-release-management.git; do
  tgit -C "$R8" remote remove canon 2>/dev/null || true
  tgit -C "$R8" remote add canon "$url"
  assert_eq "recognises $url" "$(release_upstream_remote "$R8")" canon
done

echo ""
echo "=== release scripts use the guard ==="

parse_in() {  # <script> <repo> <args...> — run the script's real parse_arguments
  local script="$1" repo="$2"; shift 2
  PARSE_RC=0
  PARSE_OUT=$(
    # shellcheck disable=SC1090
    source "$SCRIPT_DIR/../$script"
    # shellcheck disable=SC2034  # read by the sourced parse_arguments
    GIT_ROOT="$repo"
    parse_arguments "$@" 2>&1
  ) || PARSE_RC=$?
}

R4="$TEST_ROOT/r4"; new_clone "$R4"
tgit -C "$R4" switch -q -c create-prod-release-0.99.0 upstream/main
for script in create-component-release.sh create-fbc-releases.sh; do
  parse_in "$script" "$R4" 0.99.0 prod
  assert_eq "$script: working branch from current main accepted" "$PARSE_RC" 0
done
advance_upstream third.txt
for script in create-component-release.sh create-fbc-releases.sh; do
  parse_in "$script" "$R4" 0.99.0 prod
  assert_eq "$script: stale working branch refused" "$PARSE_RC" 1
  assert_contains "$script: stale reason shown" "$PARSE_OUT" "does not contain the latest upstream/main"
done
assert_eq "add-release-notes.sh uses the shared guard" \
  "$(grep -c '^require_release_branch ' "$SCRIPT_DIR/../add-release-notes.sh")" 1

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
