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
  local out_dir="${1:-${BROWSER_DIR}/build/safari-xcode}"
  local stage_dir="${out_dir}/staged-extension"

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
  if [[ -n "${handler_dest}" ]]; then
    cp "${SWIFT_HANDLER}" "${handler_dest}"
    echo "Copied custom SafariWebExtensionHandler.swift to ${handler_dest}"
  fi
}

main "$@"
