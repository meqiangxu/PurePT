#!/usr/bin/env bash
# Stage the Safari Web Extension and generate an Xcode project when Xcode
# is available.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BROWSER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly EXT_SRC="${BROWSER_DIR}/extension"
readonly SAFARI_MANIFEST="${SCRIPT_DIR}/manifest.safari.json"
readonly SWIFT_HANDLER="${SCRIPT_DIR}/Shared/SafariWebExtensionHandler.swift"

err() {
  echo "error: $*" >&2
}

main() {
  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: convert_to_safari.sh [output_dir]"
    exit 0
  fi
  if [[ $# -gt 1 ]]; then
    err "Unexpected argument: $2"
    exit 1
  fi
  local out_dir="${1:-${BROWSER_DIR}/build/safari-xcode}"
  if [[ -z "${out_dir}" ]]; then
    err "output_dir must not be empty"
    exit 1
  fi
  local stage_dir="${out_dir}/staged-extension"

  if [[ ! -d "${EXT_SRC}" ]]; then
    err "Extension source directory not found: ${EXT_SRC}"
    exit 1
  fi
  if [[ ! -f "${SAFARI_MANIFEST}" ]]; then
    err "Safari manifest not found: ${SAFARI_MANIFEST}"
    exit 1
  fi
  if [[ ! -f "${SWIFT_HANDLER}" ]]; then
    err "SafariWebExtensionHandler.swift template not found: ${SWIFT_HANDLER}"
    exit 1
  fi

  rm -rf "${stage_dir}"
  mkdir -p "${stage_dir}"
  cp -R "${EXT_SRC}/"* "${stage_dir}/"
  cp "${SAFARI_MANIFEST}" "${stage_dir}/manifest.json"

  if ! xcrun --find safari-web-extension-converter >/dev/null 2>&1; then
    err "safari-web-extension-converter requires full Xcode."
    echo "Staged Safari extension at: ${stage_dir}"
    exit 1
  fi

  xcrun safari-web-extension-converter "${stage_dir}" \
    --project-location "${out_dir}" \
    --app-name "PurePT Safari" \
    --bundle-identifier "com.purept.app.SafariExtension" \
    --macos-only \
    --swift \
    --no-open \
    --force

  local handler_dest
  handler_dest="$(
    find "${out_dir}" -name "SafariWebExtensionHandler.swift" \
      | head -n 1 || true
  )"
  if [[ -z "${handler_dest}" ]]; then
    err "SafariWebExtensionHandler.swift not found under ${out_dir}"
    exit 1
  fi
  cp "${SWIFT_HANDLER}" "${handler_dest}"
  echo "Copied custom SafariWebExtensionHandler.swift to ${handler_dest}"
}

main "$@"
