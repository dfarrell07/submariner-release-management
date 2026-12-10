# shellcheck shell=bash
# The scripts need bash 4.3+ and GNU tools. On macOS, take both from Homebrew, also when a
# script is run directly instead of through make (which does the same, see Makefile).
# Source this before anything else in a script. It does nothing on other systems.
# When something is missing, a script that was run stops; one that was sourced into a shell
# or another script gets the message and a failed status instead of an exit (the caller's
# own `set -e` still applies).

if [[ $OSTYPE == darwin* ]]; then
  # The script being run, or nothing when it was sourced. $0 is a bare name when bash
  # found the script on PATH.
  _platform_run=${BASH_SOURCE[1]:-}
  if [[ "$_platform_run" != "$0" && "${_platform_run##*/}" != "$0" ]]; then
    _platform_run=""
  fi

  _platform_brew=${HOMEBREW_PREFIX:-}
  if [[ -z "$_platform_brew" ]] && command -v brew >/dev/null; then
    _platform_brew=$(brew --prefix 2>/dev/null) || _platform_brew=""
  fi
  if [[ -z "$_platform_brew" ]]; then
    for _platform_dir in /opt/homebrew /usr/local; do
      if [[ -d "$_platform_dir/opt" ]]; then
        _platform_brew=$_platform_dir
        break
      fi
    done
  fi

  # make has already put these on PATH; adding them again would shadow a caller's own tools.
  if [[ -n "$_platform_brew" ]]; then
    for _platform_dir in grep/libexec/gnubin gnu-sed/libexec/gnubin findutils/libexec/gnubin \
      coreutils/libexec/gnubin bash/bin; do
      _platform_dir=$_platform_brew/opt/$_platform_dir
      # Only a directory ahead of both /usr/bin and /bin wins over the BSD tools there.
      _platform_head=":$PATH:"
      _platform_head=${_platform_head//\/:/:}
      _platform_head="${_platform_head%%:/usr/bin:*}:"
      _platform_head="${_platform_head%%:/bin:*}:"
      if [[ -d "$_platform_dir" && "$_platform_head" != *":$_platform_dir:"* ]]; then
        PATH="$_platform_dir:$PATH"
      fi
    done
    export PATH
  fi

  _platform_error=""
  if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 403)); then
    # macOS /bin/bash is 3.2: start the script again with Homebrew's.
    _platform_dir=$_platform_brew/opt/bash/bin/bash
    if [[ -n "$_platform_run" && -x "$_platform_dir" && "$BASH" != "$_platform_dir" ]]; then
      exec "$_platform_dir" "$_platform_run" ${1+"$@"}
    fi
    _platform_error="bash 4.3+ is needed on macOS, this is $BASH_VERSION: brew install bash"
  else
    _platform_missing=""
    for _platform_dir in coreutils findutils gnu-sed grep; do
      if [[ -z "$_platform_brew" || ! -d "$_platform_brew/opt/$_platform_dir/libexec/gnubin" ]]; then
        _platform_missing+=" $_platform_dir"
      fi
    done
    # GNU tools may also come from somewhere else, so check what the tools on PATH can do.
    if [[ -n "$_platform_missing" ]] &&
      ! { sed --version && date -d @0 && find --version && grep -qP x <<<x; } >/dev/null 2>&1; then
      _platform_error="GNU tools are needed on macOS: brew install$_platform_missing"
    fi
  fi

  if [[ -n "$_platform_error" ]]; then
    echo "ERROR: $_platform_error" >&2
    [[ -z "$_platform_run" ]] || exit 1
    unset _platform_run _platform_brew _platform_dir _platform_head _platform_missing _platform_error
    return 1
  fi
  unset _platform_run _platform_brew _platform_dir _platform_head _platform_missing _platform_error
fi
