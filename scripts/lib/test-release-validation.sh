#!/usr/bin/env bash
# Tests for how releases validate their YAML: the create-*-release(s) scripts and
# `make apply` check the release file (not the repository), and show why it failed.
# Run: ./scripts/lib/test-release-validation.sh
#
# Runs the real Makefile and local validators in a scratch copy of the repo. The
# cluster-backed validators and oc are stubbed; npx, shellcheck and gitlint are
# made to fail, as on a machine that lacks them.
set -euo pipefail
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/platform.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
_git_local_vars=$(git rev-parse --local-env-vars)
for _v in $_git_local_vars; do unset "$_v"; done
unset MAKEFLAGS MFLAGS MAKELEVEL FILE
# The pre-commit hook runs this inside a real release: take none of that run's
# settings, or the operator's yamllint and git configuration, and add nothing to its files.
unset AUTORELEASE_PUSH_LOG BUNDLE_CACHE_DIR ALLOW_EMPTY_RELEASE_NOTES ALLOW_PRE_TAG_CANDIDATE \
  ALLOW_UNVERIFIED_COMPONENT_VERSIONS ALLOW_UNVERIFIED_BUNDLE_VERSION GIT_TEMPLATE_DIR YAMLLINT_CONFIG_FILE
export XDG_CONFIG_HOME=/dev/null

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/repo"
BIN="$TMP/bin"
SPY="$TMP/spy"
ARGS="$TMP/args"
mkdir -p "$ROOT/releases" "$BIN"
cp -R "$REPO_ROOT/Makefile" "$REPO_ROOT/scripts" "$ROOT/"
# Else yamllint takes a .yamllint from above the temp directory.
echo 'extends: default' >"$ROOT/.yamllint"

for tool in npx shellcheck gitlint; do
  printf '#!/bin/sh\necho "%s: not installed" >&2\nexit 127\n' "$tool" > "$BIN/$tool"
done
printf '#!/bin/sh\necho "oc $*" >> "%s"\n' "$SPY" > "$BIN/oc"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

for check in release-references bundle-images cve-fixes; do
  printf '#!/bin/sh\necho %s >> "%s"\necho "$#:$1" >> "%s"\n[ ! -e "%s" ] || { echo "%s says no"; exit 1; }\n' \
    "$check" "$SPY" "$ARGS" "$TMP/fail-$check" "$check" > "$ROOT/scripts/validate-$check.sh"
done

GOOD="$ROOT/releases/good.yaml"
BAD="$ROOT/releases/bad.yaml"
cat > "$GOOD" <<'EOF'
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-16-0-99-0-stage-20260101-01
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'tester'
spec:
  releasePlan: submariner-fbc-release-plan-stage-4-16
  snapshot: submariner-fbc-4-16-20260101-000000-000
EOF
grep -v '^  snapshot:' "$GOOD" > "$BAD"
# A component release whose only fault is one the data validator catches.
BAD_CVE="$ROOT/releases/bad-cve.yaml"
{
  sed 's/fbc-/component-/; s/-fbc//; s/-4-16//' "$GOOD"
  cat <<'EOF'
  data:
    releaseNotes:
      type: RHSA
      cves:
        - key: CVE-nope
          component: gateway-0-99
EOF
} > "$BAD_CVE"

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}
assert_contains() {
  if grep -qF -- "$3" <<< "$2"; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (missing: '$3')"; FAIL=$((FAIL + 1)); fi
}

# Run one script's validation function against the scratch repo.
# Args: script, function, stage|prod, file
validate() {
  : > "$SPY"
  OUT=$(bash -c '
    source "$1"
    GIT_ROOT="$2" RELEASE_TYPE="$4" YAML_FILE="$5"
    CREATED_FILES=("$5")
    "$3"
  ' _ "$REPO_ROOT/scripts/$1" "$ROOT" "$2" "$3" "$4" 2>&1) && RC=0 || RC=$?
  RAN=$(tr '\n' ' ' < "$SPY")
}
REMOTE='release-references bundle-images cve-fixes '

for spec in create-fbc-releases.sh:validate_yamls create-component-release.sh:validate_yaml; do
  script=${spec%:*} fn=${spec#*:}
  echo "=== $script validation ==="

  validate "$script" "$fn" stage "$GOOD"
  assert_eq "stage passes without npx, shellcheck or gitlint" "$RC" 0
  assert_eq "stage runs the cluster-backed checks" "$RAN" "$REMOTE"

  validate "$script" "$fn" prod "$GOOD"
  assert_eq "prod passes without npx, shellcheck or gitlint" "$RC" 0
  assert_eq "prod stays local" "$RAN" ""

  validate "$script" "$fn" prod "$BAD"
  assert_eq "invalid YAML fails" "$RC" 1
  assert_contains "invalid YAML says why" "$OUT" "spec.snapshot is missing"

  : > "$TMP/fail-bundle-images"
  validate "$script" "$fn" stage "$GOOD"
  assert_eq "failed cluster check fails" "$RC" 1
  assert_contains "failed cluster check says why" "$OUT" "bundle-images says no"
  rm -f "$TMP/fail-bundle-images"

  validate "$script" "$fn" prod "$BAD_CVE"
  assert_eq "bad CVE ID fails" "$RC" 1
  assert_contains "bad CVE ID says why" "$OUT" "Invalid CVE format"
  assert_contains "failure says how to re-run" "$OUT" \
    "Re-run with: make -C $(printf %q "$ROOT") validate-file FILE=$(printf %q "$BAD_CVE")"
done

echo "=== stage YAML read for prod ==="
for spec in create-fbc-releases.sh:releases/fbc/4-16/stage/submariner-fbc-4-16-0-99-0-stage-20260101-01.yaml \
  create-component-release.sh:releases/0.99/stage/submariner-0-99-0-stage-20260101-01.yaml; do
  script=${spec%:*} stage_yaml="$ROOT/${spec#*:}"
  mkdir -p "${stage_yaml%/*}"
  { cat "$GOOD"; echo "  snapshot: submariner-fbc-4-16-other"; } > "$stage_yaml"
  OUT=$(bash -c '
    source "$1"
    GIT_ROOT="$2" RELEASE_TYPE=prod VERSION=0.99.0 OCP_FILTER=""
    verify_release
  ' _ "$REPO_ROOT/scripts/$script" "$ROOT" 2>&1) && RC=0 || RC=$?
  assert_eq "$script: duplicate key in stage YAML fails" "$RC" 1
  assert_contains "$script: says why" "$OUT" "duplication of key"
done
rm -r "$ROOT/releases/fbc" "$ROOT/releases/0.99"

echo "=== make apply ==="
: > "$SPY"
OUT=$(make -C "$ROOT" apply FILE="$GOOD" 2>&1) && RC=0 || RC=$?
assert_eq "apply works without npx, shellcheck or gitlint" "$RC" 0
assert_contains "apply runs the cluster-backed checks first" "$(tr '\n' ' ' < "$SPY")" \
  "${REMOTE}oc apply -n submariner-tenant -f $GOOD"

for case in bad-yaml bad-cve bundle-images; do
  : > "$SPY"
  file=$GOOD
  case "$case" in
    bad-yaml) file=$BAD ;;
    bad-cve) file=$BAD_CVE ;;
    *) : > "$TMP/fail-$case" ;;
  esac
  OUT=$(make -C "$ROOT" apply FILE="$file" 2>&1) && RC=0 || RC=$?
  rm -f "$TMP/fail-$case"
  assert_eq "$case: apply fails" "$([ "$RC" -ne 0 ] && echo failed || echo passed)" failed
  assert_eq "$case: nothing applied" "$(grep -c '^oc apply' "$SPY" || true)" 0
done

# The checks must read the very file that is applied, not a prefix of its name.
cp "$GOOD" "$ROOT/releases/twin.yaml"
cp "$BAD" "$ROOT/releases/twin.yaml draft.yaml"
: > "$SPY"
OUT=$(make -C "$ROOT" apply FILE="$ROOT/releases/twin.yaml draft.yaml" 2>&1) && RC=0 || RC=$?
assert_eq "name with a space: invalid file is not applied" "$(grep -c '^oc apply' "$SPY" || true)" 0
cp "$GOOD" "$ROOT/releases/twin.yaml draft.yaml"
: > "$ARGS"
OUT=$(make -C "$ROOT" apply FILE="$ROOT/releases/twin.yaml draft.yaml" 2>&1) && RC=0 || RC=$?
assert_eq "name with a space: valid file passes" "$RC" 0
assert_eq "each cluster check gets that one file" "$(sort -u "$ARGS")" "1:$ROOT/releases/twin.yaml draft.yaml"
rm "$ROOT/releases/twin.yaml" "$ROOT/releases/twin.yaml draft.yaml"

echo "=== unrelated files ==="
printf 'broken: [\n' > "$ROOT/releases/unrelated.yaml"
: > "$SPY"
OUT=$(make -C "$ROOT" apply FILE="$GOOD" 2>&1) && RC=0 || RC=$?
assert_eq "unrelated broken YAML does not block a release" "$RC" 0
printf 'broken: [\n' > "$TMP/syntax.yaml"
OUT=$(make -C "$ROOT" validate-file FILE="$TMP/syntax.yaml" 2>&1) && RC=0 || RC=$?
assert_contains "the release file itself is linted" "$OUT" "syntax error"
rm "$ROOT/releases/unrelated.yaml"

: > "$SPY"
OUT=$(make -C "$ROOT" apply 2>&1) && RC=0 || RC=$?
assert_contains "apply without FILE asks for it" "$OUT" "FILE parameter required"
assert_eq "apply without FILE applies nothing" "$(grep -c '^oc apply' "$SPY" || true)" 0

echo "=== release notes commit ==="
NOTES="$TMP/notes"
git init -q "$NOTES"
git -C "$NOTES" config user.name Test
git -C "$NOTES" config user.email test@example.com
printf 'a: 1\n' > "$NOTES/stage.yaml"
printf 'a: 1\n' > "$NOTES/other.yaml"
git -C "$NOTES" add .
git -C "$NOTES" commit -qm base
commit_notes() {
  OUT=$(cd "$NOTES" && bash -c 'source "$1"; commit_release_notes stage.yaml "notes" applied' \
    _ "$REPO_ROOT/scripts/lib/release-notes-common.sh" 2>&1) && RC=0 || RC=$?
}
printf 'a: 2\n' > "$NOTES/other.yaml"
git -C "$NOTES" add other.yaml
commit_notes
assert_eq "nothing to add: no commit despite other staged files" \
  "$RC:$(git -C "$NOTES" rev-list --count HEAD)" "0:1"
printf 'a: 2\n' > "$NOTES/stage.yaml"
commit_notes
assert_eq "only the validated file is committed" \
  "$RC:$(git -C "$NOTES" show --name-only --format= HEAD)" "0:stage.yaml"
assert_eq "another staged file stays staged" "$(git -C "$NOTES" diff --cached --name-only)" "other.yaml"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
