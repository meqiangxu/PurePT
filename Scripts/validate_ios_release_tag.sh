#!/usr/bin/env bash
# Validates PurePT iOS / iPadOS release tags and emits release metadata.
# Enforces the independent platform release policy:
# - Valid tags: ios-vX.Y.Z, ios-vX.Y.Z-beta.N, ios-vX.Y.Z-rc.N
# - Marketing version is always numeric X.Y.Z
# - GitHub Latest flag is always false for iOS releases

set -euo pipefail

err() {
  echo "Error: $*" >&2
}

usage() {
  cat <<'EOF'
Usage: Scripts/validate_ios_release_tag.sh --tag <tag> [--github-output <path>]

Validates an iOS/iPadOS release tag against the PurePT release policy.
Emits key=value metadata:
  tag, raw_version, marketing_version, channel, is_prerelease, latest
EOF
}

parse_tag() {
  local tag="$1"
  local output_file="$2"

  local num='(0|[1-9][0-9]*)'
  local tag_re="^ios-v(${num}\\.${num}\\.${num})(-(beta|rc)\\.([1-9][0-9]*))?\$"
  if [[ ! "${tag}" =~ ${tag_re} ]]; then
    err "Invalid iOS release tag: '${tag}'."
    err "Expected ios-vX.Y.Z, ios-vX.Y.Z-beta.N, or ios-vX.Y.Z-rc.N."
    exit 1
  fi

  local marketing_version="${BASH_REMATCH[1]}"
  local prerelease_tag="${BASH_REMATCH[6]:-}"
  local raw_version="${tag#ios-v}"
  local channel="stable"
  local is_prerelease="false"

  if [[ -n "${prerelease_tag}" ]]; then
    channel="${prerelease_tag}"
    is_prerelease="true"
  fi

  local metadata
  metadata="$(cat <<EOF
tag=${tag}
raw_version=${raw_version}
marketing_version=${marketing_version}
channel=${channel}
is_prerelease=${is_prerelease}
latest=false
EOF
)"

  if [[ -n "${output_file}" ]]; then
    printf '%s\n' "${metadata}" >>"${output_file}"
  else
    printf '%s\n' "${metadata}"
  fi
}

main() {
  local tag=""
  local output_file=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tag)
        if [[ $# -lt 2 ]]; then
          err "--tag requires a value."
          exit 1
        fi
        tag="$2"
        shift 2
        ;;
      --github-output)
        if [[ $# -lt 2 ]]; then
          err "--github-output requires a value."
          exit 1
        fi
        output_file="$2"
        shift 2
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        err "Unknown argument: $1"
        usage >&2
        exit 1
        ;;
    esac
  done

  if [[ -z "${tag}" ]]; then
    err "--tag is required."
    usage >&2
    exit 1
  fi

  parse_tag "${tag}" "${output_file}"
}

main "$@"
