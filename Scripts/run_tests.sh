#!/usr/bin/env bash
#
# Runs the PurePT Swift Testing unit and transmission-daemon integration suites.
# Tries `swift test` first and falls back to direct `swiftc` + Swift Testing
# when Command Line Tools hit a PackageDescription manifest mismatch or lack
# the Swift Testing module in SwiftPM while CLT's Testing.framework is present.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly VERIFY_DIR="${PROJECT_DIR}/.build/test-runner"
readonly CLT_DEV="/Library/Developer/CommandLineTools"
readonly DEV_FW="${CLT_DEV}/Library/Developer/Frameworks"
readonly DEV_LIB="${CLT_DEV}/Library/Developer/usr/lib"
readonly PLUGIN="${CLT_DEV}/usr/lib/swift/host/plugins/testing"

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [options]

Default (no flags): runs PurePTCoreTests, PurePTTests, and, when
transmission-daemon is installed, also runs PurePTIntegrationTests
(skips gracefully if absent).

Options:
  --require-integration              Fail if transmission-daemon is missing
  --require-qbittorrent-integration  Fail if qBittorrent daemon is missing
  --unit-only                        Run only unit tests
  --integration-only                 Require daemon; run only integration tests
  -h, --help                         Show this help message
EOF
}

resolve_temp_dirs() {
  local darwin_tmp=""
  darwin_tmp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  local -a candidates=("${darwin_tmp}" "${TMPDIR:-}")
  local -a seen=()
  local candidate
  local normalized
  local existing
  local duplicate

  for candidate in "${candidates[@]}"; do
    normalized="${candidate%/}"
    [[ -n "${normalized}" ]] || continue
    [[ -d "${normalized}" ]] || continue
    duplicate=0
    for existing in ${seen[@]+"${seen[@]}"}; do
      if [[ "${existing}" == "${normalized}" ]]; then
        duplicate=1
        break
      fi
    done
    if [[ "${duplicate}" -eq 0 ]]; then
      seen+=("${normalized}")
      printf '%s\n' "${normalized}"
    fi
  done

  if [[ "${#seen[@]}" -eq 0 ]] && [[ -d "/tmp" ]]; then
    printf '/tmp\n'
  fi
}

cleanup_integration_daemons() {
  local prefix="${PUREPT_IT_PREFIX:-}"
  [[ -n "${prefix}" ]] || return 0

  local tmp_base
  local dir
  while IFS= read -r tmp_base; do
    [[ -n "${tmp_base}" ]] || continue
    for dir in "${tmp_base}/${prefix}-"*; do
      [[ -d "${dir}" ]] || continue
      local pid_file="${dir}/daemon.pid"
      if [[ -f "${pid_file}" ]]; then
        local pid
        pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [[ "${pid}" =~ ^[0-9]+$ ]] && kill -0 "${pid}" 2>/dev/null; then
          local comm=""
          comm="$(ps -p "${pid}" -o comm= 2>/dev/null || true)"
          if [[ "${comm}" == *transmission-daemon* ]] \
            || [[ "${comm}" == *qbittorrent* ]]; then
            kill -TERM "${pid}" 2>/dev/null || true
            sleep 0.2
            if kill -0 "${pid}" 2>/dev/null; then
              kill -KILL "${pid}" 2>/dev/null || true
            fi
          fi
        fi
      fi
      rm -rf "${dir}"
    done
  done < <(resolve_temp_dirs)
}

cleanup_test_preferences() {
  local prefix="${PUREPT_TEST_DEFAULTS_PREFIX:-}"
  [[ -n "${prefix}" ]] || return 0

  local prefs_dir="${HOME}/Library/Preferences"
  [[ -d "${prefs_dir}" ]] || return 0

  local plist
  for plist in "${prefs_dir}/${prefix}."*.plist; do
    [[ -e "${plist}" ]] || continue
    rm -f "${plist}"
  done
}

cleanup_on_exit() {
  cleanup_integration_daemons
  cleanup_test_preferences
}

resolve_compatible_sdk() {
  local active_sdk=""
  active_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
  local candidate
  for candidate in \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX14.4.sdk" \
    "${active_sdk}"; do
    if [[ -n "${candidate}" && -d "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  err "No usable macOS SDK found."
  return 1
}

resolve_host_arch() {
  case "$(uname -m)" in
    arm64|x86_64)
      uname -m
      ;;
    *)
      echo "arm64"
      ;;
  esac
}

find_transmission_daemon() {
  if [[ -n "${PUREPT_TRANSMISSION_DAEMON:-}" ]] \
    && [[ -x "${PUREPT_TRANSMISSION_DAEMON}" ]]; then
    echo "${PUREPT_TRANSMISSION_DAEMON}"
    return 0
  fi

  local resolved
  if resolved="$(command -v transmission-daemon 2>/dev/null)" \
    && [[ -x "${resolved}" ]]; then
    echo "${resolved}"
    return 0
  fi

  local candidate
  for candidate in \
    "/opt/homebrew/bin/transmission-daemon" \
    "/usr/local/bin/transmission-daemon" \
    "/opt/local/bin/transmission-daemon"; do
    if [[ -x "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

require_transmission_daemon() {
  local daemon_bin
  if ! daemon_bin="$(find_transmission_daemon)"; then
    err "transmission-daemon not found."
    err "Install with: brew install transmission-cli"
    err "Or set PUREPT_TRANSMISSION_DAEMON=/path/to/transmission-daemon"
    return 1
  fi
  echo "==> Using transmission-daemon: ${daemon_bin}"
}

find_qbittorrent_daemon() {
  if [[ -n "${PUREPT_QBITTORRENT_DAEMON:-}" ]] \
    && [[ -f "${PUREPT_QBITTORRENT_DAEMON}" ]] \
    && [[ -x "${PUREPT_QBITTORRENT_DAEMON}" ]]; then
    echo "${PUREPT_QBITTORRENT_DAEMON}"
    return 0
  fi

  local resolved
  if resolved="$(command -v qbittorrent-nox 2>/dev/null)" \
    && [[ -f "${resolved}" && -x "${resolved}" ]]; then
    echo "${resolved}"
    return 0
  fi

  local -a candidates=(
    "/opt/homebrew/bin/qbittorrent-nox"
    "/usr/local/bin/qbittorrent-nox"
    "/opt/local/bin/qbittorrent-nox"
    "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent"
    "/Applications/qBittorrent.app/Contents/MacOS/qbittorrent"
  )
  if [[ -n "${HOME:-}" ]]; then
    candidates+=(
      "${HOME}/Applications/qbittorrent.app/Contents/MacOS/qbittorrent"
      "${HOME}/Applications/qBittorrent.app/Contents/MacOS/qbittorrent"
    )
  fi

  local candidate
  for candidate in "${candidates[@]}"; do
    if [[ -f "${candidate}" && -x "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

require_qbittorrent_daemon() {
  local daemon_bin
  if ! daemon_bin="$(find_qbittorrent_daemon)"; then
    err "qBittorrent daemon not found."
    err "Install qbittorrent.app in /Applications (or run"
    err "./Scripts/install_qbittorrent.sh), install qbittorrent-nox, or set"
    err "PUREPT_QBITTORRENT_DAEMON=/path/to/qbittorrent."
    return 1
  fi
  echo "==> Using qBittorrent daemon: ${daemon_bin}"
}

resolve_sparkle_framework_dir() {
  local explicit="${PUREPT_SPARKLE_FRAMEWORK:-}"
  if [[ -n "${explicit}" ]]; then
    if [[ -d "${explicit}/Sparkle.framework" ]]; then
      echo "${explicit}"
      return 0
    fi
    if [[ "${explicit}" == *.framework && -d "${explicit}" ]]; then
      dirname "${explicit}"
      return 0
    fi
    if [[ "${explicit}" == *.xcframework && -d "${explicit}" ]]; then
      local slice
      slice="$(
        find "${explicit}" -maxdepth 3 -type d -name "Sparkle.framework" \
          | grep '/macos-' | sort | head -n 1 || true
      )"
      if [[ -n "${slice}" ]]; then
        dirname "${slice}"
        return 0
      fi
    fi
    return 1
  fi

  local artifacts_dir="${PROJECT_DIR}/.build/artifacts"
  if [[ ! -d "${artifacts_dir}" ]]; then
    return 1
  fi
  local found
  found="$(
    find "${artifacts_dir}" -maxdepth 6 -type d -name "Sparkle.framework" \
      | grep '/macos-' | sort | head -n 1 || true
  )"
  if [[ -n "${found}" ]]; then
    dirname "${found}"
    return 0
  fi
  return 1
}

build_fallback_test_runner() {
  local sdk_path="$1"
  local module_name="$2"
  local tests_dir="$3"
  local output_bin="$4"
  local sparkle_fw_dir="${5:-}"
  local link_app_module="${6:-1}"

  local -a test_sources=()
  local file
  while IFS= read -r file; do
    test_sources+=("${file}")
  done < <(find "${tests_dir}" -name '*.swift' | sort)

  local -a link_flags=(-lPurePTCore)
  if [[ "${link_app_module}" == "1" ]]; then
    link_flags=(-lPurePT -lPurePTFoundationModels -lPurePTWidget -lPurePTCore)
  fi

  local -a sparkle_flags=()
  if [[ "${link_app_module}" == "1" && -n "${sparkle_fw_dir}" \
    && -d "${sparkle_fw_dir}" ]]; then
    sparkle_flags+=(
      -F "${sparkle_fw_dir}"
      -Xlinker -rpath -Xlinker "${sparkle_fw_dir}"
    )
  fi

  local host_arch
  host_arch="$(resolve_host_arch)"

  swiftc \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -I "${VERIFY_DIR}" \
    -L "${VERIFY_DIR}" \
    ${link_flags[@]+"${link_flags[@]}"} \
    -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
    -F "${DEV_FW}" \
    -Xlinker -rpath -Xlinker "${DEV_FW}" \
    -Xlinker -rpath -Xlinker "${DEV_LIB}" \
    ${sparkle_flags[@]+"${sparkle_flags[@]}"} \
    -plugin-path "${PLUGIN}" \
    -framework Testing \
    -module-name "${module_name}" \
    "${VERIFY_DIR}/TestMain.swift" \
    "${test_sources[@]}" \
    -o "${output_bin}"
}

run_fallback_tests() {
  local mode="$1"
  local sdk_path
  sdk_path="$(resolve_compatible_sdk)"

  mkdir -p "${VERIFY_DIR}"

  local resource_bundle="${VERIFY_DIR}/PurePT_PurePTCore.bundle"
  mkdir -p "${resource_bundle}"
  cp "${PROJECT_DIR}/Sources/PurePTCore/Resources/Localizable.xcstrings" \
    "${resource_bundle}/Localizable.xcstrings"
  local dict_src
  dict_src="${PROJECT_DIR}/Sources/PurePTCore/Resources/"
  dict_src+="TrackerErrorDictionary.json"
  cp "${dict_src}" "${resource_bundle}/TrackerErrorDictionary.json"

  cat <<'SWIFT' >"${VERIFY_DIR}/TestMain.swift"
import Testing

@main
struct PurePTTestRunner {
  static func main() async {
    await Testing.__swiftPMEntryPoint() as Never
  }
}
SWIFT

  local host_arch
  host_arch="$(resolve_host_arch)"

  local -a core_sources=()
  local file
  while IFS= read -r file; do
    core_sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePTCore" -name '*.swift' | sort)

  swiftc \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -enable-testing \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -module-name PurePTCore \
    -Xlinker -install_name -Xlinker @rpath/libPurePTCore.dylib \
    -emit-module-path "${VERIFY_DIR}/PurePTCore.swiftmodule" \
    "${core_sources[@]}" \
    -o "${VERIFY_DIR}/libPurePTCore.dylib"

  local -a app_sources=()
  while IFS= read -r file; do
    app_sources+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Sources/PurePT" \
      -name '*.swift' ! -name 'PurePTApp.swift' | sort
  )

  local -a fm_sources=()
  while IFS= read -r file; do
    fm_sources+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Sources/PurePTFoundationModels" -name '*.swift' | sort
  )

  swiftc \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -enable-testing \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -module-name PurePTFoundationModels \
    -I "${VERIFY_DIR}" \
    -L "${VERIFY_DIR}" \
    -lPurePTCore \
    -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
    -Xlinker -install_name -Xlinker @rpath/libPurePTFoundationModels.dylib \
    -emit-module-path "${VERIFY_DIR}/PurePTFoundationModels.swiftmodule" \
    "${fm_sources[@]}" \
    -o "${VERIFY_DIR}/libPurePTFoundationModels.dylib"

  local sparkle_fw_dir=""
  sparkle_fw_dir="$(resolve_sparkle_framework_dir || true)"
  local -a sparkle_lib_flags=()
  if [[ -n "${sparkle_fw_dir}" && -d "${sparkle_fw_dir}" ]]; then
    sparkle_lib_flags+=(
      -F "${sparkle_fw_dir}"
      -framework Sparkle
      -Xlinker -rpath -Xlinker "${sparkle_fw_dir}"
    )
  fi

  swiftc \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -enable-testing \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -module-name PurePT \
    -I "${VERIFY_DIR}" \
    -L "${VERIFY_DIR}" \
    -lPurePTFoundationModels \
    -lPurePTCore \
    -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
    ${sparkle_lib_flags[@]+"${sparkle_lib_flags[@]}"} \
    -Xlinker -install_name -Xlinker @rpath/libPurePT.dylib \
    -emit-module-path "${VERIFY_DIR}/PurePT.swiftmodule" \
    "${app_sources[@]}" \
    -o "${VERIFY_DIR}/libPurePT.dylib"

  local -a widget_sources=()
  while IFS= read -r file; do
    widget_sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePTWidget" -name '*.swift' | sort)

  swiftc \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -enable-testing \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -module-name PurePTWidget \
    -I "${VERIFY_DIR}" \
    -L "${VERIFY_DIR}" \
    -lPurePTFoundationModels \
    -lPurePTCore \
    -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
    -Xlinker -install_name -Xlinker @rpath/libPurePTWidget.dylib \
    -emit-module-path "${VERIFY_DIR}/PurePTWidget.swiftmodule" \
    "${widget_sources[@]}" \
    -o "${VERIFY_DIR}/libPurePTWidget.dylib"

  if [[ "${mode}" != "integration-only" ]]; then
    verify_widget_extension_entrypoint "${VERIFY_DIR}" "${sdk_path}"
    echo "==> Verifying purept CLI & purept-mcp compilation (swiftc)..."
    local helper_entry helper_bin helper_mod helper_src_dir
    for helper_entry in \
      "purept:PurePTCLI:Sources/PurePTCLI" \
      "purept-mcp:PurePTMCP:Sources/PurePTMCP"; do
      helper_bin="${helper_entry%%:*}"
      local rest="${helper_entry#*:}"
      helper_mod="${rest%%:*}"
      helper_src_dir="${PROJECT_DIR}/${rest#*:}"
      local -a helper_files=()
      while IFS= read -r file; do
        helper_files+=("${file}")
      done < <(find "${helper_src_dir}" -name '*.swift' | sort)
      swiftc \
        -target "${host_arch}-apple-macosx14.0" \
        -sdk "${sdk_path}" \
        -swift-version 6 \
        -parse-as-library \
        -I "${VERIFY_DIR}" \
        -L "${VERIFY_DIR}" \
        -lPurePTCore \
        -Xlinker -rpath -Xlinker "${VERIFY_DIR}" \
        -module-name "${helper_mod}" \
        "${helper_files[@]}" \
        -o "${VERIFY_DIR}/${helper_bin}"
    done
    echo "==> Running PurePTCoreTests (swiftc fallback)..."
    build_fallback_test_runner \
      "${sdk_path}" \
      "PurePTCoreTests" \
      "${PROJECT_DIR}/Tests/PurePTCoreTests" \
      "${VERIFY_DIR}/PurePTCoreTestRunner" \
      "" \
      0
    PUREPT_CLI_BIN="${VERIFY_DIR}/purept" \
      PUREPT_REQUIRE_CLI_E2E=1 \
      "${VERIFY_DIR}/PurePTCoreTestRunner"

    echo "==> Running PurePTTests (swiftc fallback)..."
    build_fallback_test_runner \
      "${sdk_path}" \
      "PurePTTests" \
      "${PROJECT_DIR}/Tests/PurePTTests" \
      "${VERIFY_DIR}/PurePTTestRunner" \
      "${sparkle_fw_dir}" \
      1
    "${VERIFY_DIR}/PurePTTestRunner"
  fi

  if [[ "${mode}" != "unit-only" ]]; then
    echo "==> Running PurePTIntegrationTests (swiftc fallback)..."
    build_fallback_test_runner \
      "${sdk_path}" \
      "PurePTIntegrationTests" \
      "${PROJECT_DIR}/Tests/PurePTIntegrationTests" \
      "${VERIFY_DIR}/PurePTIntegrationTestRunner" \
      "${sparkle_fw_dir}" \
      1
    "${VERIFY_DIR}/PurePTIntegrationTestRunner"
  fi
}

verify_widget_extension_entrypoint() {
  local module_dir="$1"
  local sdk_path="${2:-}"
  if [[ -z "${sdk_path}" ]]; then
    sdk_path="$(resolve_compatible_sdk)"
  fi

  local host_arch
  host_arch="$(resolve_host_arch)"
  local entry_swift
  entry_swift="${PROJECT_DIR}/Extensions/Widget/"
  entry_swift+="PurePTWidgetExtensionMain.swift"

  local -a include_flags=(-I "${module_dir}")
  if [[ -d "${module_dir}/Modules" ]]; then
    include_flags+=(-I "${module_dir}/Modules")
  fi

  echo "==> Typechecking PurePTWidgetExtensionMain.swift..."
  swiftc \
    -typecheck \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -application-extension \
    -parse-as-library \
    ${include_flags[@]+"${include_flags[@]}"} \
    "${entry_swift}"
}

is_clt_developer_dir() {
  local clt_dev="${1:-${CLT_DEV}}"
  local dev_dir=""
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  dev_dir="${dev_dir%/}"
  [[ -n "${dev_dir}" && "${dev_dir}" == "${clt_dev%/}" ]]
}

has_clt_swift_testing() {
  local dev_fw="${1:-${DEV_FW}}"
  local dev_lib="${2:-${DEV_LIB}}"
  local plugin="${3:-${PLUGIN}}"
  [[ -d "${dev_fw}/Testing.framework" \
    && -e "${dev_fw}/Testing.framework/Testing" \
    && -d "${dev_lib}" \
    && -d "${plugin}" ]]
}

has_swift_test_execution_marker() {
  local log_file="$1"
  local test_run_re="Test run (started|with)|Executed [0-9]+ tests?"
  test_run_re="${test_run_re}|✘ Test |Expectation failed:"
  grep -qE "${test_run_re}" "${log_file}"
}

has_only_missing_testing_errors() {
  # SwiftPM wraps compiler diagnostics in driver and fatalError summaries.
  # The direct runner skips some targets, so preserve any other errors.
  awk -v missing="error: no such module 'Testing'" '
    /^error: (emit-module|compile) command failed with exit code / { next }
    /^error: fatalError$/ { next }
    /(^|:[[:space:]]+)error:/ {
      # Match Tests/<target>Tests/<file>, not a Tests ancestor of the repo.
      sub(/^(.*\/)?Tests\/[^\/:]+Tests\/[^\/:]+\.swift:[0-9]+:[0-9]+: +/, "")
      sub(/^[^\/:]*Test[^\/:]*\.swift:[0-9]+:[0-9]+: +/, "")
      if ($0 == missing) found = 1
      else other = 1
    }
    END { exit !(found && !other) }
  ' "$1"
}

is_clt_missing_swift_testing_failure() {
  local log_file="$1"
  local clt_dev="${2:-${CLT_DEV}}"
  local dev_fw="${3:-${DEV_FW}}"
  local dev_lib="${4:-${DEV_LIB}}"
  local plugin="${5:-${PLUGIN}}"
  if has_swift_test_execution_marker "${log_file}"; then
    return 1
  fi
  has_only_missing_testing_errors "${log_file}" \
    && is_clt_developer_dir "${clt_dev}" \
    && has_clt_swift_testing "${dev_fw}" "${dev_lib}" "${plugin}"
}

is_swiftpm_toolchain_failure() {
  local log_file="$1"
  local phase="${2:-test}"
  local clt_dev="${3:-${CLT_DEV}}"
  local dev_fw="${4:-${DEV_FW}}"
  local dev_lib="${5:-${DEV_LIB}}"
  local plugin="${6:-${PLUGIN}}"
  if has_swift_test_execution_marker "${log_file}"; then
    return 1
  fi
  local pattern="PackageDescription|SwiftUIMacros|Invalid manifest"
  pattern="${pattern}|manifest parse|unable to load standard library"
  if grep -qE "${pattern}" "${log_file}"; then
    return 0
  fi
  if [[ "${phase}" == "test" ]]; then
    is_clt_missing_swift_testing_failure \
      "${log_file}" "${clt_dev}" "${dev_fw}" "${dev_lib}" "${plugin}"
    return $?
  fi
  return 1
}

resolve_test_targets() {
  local mode="${1:-all}"
  case "${mode}" in
    unit-only)
      printf '%s\n' "PurePTCoreTests" "PurePTTests"
      ;;
    integration-only)
      printf '%s\n' "PurePTIntegrationTests"
      ;;
    all)
      printf '%s\n' "PurePTCoreTests" "PurePTTests" "PurePTIntegrationTests"
      ;;
    *)
      err "Unknown test mode: ${mode}"
      return 2
      ;;
  esac
}

main() {
  export PUREPT_IT_PREFIX="purept-it-$$"
  export PUREPT_TEST_DEFAULTS_PREFIX="com.purept.tests.run-$$"
  trap cleanup_on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  local mode="all"
  local require_integration=0
  local require_qbit_integration=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --require-integration)
        require_integration=1
        shift
        ;;
      --require-qbittorrent-integration)
        require_qbit_integration=1
        shift
        ;;
      --unit-only)
        if [[ "${mode}" == "integration-only" ]]; then
          err "--unit-only cannot be combined with --integration-only."
          exit 2
        fi
        mode="unit-only"
        shift
        ;;
      --integration-only)
        if [[ "${mode}" == "unit-only" ]]; then
          err "--integration-only cannot be combined with --unit-only."
          exit 2
        fi
        mode="integration-only"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown argument: $1"
        usage >&2
        exit 2
        ;;
    esac
  done

  if [[ "${mode}" == "unit-only" ]]; then
    if [[ "${require_integration}" -eq 1 ]] \
      || [[ "${require_qbit_integration}" -eq 1 ]]; then
      err "--unit-only cannot be combined with --require-*integration."
      exit 2
    fi
    export PUREPT_SKIP_INTEGRATION=1
    unset PUREPT_REQUIRE_INTEGRATION || true
    unset PUREPT_REQUIRE_QBITTORRENT_INTEGRATION || true
  else
    if [[ "${mode}" == "integration-only" ]] \
      || [[ "${require_integration}" -eq 1 ]]; then
      require_transmission_daemon
      export PUREPT_REQUIRE_INTEGRATION=1
      unset PUREPT_SKIP_INTEGRATION || true
    fi
    if [[ "${require_qbit_integration}" -eq 1 ]]; then
      require_qbittorrent_daemon
      export PUREPT_REQUIRE_QBITTORRENT_INTEGRATION=1
      unset PUREPT_SKIP_INTEGRATION || true
    fi
  fi

  mkdir -p "${PROJECT_DIR}/.build"
  local log_file="${PROJECT_DIR}/.build/swift-test.log"
  local build_log="${PROJECT_DIR}/.build/swift-test-build.log"
  local target_log="${PROJECT_DIR}/.build/swift-test-target.log"

  local -a swift_test_env=()
  if [[ "${mode}" != "integration-only" ]]; then
    if (cd "${PROJECT_DIR}" && swift build --product purept-cli \
      2>&1 | tee "${log_file}"); then
      local spm_cli_bin_dir
      spm_cli_bin_dir="$(cd "${PROJECT_DIR}" && swift build --show-bin-path)"
      swift_test_env=(
        "PUREPT_CLI_BIN=${spm_cli_bin_dir}/purept-cli"
        "PUREPT_REQUIRE_CLI_E2E=1"
      )
    elif ! is_swiftpm_toolchain_failure "${log_file}" "build"; then
      err "SwiftPM purept-cli build failed (see ${log_file})."
      return 1
    else
      err "SwiftPM manifest build failed; falling back to direct swiftc..."
      run_fallback_tests "${mode}"
      return $?
    fi
  fi

  if ! (cd "${PROJECT_DIR}" && swift build --build-tests \
    2>&1 | tee "${build_log}"); then
    cp "${build_log}" "${log_file}"
    if ! is_swiftpm_toolchain_failure "${build_log}" "test"; then
      err "SwiftPM test build failed (see ${log_file})."
      return 1
    fi
    if is_clt_missing_swift_testing_failure "${build_log}"; then
      err "SwiftPM cannot find 'Testing' on Command Line Tools;" \
        "falling back to direct swiftc..."
    else
      err "SwiftPM manifest test failed; falling back to direct swiftc..."
    fi
    run_fallback_tests "${mode}"
    return $?
  fi

  cp "${build_log}" "${log_file}"
  local -a targets=()
  local target=""
  while IFS= read -r target; do
    [[ -n "${target}" ]] && targets+=("${target}")
  done < <(resolve_test_targets "${mode}")

  for target in ${targets[@]+"${targets[@]}"}; do
    echo "==> Running ${target}..."
    if ! (
      cd "${PROJECT_DIR}" && \
      env ${swift_test_env[@]+"${swift_test_env[@]}"} \
        swift test --skip-build --filter "^${target}\\." \
        2>&1 | tee "${target_log}"
    ); then
      cat "${target_log}" >>"${log_file}"
      if ! is_swiftpm_toolchain_failure "${target_log}" "test"; then
        err "SwiftPM test run failed for ${target} (see ${log_file})."
        return 1
      fi
      if is_clt_missing_swift_testing_failure "${target_log}"; then
        err "SwiftPM cannot find 'Testing' on Command Line Tools;" \
          "falling back to direct swiftc..."
      else
        err "SwiftPM manifest test failed; falling back to direct swiftc..."
      fi
      run_fallback_tests "${mode}"
      return $?
    fi
    cat "${target_log}" >>"${log_file}"
  done

  if [[ "${mode}" != "integration-only" ]]; then
    local spm_bin_dir
    local active_sdk=""
    spm_bin_dir="$(cd "${PROJECT_DIR}" && swift build --show-bin-path)"
    active_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
    verify_widget_extension_entrypoint "${spm_bin_dir}" "${active_sdk}"
  fi
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
