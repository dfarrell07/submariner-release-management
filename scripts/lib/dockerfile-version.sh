#!/usr/bin/env bash
# Keep component image metadata and compiled Go versions on the same release.
# Bundle versions belong to bundle-image-update.sh, alongside CSV generation.
[ -z "${_DOCKERFILE_VERSION_SOURCED:-}" ] || return 0
_DOCKERFILE_VERSION_SOURCED=1

# shellcheck source=cel-filter.sh
source "$(dirname "${BASH_SOURCE[0]}")/cel-filter.sh"

# shellcheck disable=SC2034  # Component metadata is consumed by the callers.
declare -gA COMPONENT_DOCKERFILES=(
  [submariner-operator]="package/Dockerfile.submariner-operator.konflux"
  [submariner]="package/Dockerfile.submariner-gateway.konflux package/Dockerfile.submariner-globalnet.konflux package/Dockerfile.submariner-route-agent.konflux"
  [lighthouse]="package/Dockerfile.lighthouse-agent.konflux package/Dockerfile.lighthouse-coredns.konflux"
  [shipyard]="package/Dockerfile.nettest.konflux"
  [subctl]="package/Dockerfile.subctl.konflux"
)
# shellcheck disable=SC2034
COMPONENT_VERSION_REPOS="submariner-operator submariner lighthouse shipyard subctl"
_COMPONENT_VERSION_ASSIGNMENT='-X[ =](main\.[vV]ersion|github\.com/submariner-io/[^[:space:]=]*[vV]ersion)='
# The single-source build argument (#134). Not VERSION: ubi9/go-toolset sets
# ENV VERSION to its Go version, and an inherited ENV beats an ARG of the same
# name in RUN, so -X ...=${VERSION} would compile the Go version.
COMPONENT_VERSION_ARG=SUBMARINER_VERSION
_COMPONENT_VERSION_REF="\\\$\\{$COMPONENT_VERSION_ARG\\}"
# The image version label in any form these scripts write.
_COMPONENT_VERSION_LABEL="(^|[[:space:]])version=\"(v[0-9]+(\\.[0-9]+){2}|\\\$\\{BASE_BRANCH\\}|$_COMPONENT_VERSION_REF)\""

# Only nettest (shipyard) builds no Go binary. Args: Dockerfile path.
_component_has_binary() { [[ "${1##*/}" != Dockerfile.nettest* ]]; }

# Print the instructions as Docker reads them, one record per line with fields
# separated by \034: first line, last line, keyword in upper case, arguments
# and heredoc bodies. Continued lines are joined without their comment lines.
# Args: Dockerfile contents.
_dockerfile_instructions() {
  awk '
    function emit() { printf "%d\034%d\034%s\034%s\034%s\n", start, FNR, kw, text, body; text = ""; body = ""; cont = 0 }
    { sub(/\r$/, "") }
    heredocs {
      line = $0
      if (strip[current]) sub(/^\t+/, "", line)
      if (line == delim[current]) { if (++current > heredocs) { heredocs = 0; emit() } }
      else { gsub("[\t\034]", " "); body = body " " $0 }
      next
    }
    /^[[:space:]]*(#.*)?$/ { next }
    {
      line = $0
      if (!cont) { start = FNR; sub(/^[[:space:]]+/, "", line) }
      if (line ~ /\\[[:space:]]*$/) { sub(/\\[[:space:]]*$/, "", line); text = text line; cont = 1; next }
      text = text line
      kw = text; sub(/[[:space:]].*/, "", kw); kw = toupper(kw)
      sub(/^[^[:space:]]+[[:space:]]*/, "", text); gsub("\034", " ", text)
      if (kw == "RUN" || kw == "COPY" || kw == "ADD") {
        rest = text
        while (match(rest, /<<-?["'\'']?[A-Za-z0-9_]+["'\'']?/)) {
          marker = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
          strip[++heredocs] = (substr(marker, 3, 1) == "-")
          gsub(/^<<-?|["'\'']/, "", marker); delim[heredocs] = marker
        }
        if (heredocs) { current = 1; cont = 0; next }
      }
      emit()
    }
    END { if (cont || heredocs) emit() }' <<< "$1"
}

# The shared awk code for reading those records. refs() is true when its
# argument refers to the build argument; unexpanded() counts the references a
# quote or backslash keeps literal.
_COMPONENT_VERSION_AWK_REFS='
  BEGIN { FS = "\034" }
  function isref(s, i,   after) {
    if (substr(s, i, 1) != "$") return 0
    if (substr(s, i + 1, length(arg) + 1) == "{" arg) return 1
    after = substr(s, i + 1 + length(arg), 1)
    return substr(s, i + 1, length(arg)) == arg && after !~ /[A-Za-z0-9_]/
  }
  function refs(s) { return s ~ ("\\$\\{?" arg "([^A-Za-z0-9_]|$)") }
  function unexpanded(s,   i, c, quote, n) {
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (quote == "'\''") { if (c == "'\''") quote = ""; else n += isref(s, i); continue }
      if (c == "\\") { n += isref(s, i + 1); i++; continue }
      if (c == "\"") quote = (quote == "\"") ? "" : "\""
      else if (c == "'\''" && quote == "") quote = "'\''"
    }
    return n
  }'

# True if the Dockerfile sets its version through the build argument: any
# instruction that declares or refers to it. Args: Dockerfile contents.
component_version_uses_arg() {
  _dockerfile_instructions "$1" | awk -v arg="$COMPONENT_VERSION_ARG" "$_COMPONENT_VERSION_AWK_REFS"'
    ($4 " " $5) ~ ("(^|[^A-Za-z0-9_])" arg "([^A-Za-z0-9_]|$)") { found = 1 }
    END { exit !found }'
}

# Print the line number and default of the build argument's global declaration.
# Args: Dockerfile contents.
_component_version_arg_default() {
  _dockerfile_instructions "$1" | awk -v arg="$COMPONENT_VERSION_ARG" "$_COMPONENT_VERSION_AWK_REFS"'
    $3 == "FROM" { exit }
    $3 == "ARG" && index($4, arg "=") == 1 { print $1, substr($4, length(arg) + 2); exit }'
}

# Print why a build-argument Dockerfile would not compile and label its default,
# one problem per line. Args: Dockerfile contents.
_component_version_arg_problems() {
  _dockerfile_instructions "$1" | awk -v arg="$COMPONENT_VERSION_ARG" "$_COMPONENT_VERSION_AWK_REFS"'
    function problem(msg) { print msg; bad = 1 }
    $3 == "FROM" { stage++; declared = 0 }
    $3 == "ARG" || $3 == "ENV" {
      n = split($4, words, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        name = words[i]; sub(/=.*/, "", name)
        if (name != arg) continue
        if ($3 == "ENV") problem("Line " $1 ": ENV " arg " would replace the build argument")
        else if (!stage) {
          globals++
          if ($1 != $2 || n != 1 || words[i] !~ ("^" arg "=v[0-9]+\\.[0-9]+\\.[0-9]+$"))
            problem("Line " $1 ": ARG " arg "=vX.Y.Z must be alone on its line")
        } else if (words[i] != arg) {
          problem("Line " $1 ": stage " stage " sets its own " arg " default")
        } else {
          declared = 1
        }
      }
    }
    refs($4) || refs($5) {
      if (!stage) problem("Line " $1 ": " arg " is used before the first stage")
      else if (!declared) problem("Line " $1 ": stage " stage " uses " arg " without ARG " arg)
      if (refs($5)) problem("Line " $1 ": " arg " in a heredoc is not supported")
      if ($3 ~ /^(RUN|CMD|ENTRYPOINT)$/ && $4 ~ /^\[/) problem("Line " $1 ": exec form does not expand " arg)
      else if (unexpanded($4)) problem("Line " $1 ": a quote or backslash keeps " arg " from expanding")
    }
    END {
      if (globals != 1) problem("Expected one global ARG " arg "=vX.Y.Z before the first FROM, found " globals + 0)
      exit bad
    }'
}

# Print the contents with the build argument resolved to its default, as a build
# without an override would. Other Dockerfiles print unchanged. Fails, saying
# why, on a build-argument Dockerfile that would not build as intended.
# Args: Dockerfile contents.
_component_resolved_content() {
  local default problems
  component_version_uses_arg "$1" || { printf '%s\n' "$1"; return 0; }
  if ! problems=$(_component_version_arg_problems "$1"); then
    printf '  %s\n' "$problems" >&2
    return 1
  fi
  default=$(_component_version_arg_default "$1") && default="${default#* }" || return 1
  sed -E -e "s/\\\$\\{$COMPONENT_VERSION_ARG\\}/$default/g" \
         -e "s/\\\$$COMPONENT_VERSION_ARG([^A-Za-z0-9_]|$)/$default\\1/g" <<< "$1"
}

# Print each compiled version; fails when there are none. Args: Dockerfile contents.
_component_compiled_versions() {
  grep -Eo -- "${_COMPONENT_VERSION_ASSIGNMENT}[^[:space:]\"\\\\]+" <<< "$1" | sed 's/.*=//' | grep .
}

# Args: Dockerfile contents, numeric version.
component_label_matches() {
  local content
  content=$(_component_resolved_content "$1") || return 1
  grep -Eq "(^|[[:space:]])version=\"v${2//./\\.}\"" <<< "$content"
}

# True when a compiled version is a literal other than this release. Older branches
# use ${BASE_BRANCH} until their next version update, which isn't stale; a
# build-argument Dockerfile has no such excuse.
# Args: Dockerfile contents, numeric version.
component_compiled_version_stale() {
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  local content values legacy='${BASE_BRANCH}'
  content=$(_component_resolved_content "$1") || return 0
  ! component_version_uses_arg "$1" || legacy="v$2"
  values=$(_component_compiled_versions "$content") && grep -qvxF -e "v$2" -e "$legacy" <<< "$values"
}

# Strict: the label and every compiled version must be this release.
# Args: Dockerfile, numeric version.
component_version_matches() {
  local content values
  content=$(cat "$1") && content=$(_component_resolved_content "$content") || return 1
  component_label_matches "$content" "$2" || return 1
  _component_has_binary "$1" || return 0
  values=$(_component_compiled_versions "$content") && ! grep -qvxF "v$2" <<< "$values"
}

# True, naming the files on stderr, if a repository's Tekton files or the
# build-args-file its pipelines name mention the version build argument, which
# a build argument would override. Args: repository directory.
component_version_arg_overridden() {
  local hits pipeline named args_file args_files=()
  [ -d "$1/.tekton" ] || return 1
  while IFS= read -r -d '' pipeline; do
    grep -q 'build-args-file' "$pipeline" || continue
    if ! named=$(yq eval '.. | select(type == "!!map" and .name == "build-args-file" and has("value")) | .value' \
           "$pipeline"); then
      echo "  Could not read the build-args-file of $pipeline" >&2
      return 0
    fi
    while IFS= read -r args_file; do
      [[ -n "$args_file" && "$args_file" != *'$('* ]] || continue
      [ -f "$1/$args_file" ] && args_files+=("$1/$args_file")
    done <<< "$named"
  done < <(find "$1/.tekton" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0)
  hits=$(grep -lw -r -- "$COMPONENT_VERSION_ARG" "$1/.tekton" "${args_files[@]}" | sort -u) && [ -n "$hits" ] || return 1
  echo "  $COMPONENT_VERSION_ARG is set in Tekton build arguments and would override the Dockerfile:" >&2
  printf '    %s\n' "$hits" >&2
}

# Rewrite a literal-version Dockerfile to take its version from one global build
# argument: declare it before the first FROM and in each stage that uses it.
# Args: Dockerfile, numeric X.Y.Z version.
_component_convert_to_arg() {
  local file="$1" version="$2" tmp plan
  sed -E -i -e "s#$_COMPONENT_VERSION_LABEL#\\1version=\"$_COMPONENT_VERSION_REF\"#g" \
    -e "s#($_COMPONENT_VERSION_ASSIGNMENT)[^[:space:]\"\\\\]+#\\1$_COMPONENT_VERSION_REF#g" "$file" || return 1
  # Plan, as "line<TAB>text to add after it", the global default after the
  # instructions' ARGs before the first FROM and a declaration after each using
  # stage's leading ARGs.
  plan=$(_dockerfile_instructions "$(cat "$file")" |
    awk -v arg="$COMPONENT_VERSION_ARG" -v version="v$version" "$_COMPONENT_VERSION_AWK_REFS"'
      function declare() { if (uses) print after "\tARG " arg }
      $3 == "FROM" { declare(); stage++; after = $2; leading = 1; uses = 0; next }
      $3 != "ARG" { leading = 0 }
      !stage && $3 == "ARG" { last_global = $2 }
      stage && leading { after = $2 }
      stage && (refs($4) || refs($5)) { uses = 1 }
      END { declare(); print last_global + 0 "\tARG " arg "=" version }') || return 1
  tmp=$(mktemp "$file.XXXXXX") || return 1
  if ! awk -F '\t' 'FNR == NR { add[$1] = add[$1] $2 "\n"; next }
                    FNR == 1 && ("0" in add) { printf "%s", add["0"] }
                    { print }
                    (FNR in add) { printf "%s", add[FNR] }' <(printf '%s\n' "$plan") "$file" > "$tmp" ||
     ! cat "$tmp" > "$file"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
}

# Sets the label and every compiled version, in the Dockerfile's own form: the
# global build argument when it has one, otherwise literals. With "arg", a
# literal Dockerfile is first converted to the build argument.
# Args: Dockerfile, numeric X.Y.Z version, optional "arg".
set_component_version() {
  local file="$1" version="$2" form="${3:-}" has_binary=false content
  _component_has_binary "$file" && has_binary=true
  local label="$_COMPONENT_VERSION_LABEL"
  local assignment="$_COMPONENT_VERSION_ASSIGNMENT"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  grep -Eq "$label" "$file" || {
    echo "Missing component version label in $file" >&2
    return 1
  }
  if [ "$has_binary" = true ] && ! grep -Eq -- "$assignment" "$file"; then
    echo "Missing Go version linker assignments in $file" >&2
    return 1
  fi

  content=$(cat "$file") || return 1
  if [ "$form" = arg ] && ! component_version_uses_arg "$content"; then
    _component_convert_to_arg "$file" "$version" || return 1
    content=$(cat "$file") || return 1
  fi
  if component_version_uses_arg "$content"; then
    # One line holds the version; the label and assignments only refer to it.
    # Without a global default to set, the check below says what is wrong.
    local line default_edit=()
    line=$(_component_version_arg_default "$content") && [ -n "$line" ] &&
      default_edit=(-e "${line%% *}s#^([[:space:]]*[Aa][Rr][Gg][[:space:]]+$COMPONENT_VERSION_ARG=).*#\\1v$version#")
    sed -E -i "${default_edit[@]}" \
      -e "s#$label#\\1version=\"$_COMPONENT_VERSION_REF\"#g" "$file" || return 1
    if [ "$has_binary" = true ]; then
      sed -E -i "s#($assignment)[^[:space:]\"\\\\]+#\\1$_COMPONENT_VERSION_REF#g" "$file" || return 1
    fi
    component_version_matches "$file" "$version"
    return
  fi

  sed -E -i "s#$label#\1version=\"v$version\"#g" "$file" || return 1
  if [ "$has_binary" = true ]; then
    # Literal versions cannot be overridden by a pipeline's BASE_BRANCH argument.
    sed -E -i "s#($assignment)[^[:space:]\"\\\\]+#\1v$version#g" "$file" || return 1
  fi
  component_version_matches "$file" "$version"
}

# Args: repo, Dockerfile path, git ref, numeric version.
# Returns 0 on a match, 1 on a mismatch, 2 if unreadable.
_component_version_at_ref() {
  local repo="$1" file="$2" ref="$3" version="$4" content
  content=$(gh api -H 'Accept: application/vnd.github.raw+json' \
    "repos/submariner-io/$repo/contents/$file?ref=$ref") || return 2
  # Older branches compile ${BASE_BRANCH} until their next version update; only a
  # wrong label or a stale literal (as release-0.25 inherited) is a mismatch.
  if ! component_label_matches "$content" "$version" || \
     { _component_has_binary "$file" && component_compiled_version_stale "$content" "$version"; }; then
    echo "  Image/compiled version mismatch: $repo/$file at $ref" >&2
    return 1
  fi
}

# List the repos whose release branch Dockerfiles don't match, one per line.
# Args: numeric X.Y.Z version. Returns 2 if a Dockerfile is unreadable.
stale_release_component_repos() {
  local version="$1" repo file rc
  for repo in $COMPONENT_VERSION_REPOS; do
    for file in ${COMPONENT_DOCKERFILES[$repo]}; do
      rc=0
      _component_version_at_ref "$repo" "$file" "release-${version%.*}" "$version" || rc=$?
      [ "$rc" -ne 2 ] || return 2
      [ "$rc" -eq 0 ] || { echo "$repo"; break; }
    done
  done
}

# Check the Dockerfiles and tagged build inputs at each component's built revision.
# Args: numeric X.Y.Z version, Snapshot JSON, check tag ancestry (default true).
# Same return codes as above.
verify_snapshot_component_versions() {
  local version="$1" snapshot_json="$2" check_tag="${3:-true}" stream repo file component revision
  local repo_api tag_sha="" comparison status file_count pipeline expr paths matching_file rc unverified=false
  stream="${version%.*}"
  for repo in $COMPONENT_VERSION_REPOS; do
    repo_api="repos/submariner-io/$repo"
    if [ "$check_tag" = true ]; then
      if ! tag_sha=$(gh api "$repo_api/commits/v$version" --jq .sha) || [[ -z "$tag_sha" || "$tag_sha" = null ]]; then
        echo "  Could not resolve v$version to a commit in submariner-io/$repo" >&2
        tag_sha=""
        unverified=true
      fi
    fi
    for file in ${COMPONENT_DOCKERFILES[$repo]}; do
      component="${file##*Dockerfile.}"
      component="${component%.konflux}-${stream//./-}"
      revision=$(jq -r --arg name "$component" \
        '.spec.components[]? | select(.name == $name) | .source.git.revision // empty' \
        <<< "$snapshot_json") || return 2
      if [ -z "$revision" ]; then
        echo "  No source revision for $component in snapshot" >&2
        unverified=true
        continue
      fi
      _component_version_at_ref "$repo" "$file" "$revision" "$version" || {
        rc=$?
        [ "$rc" -eq 2 ] || return "$rc"
        unverified=true
      }
      [[ -n "$tag_sha" && "$revision" != "$tag_sha" ]] || continue

      comparison=$(gh api "$repo_api/compare/$tag_sha...$revision") &&
        status=$(jq -er '.status' <<< "$comparison") || {
          echo "  Could not compare $component at $revision to v$version ($tag_sha)" >&2
          unverified=true
          continue
        }
      case "$status" in
        ahead|identical) continue ;;
        behind) ;;
        diverged)
          echo "  $component image was built at $revision, which diverged from v$version ($tag_sha)" >&2
          return 1
          ;;
        *)
          echo "  Unexpected compare status for $component at $revision: $status" >&2
          unverified=true
          continue
          ;;
      esac

      # Compare toward the tag to see what the snapshot missed. The filter at
      # the tag matters because the release itself can change the build inputs.
      comparison=$(gh api "$repo_api/compare/$revision...$tag_sha") &&
        file_count=$(jq -er '.files | arrays | length' <<< "$comparison") || {
          echo "  Could not read changed files for $component between $revision and $tag_sha" >&2
          unverified=true
          continue
        }
      pipeline=$(gh api -H 'Accept: application/vnd.github.raw+json' \
        "$repo_api/contents/.tekton/$component-push.yaml?ref=$tag_sha") &&
        expr=$(cel_read - <<< "$pipeline") || {
          echo "  Could not read the push pipeline filter for $component at $tag_sha" >&2
          unverified=true
          continue
        }
      # A rename can remove a build input, so check both names. Without a
      # pathChanged() filter, every changed file would have triggered a build.
      if ! paths=$(cel_paths "$expr"); then
        echo "  Unrecognized pathChanged() term in the push pipeline for $component at $tag_sha" >&2
        unverified=true
        [ -n "$paths" ] || continue
      fi
      if ! paths=$(awk '{ base=$0; sub(/\/\*\*\*$/, "", base)
                          if (base ~ /[[*?{]/) unsupported=1; else print }
                        END { exit unsupported }' <<< "$paths"); then
        echo "  Unsupported path glob in the push pipeline for $component at $tag_sha" >&2
        unverified=true
        [ -n "$paths" ] || continue
      fi
      matching_file=$(jq -r --arg paths "$paths" '
        ($paths | split("\n")) as $filters
        | [.files[] | .filename, (.previous_filename | select(. != null))
           | if type == "string" and length > 0 then . else error("invalid changed filename") end]
        | first(.[] | . as $file | select(
            $paths == "" or any($filters[];
              if endswith("/***") then rtrimstr("***") as $dir | $file | startswith($dir)
              else . == $file end)))
        | " \(.)"
      ' <<< "$comparison") || {
        unverified=true
        continue
      }
      if [ -n "$matching_file" ]; then
        echo "  $component image was built at $revision, before v$version ($tag_sha) changed its build inputs:$matching_file" >&2
        return 1
      fi
      # GitHub caps the file list at 300, so an apparent non-match may be incomplete.
      if [ "$file_count" -ge 300 ]; then
        echo "  Compare for $component reached GitHub's 300-file limit" >&2
        unverified=true
        continue
      fi
    done
  done
  [ "$unverified" = false ] || return 2
}
