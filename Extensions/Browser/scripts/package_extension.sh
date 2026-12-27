#!/usr/bin/env bash
# Package Chrome MV3 .zip and Safari staging directory cleanly.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BROWSER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly EXT_DIR="${BROWSER_DIR}/extension"
readonly SAFARI_MANIFEST="${BROWSER_DIR}/safari/manifest.safari.json"

err() {
  echo "error: $*" >&2
}

usage() {
  echo "Usage: package_extension.sh [--output-dir <dir>]"
}

main() {
  local out_dir="${BROWSER_DIR}/dist"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --output-dir)
        if [[ $# -lt 2 ]]; then
          err "--output-dir requires a value"
          usage >&2
          exit 1
        fi
        out_dir="$2"
        shift 2
        ;;
      -h|--help)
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

  if [[ -z "${out_dir}" ]]; then
    err "--output-dir must not be empty"
    exit 1
  fi
  if [[ ! -d "${EXT_DIR}" ]]; then
    err "Extension source directory not found: ${EXT_DIR}"
    exit 1
  fi
  if [[ ! -f "${SAFARI_MANIFEST}" ]]; then
    err "Safari manifest not found: ${SAFARI_MANIFEST}"
    exit 1
  fi

  mkdir -p "${out_dir}"
  out_dir="$(cd "${out_dir}" && pwd)"

  local chrome_zip="${out_dir}/purept-companion-chrome-mv3.zip"
  local safari_stage="${out_dir}/safari-staged"

  rm -f "${chrome_zip}"
  rm -rf "${safari_stage}"

  (cd "${EXT_DIR}" && zip -rq "${chrome_zip}" . -x '*.DS_Store')

  mkdir -p "${safari_stage}"
  cp -R "${EXT_DIR}/"* "${safari_stage}/"
  cp "${SAFARI_MANIFEST}" "${safari_stage}/manifest.json"

  echo "Packaged Chrome MV3: ${chrome_zip}"
  echo "Staged Safari MV3:   ${safari_stage}"
}

main "$@"
