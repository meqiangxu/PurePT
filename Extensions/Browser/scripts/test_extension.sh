#!/usr/bin/env bash
# Run all JS, Python, shell, Swift, and packaging checks for PurePT Browser.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BROWSER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT="$(cd "${BROWSER_DIR}/../.." && pwd)"
readonly SAFARI_DIR="${BROWSER_DIR}/safari/Shared"
readonly SWIFT_HANDLER="${SAFARI_DIR}/SafariWebExtensionHandler.swift"
readonly SWIFT_TESTS="${BROWSER_DIR}/tests/SafariWebExtensionHandlerTests.swift"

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
  local arch
  local target
  sdk_path="$(xcrun --show-sdk-path)"
  arch="$(uname -m)"
  target="${arch}-apple-macosx14.0"

  swiftc -typecheck -target "${target}" -sdk "${sdk_path}" \
    -swift-version 6 "${SWIFT_HANDLER}"

  local tmp_bin
  tmp_bin="$(mktemp)"
  swiftc -parse-as-library -target "${target}" -sdk "${sdk_path}" \
    -swift-version 6 "${SWIFT_HANDLER}" "${SWIFT_TESTS}" -o "${tmp_bin}"
  "${tmp_bin}"
  rm -f "${tmp_bin}"

  local swift_file
  for swift_file in "${SWIFT_HANDLER}" "${SWIFT_TESTS}"; do
    if swift format --version >/dev/null 2>&1; then
      swift format lint --configuration "${REPO_ROOT}/.swift-format" \
        --strict "${swift_file}"
    fi

    local long_lines
    long_lines="$(awk 'length($0) > 100 { print NR ":" $0 }' "${swift_file}")"
    if [[ -n "${long_lines}" ]]; then
      err "Lines exceed 100 chars in ${swift_file}:"
      echo "${long_lines}" >&2
      exit 1
    fi
  done
}

check_packaged_output() {
  local out_dir="$1"
  local zip_path="${out_dir}/purept-companion-chrome-mv3.zip"
  local stage_dir="${out_dir}/safari-staged"
  [[ -f "${zip_path}" ]]
  [[ -f "${stage_dir}/manifest.json" ]]
  [[ -f "${stage_dir}/src/background.js" ]]
  [[ -f "${stage_dir}/src/link-detector-core.js" ]]
  [[ -f "${stage_dir}/src/content.js" ]]

  local zip_entries
  zip_entries="$(unzip -Z1 "${zip_path}")"
  grep -qx 'src/link-detector-core.js' <<< "${zip_entries}"
  grep -qx 'src/content.js' <<< "${zip_entries}"
}

check_packaging() {
  local tmp_out
  tmp_out="$(mktemp -d)"
  "${SCRIPT_DIR}/package_extension.sh" --output-dir "${tmp_out}"
  check_packaged_output "${tmp_out}"
  rm -rf "${tmp_out}"

  local tmp_work
  tmp_work="$(mktemp -d)"
  (
    cd "${tmp_work}"
    "${SCRIPT_DIR}/package_extension.sh" --output-dir ./rel-out
  )
  check_packaged_output "${tmp_work}/rel-out"
  rm -rf "${tmp_work}"
}

main() {
  echo "==> Running Node.js extension tests"
  node --test "${BROWSER_DIR}"/tests/*.test.mjs

  echo "==> Running Python Native Host tests"
  python3 -B -m unittest discover -s "${BROWSER_DIR}/tests" -p 'test_*.py'

  echo "==> Checking shell scripts (bash -n & <= 80 cols)"
  check_shell_scripts

  echo "==> Typechecking & linting SafariWebExtensionHandler.swift"
  check_swift_handler

  echo "==> Verifying extension packaging"
  check_packaging

  echo "All browser extension checks passed!"
}

main "$@"
