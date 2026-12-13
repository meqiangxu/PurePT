#!/usr/bin/env bash
# Run all JS, Python, shell, Swift, and packaging checks for PurePT Browser.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BROWSER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT="$(cd "${BROWSER_DIR}/../.." && pwd)"
readonly SAFARI_DIR="${BROWSER_DIR}/safari/Shared"
readonly SWIFT_HANDLER="${SAFARI_DIR}/SafariWebExtensionHandler.swift"

err() {
  echo "error: $*" >&2
}

check_shell_scripts() {
  local script
  while IFS= read -r script; do
    bash -n "${script}"
    local long_lines
    long_lines="$(awk 'length($0) > 80 { print NR ":" $0 }' "${script}")"
    if [[ -n "${long_lines}" ]]; then
      err "Lines exceed 80 chars in ${script}:"
      echo "${long_lines}" >&2
      exit 1
    fi
  done < <(find "${BROWSER_DIR}" -name '*.sh' | sort)
}

check_swift_handler() {
  local sdk_path
  sdk_path="$(xcrun --show-sdk-path)"
  swiftc -typecheck -target arm64-apple-macosx14.0 -sdk "${sdk_path}" \
    -swift-version 6 "${SWIFT_HANDLER}"

  if swift format --version >/dev/null 2>&1; then
    swift format lint --configuration "${REPO_ROOT}/.swift-format" \
      --strict "${SWIFT_HANDLER}"
  fi

  local long_lines
  long_lines="$(awk 'length($0) > 100 { print NR ":" $0 }' "${SWIFT_HANDLER}")"
  if [[ -n "${long_lines}" ]]; then
    err "Lines exceed 100 chars in ${SWIFT_HANDLER}:"
    echo "${long_lines}" >&2
    exit 1
  fi
}

check_packaging() {
  local tmp_out
  tmp_out="$(mktemp -d)"
  "${SCRIPT_DIR}/package_extension.sh" --output-dir "${tmp_out}"
  [[ -f "${tmp_out}/purept-companion-chrome-mv3.zip" ]]
  [[ -f "${tmp_out}/safari-staged/manifest.json" ]]
  [[ -f "${tmp_out}/safari-staged/src/background.js" ]]
  rm -rf "${tmp_out}"
}

main() {
  echo "==> Running Node.js extension tests"
  node --test "${BROWSER_DIR}"/tests/*.test.mjs

  echo "==> Running Python Native Host tests"
  python3 -m unittest discover -s "${BROWSER_DIR}/tests" -p 'test_*.py'

  echo "==> Checking shell scripts (bash -n & <= 80 cols)"
  check_shell_scripts

  echo "==> Typechecking & linting SafariWebExtensionHandler.swift"
  check_swift_handler

  echo "==> Verifying extension packaging"
  check_packaging

  echo "All browser extension checks passed!"
}

main "$@"
