#!/usr/bin/env bash
# Tests for lib/platform.sh, which gives scripts Homebrew bash and GNU tools on macOS.
# Run: ./scripts/lib/test-platform.sh
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(dirname "$LIB_DIR")"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0 FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1))
  else echo "  ✗ $1 (got: '$2', want: '$3')"; FAIL=$((FAIL + 1)); fi
}

# Source the library as if on the given system. Args: OSTYPE, PATH, brew prefix.
# Prints the resulting PATH.
load() {
  HOMEBREW_PREFIX="$3" "$BASH" -c 'OSTYPE=$1; PATH=$2; source "$3" || exit; echo "$PATH"' \
    _ "$1" "$2" "$LIB_DIR/platform.sh" 2>&1
}

BREW="$TMP/brew"
for pkg in coreutils findutils gnu-sed grep; do
  mkdir -p "$BREW/opt/$pkg/libexec/gnubin"
done
mkdir -p "$BREW/opt/bash/bin"
gnu() { echo "$BREW/opt/$1/libexec/gnubin"; }

echo "=== PATH ==="
# A fixed PATH: under make on macOS the inherited one already has GNU tools.
BASE=/usr/bin:/bin
ALL="$BREW/opt/bash/bin:$(gnu coreutils):$(gnu findutils):$(gnu gnu-sed):$(gnu grep)"
assert_eq "other systems are left alone" "$(load linux-gnu "$BASE" "$BREW")" "$BASE"
assert_eq "macOS gets the GNU tools first" "$(load darwin24 "$BASE" "$BREW")" "$ALL:$BASE"
assert_eq "a PATH set up by make is kept" "$(load darwin24 "$ALL:$BASE" "$BREW")" "$ALL:$BASE"
assert_eq "tools listed after /usr/bin are moved ahead of it" "$(load darwin24 "$BASE:$ALL" "$BREW")" \
  "$ALL:$BASE:$ALL"
assert_eq "tools listed after /bin are moved ahead of it" "$(load darwin24 "/bin:$ALL:/usr/bin" "$BREW")" \
  "$ALL:/bin:$ALL:/usr/bin"
mkdir "$TMP/brewbin"
printf '#!/bin/sh\necho "%s"\n' "$BREW" > "$TMP/brewbin/brew"
chmod +x "$TMP/brewbin/brew"
assert_eq "the active brew is asked for its prefix" "$(load darwin24 "$TMP/brewbin:$BASE" "")" \
  "$ALL:$TMP/brewbin:$BASE"
assert_eq "a trailing slash on /usr/bin changes nothing" "$(load darwin24 "/usr/bin/:$ALL:/bin" "$BREW")" \
  "$ALL:/usr/bin/:$ALL:/bin"
assert_eq "tools missing from PATH are added" "$(load darwin24 "$(gnu coreutils):$BASE" "$BREW")" \
  "$BREW/opt/bash/bin:$(gnu findutils):$(gnu gnu-sed):$(gnu grep):$(gnu coreutils):$BASE"
mkdir "$TMP/badbrew"
printf '#!/bin/sh\nexit 42\n' > "$TMP/badbrew/brew"
chmod +x "$TMP/badbrew/brew"
OUT=$(PATH="$TMP/badbrew:$PATH" HOMEBREW_PREFIX="" \
  "$BASH" -c 'set -e; OSTYPE=darwin24; source "$1"; echo went-on' _ "$LIB_DIR/platform.sh" 2>&1) || true
assert_eq "a failing brew is not fatal" "$OUT" "went-on"

echo "=== missing tools ==="
mkdir -p "$TMP/empty/opt" "$TMP/bsd"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bsd/sed"
chmod +x "$TMP/bsd/sed"
OUT=$(load darwin24 "$TMP/bsd:$PATH" "$TMP/empty") && RC=0 || RC=$?
assert_eq "BSD tools and no GNU packages fail" "$RC" 1
assert_eq "the error says what to install" "$OUT" \
  "ERROR: GNU tools are needed on macOS: brew install coreutils findutils gnu-sed grep"
mkdir "$TMP/onpath"
printf 'OSTYPE=darwin24\nsource "%s"\necho went-on\n' "$LIB_DIR/platform.sh" > "$TMP/onpath/tool.sh"
for how in "$TMP/onpath/tool.sh" tool.sh; do
  OUT=$(cd "$TMP" && PATH="$TMP/bsd:$TMP/onpath:$PATH" HOMEBREW_PREFIX="$TMP/empty" "$BASH" "$how" 2>&1) &&
    RC=0 || RC=$?
  assert_eq "a script run as ${how##"$TMP"/} stops" "$RC:$(grep -c went-on <<< "$OUT" || true)" "1:0"
done
OUT=$(PATH="$TMP/bsd:$PATH" HOMEBREW_PREFIX="$TMP/empty" "$BASH" -c \
  'source "$1" || echo "failed:${!_platform_*}"; echo alive' _ "$TMP/onpath/tool.sh" 2>/dev/null) || true
assert_eq "sourcing leaves the shell running and no variables behind" "${OUT//$'\n'/ }" "went-on alive"

echo "=== scripts ==="
missing=""
for script in "$SCRIPTS"/*.sh "$SCRIPTS"/release-notes/*.sh "$LIB_DIR"/test-*.sh "$LIB_DIR/parse-ec-log.sh" \
  "$SCRIPTS/../.githooks/pre-commit"; do
  case "${script##*/}" in
    # The scripts that move to a Linux VM on macOS, and seal-entitlements.sh, which
    # needs only portable commands.
    linux-vm.sh | rpm-lockfile-update.sh | setup-entitlements.sh | seal-entitlements.sh) continue ;;
  esac
  grep -qE '^source .*[/"]platform\.sh"$' "$script" || missing+=" ${script##*/}"
done
assert_eq "every script loads platform.sh" "$missing" ""
unlinked=""
for name in add-team-member generate-component-release validate-bundle-images validate-release-data \
  validate-release-fields validate-release-references lib/parse-ec-log; do
  grep -qF 'source "$(dirname "$(readlink -f ' "$SCRIPTS/$name.sh" || unlinked+=" $name"
done
assert_eq "scripts that stand alone find platform.sh through a symlink" "$unlinked" ""
ln -s "$SCRIPTS/validate-release-data.sh" "$TMP/validator-link"
OUT=$("$BASH" "$TMP/validator-link" "$TMP/absent.yaml" 2>&1) || true
assert_eq "a symlinked validator finds platform.sh" "$(grep -c 'platform\.sh' <<< "$OUT" || true)" 0

# The real thing: macOS's own bash and tools, as when a script is run without make.
if [[ $OSTYPE == darwin* ]]; then
  echo "=== macOS /bin/bash and BSD tools ==="
  cat > "$TMP/release.yaml" <<'EOF'
---
spec:
  releasePlan: submariner-release-plan-stage-0-99
  data:
    releaseNotes:
      type: RHSA
      cves:
        - key: CVE-2026-12345
          component: gateway-0-99
EOF
  bare="/usr/bin:/bin:$(dirname "$(command -v yq)")"
  OUT=$(PATH="$bare" /bin/bash "$SCRIPTS/validate-release-data.sh" "$TMP/release.yaml" 2>&1) && RC=0 || RC=$?
  assert_eq "a validator run directly passes" "$RC" 0
  assert_eq "it checked the given file" "$(grep -cF "✓ $TMP/release.yaml" <<< "$OUT")" 1
  printf 'set -euo pipefail\nsource "%s"\necho "${BASH_VERSINFO[0]}:$#:$1"\n' "$LIB_DIR/platform.sh" > "$TMP/probe.sh"
  printf 'set -euo pipefail\nsource "%s"\necho "${BASH_VERSINFO[0]}:$#"\n' "$LIB_DIR/platform.sh" > "$TMP/noargs.sh"
  OUT=$(PATH="$bare" /bin/bash "$TMP/probe.sh" "a b" c 2>&1) || true
  printf 'source "%s"\nbash -c "echo \\${BASH_VERSINFO[0]}"\n' "$LIB_DIR/platform.sh" > "$TMP/child.sh"
  assert_eq "a child bash is the newer one too" "$(($(PATH="$bare" /bin/bash "$TMP/child.sh") >= 4))" 1
  assert_eq "restarts under a newer bash with the same arguments" \
    "$([[ ${OUT%%:*} -ge 4 ]] && echo "newer:${OUT#*:}" || echo "$OUT")" "newer:2:a b"
  OUT=$(PATH="$bare" /bin/bash "$TMP/noargs.sh" 2>&1) && RC=0 || RC=$?
  assert_eq "restarts a script given no arguments" "$RC:$([[ ${OUT%%:*} -ge 4 ]] && echo "newer:${OUT#*:}")" "0:newer:0"
fi

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
