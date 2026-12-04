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

# Only nettest (shipyard) builds no Go binary. Args: Dockerfile path.
_component_has_binary() { [[ "${1##*/}" != Dockerfile.nettest* ]]; }

# Print each compiled version; fails when there are none. Args: Dockerfile contents.
_component_compiled_versions() {
  grep -Eo -- "${_COMPONENT_VERSION_ASSIGNMENT}[^[:space:]\"\\\\]+" <<< "$1" | sed 's/.*=//' | grep .
}

# Args: Dockerfile contents, numeric version.
component_label_matches() {
  grep -Eq "(^|[[:space:]])version=\"v${2//./\\.}\"" <<< "$1"
}

# True when a compiled version is a literal other than this release. Older branches
# use ${BASE_BRANCH} until their next version update, which isn't stale.
# Args: Dockerfile contents, numeric version.
component_compiled_version_stale() {
  local values
  # shellcheck disable=SC2016  # the literal Dockerfile variable reference
  values=$(_component_compiled_versions "$1") && grep -qvxF -e "v$2" -e '${BASE_BRANCH}' <<< "$values"
}

# Strict: the label and every compiled version must be this release.
# Args: Dockerfile, numeric version.
component_version_matches() {
  local content values
  content=$(cat "$1") && component_label_matches "$content" "$2" || return 1
  _component_has_binary "$1" || return 0
  values=$(_component_compiled_versions "$content") && ! grep -qvxF "v$2" <<< "$values"
}

# Args: Dockerfile, numeric X.Y.Z version.
set_component_version() {
  local file="$1" version="$2" has_binary=false
  _component_has_binary "$file" && has_binary=true
  local label='(^|[[:space:]])version="(v[0-9]+(\.[0-9]+){2}|\$\{BASE_BRANCH\})"'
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
