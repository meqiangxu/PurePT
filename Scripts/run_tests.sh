#!/usr/bin/env bash
#
# Runs the PurePT Swift Testing unit test suite.
# Tries `swift test` first and falls back to direct `swiftc` + Swift Testing
# when the host Command Line Tools have a PackageDescription manifest mismatch.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly VERIFY_DIR="${PROJECT_DIR}/.build/test-runner"
readonly DEV_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
readonly DEV_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
readonly PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

resolve_compatible_sdk() {
  local candidate
  for candidate in \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX14.4.sdk" \
    "$(xcrun --show-sdk-path)"; do
    if [[ -d "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  err "No usable macOS SDK found."
  return 1
}

run_fallback_tests() {
  local sdk_path
  sdk_path="$(resolve_compatible_sdk)"

  mkdir -p "${VERIFY_DIR}"

  local resource_bundle="${VERIFY_DIR}/PurePT_PurePT.bundle"
  mkdir -p "${resource_bundle}"
  cp "${PROJECT_DIR}/Sources/PurePT/Resources/Localizable.xcstrings" \
    "${resource_bundle}/Localizable.xcstrings"

  cat <<'SWIFT' >"${VERIFY_DIR}/TestMain.swift"
import Testing

@main
struct PurePTTestRunner {
  static func main() async {
    await Testing.__swiftPMEntryPoint() as Never
  }
}
SWIFT

  local -a app_sources=()
  local file
  while IFS= read -r file; do
    app_sources+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Sources/PurePT" \
      -name '*.swift' ! -name 'PurePTApp.swift' | sort
  )

  local -a test_sources=()
  while IFS= read -r file; do
    test_sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Tests/PurePTTests" -name '*.swift' | sort)

  swiftc \
    -target arm64-apple-macosx14.0 \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -enable-testing \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -module-name PurePT \
    -Xlinker -install_name -Xlinker @rpath/libPurePT.dylib \
    -emit-module-path "${VERIFY_DIR}/PurePT.swiftmodule" \
    "${app_sources[@]}" \
    -o "${VERIFY_DIR}/libPurePT.dylib"

  swiftc \
    -target arm64-apple-macosx14.0 \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -I "${VERIFY_DIR}" \
    -L "${VERIFY_DIR}" \
    -lPurePT \
    -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
    -F "${DEV_FW}" \
    -Xlinker -rpath -Xlinker "${DEV_FW}" \
    -Xlinker -rpath -Xlinker "${DEV_LIB}" \
    -plugin-path "${PLUGIN}" \
    -framework Testing \
    -module-name PurePTTests \
    "${VERIFY_DIR}/TestMain.swift" \
    "${test_sources[@]}" \
    -o "${VERIFY_DIR}/PurePTTestRunner"

  "${VERIFY_DIR}/PurePTTestRunner"
}

main() {
  mkdir -p "${PROJECT_DIR}/.build"
  if (cd "${PROJECT_DIR}" && swift test 2>"${PROJECT_DIR}/.build/swift-test.log"); then
    return 0
  fi

  err "SwiftPM manifest test failed; running Swift Testing directly via swiftc..."
  run_fallback_tests
}

main "$@"
