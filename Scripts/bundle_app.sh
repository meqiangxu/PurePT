#!/usr/bin/env bash
#
# Builds the release PurePT binary and packages it into a runnable macOS .app
# bundle with Info.plist, generated AppIcon.icns, and code signing.
#
# Usage:
#   ./Scripts/bundle_app.sh [options] [output_app_path]
#
# Options:
#   --version <semver>             CFBundleShortVersionString
#   --build <num>                  CFBundleVersion
#   --arch <arch>                  arm64 | x86_64 | universal
#   --sign-identity <id>           Signing identity
#   --team-id <id>                 Apple Developer Team ID (10-char)
#   --app-group <id>               Explicit App Group identifier
#   --entitlements <path>          Host app entitlements plist/template
#   --widget-entitlements <path>   Widget extension entitlements plist
#   --host-provision-profile <p>   Host app Developer ID provisioning profile
#   --widget-provision-profile <p> Widget Developer ID provisioning profile
#   --embed-widget-extension       Build and embed PurePTWidgetExtension.appex
#   --embed-quicklook-extension    Build and embed Quick Look preview .appex
#   --output <path>                Output .app path
#   --require-appintents           Fail if appintentsmetadataprocessor missing
#   --sparkle-framework <path>     Sparkle.framework or .xcframework path
#   --sparkle-feed-url <url>       HTTPS SUFeedURL for Sparkle appcast
#   --sparkle-public-ed-key <key>  32-byte base64 SUPublicEDKey
#   --require-sparkle              Fail if Sparkle.framework cannot be embedded
#   -h, --help                     Show help

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly APP_NAME="PurePT"
readonly BUILD_DIR="${PROJECT_DIR}/.build/bundle"
DEFAULT_SPARKLE_FEED_URL="https://github.com/meqiangxu/PurePT"
DEFAULT_SPARKLE_FEED_URL="${DEFAULT_SPARKLE_FEED_URL}/releases/latest/download"
DEFAULT_SPARKLE_FEED_URL="${DEFAULT_SPARKLE_FEED_URL}/appcast.xml"
readonly DEFAULT_SPARKLE_FEED_URL

RESOLVED_SDK_PATH=""
SPARKLE_FRAMEWORK_SEARCH_DIR=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

strip_trailing_slashes() {
  local path="$1"
  while [[ "${path}" != "/" && "${path}" == */ ]]; do
    path="${path%/}"
  done
  printf '%s\n' "${path}"
}

validate_output_app_path() {
  local path="$1"
  if [[ -z "${path}" || "${path}" == "/" || "${path}" == "." \
    || "${path}" == ".." ]]; then
    err "Invalid --output path '${path}'. Must be a *.app bundle path."
    return 1
  fi
  if [[ "${path}" != *.app || "$(basename "${path}")" == ".app" ]]; then
    err "Invalid --output path '${path}'. Must end with '.app'."
    return 1
  fi
}

usage() {
  cat <<EOF
Usage: $0 [options] [output_app_path]

Options:
  --version <semver>             Bundle short version (default: 2.6.0)
  --build <num>                  Bundle build number (default: 1)
  --arch <arch>                  arm64 | x86_64 | universal (default: arm64)
  --sign-identity <id>           Developer ID identity (default: ad-hoc)
  --team-id <id>                 Apple Developer Team ID for entitlements
  --app-group <id>               Explicit App Group identifier override
  --entitlements <path>          Host app entitlements plist or template
  --widget-entitlements <path>   Widget extension entitlements plist
  --host-provision-profile <p>   Host app Developer ID provisioning profile
  --widget-provision-profile <p> Widget Developer ID provisioning profile
  --embed-widget-extension       Build and embed PurePTWidgetExtension.appex
  --embed-quicklook-extension    Build and embed Quick Look preview .appex
  --output <path>                Output .app bundle path
  --require-appintents           Fail if appintentsmetadataprocessor missing
  --sparkle-framework <path>     Sparkle.framework or .xcframework path
  --sparkle-feed-url <url>       HTTPS SUFeedURL for Sparkle appcast
  --sparkle-public-ed-key <key>  32-byte base64 SUPublicEDKey
  --require-sparkle              Fail if Sparkle.framework cannot be embedded
  -h, --help                     Show this help message
EOF
}

validate_sparkle_feed_url() {
  local url="$1"
  local pattern='^https://[^/:@[:space:]?#]+(:443)?(/.*)?$'
  if [[ -z "${url}" ]] || printf '%s' "${url}" | LC_ALL=C grep -q '[[:cntrl:]]'
  then
    err "Invalid --sparkle-feed-url: empty or contains control characters."
    return 1
  fi
  if [[ ! "${url}" =~ ${pattern} ]]; then
    err "Invalid --sparkle-feed-url '${url}'. Expected https:// URL."
    return 1
  fi
}

validate_sparkle_public_ed_key() {
  local key="$1"
  if [[ -z "${key}" ]]; then
    return 0
  fi
  local pattern='^[A-Za-z0-9+/]+=*$'
  if [[ ! "${key}" =~ ${pattern} ]]; then
    err "Invalid --sparkle-public-ed-key: malformed base64."
    return 1
  fi
  local decoded_bytes
  if ! decoded_bytes="$(
    printf '%s' "${key}" | base64 --decode 2>/dev/null | wc -c | tr -d ' '
  )"; then
    err "Invalid --sparkle-public-ed-key: base64 decode failed."
    return 1
  fi
  if [[ "${decoded_bytes}" -ne 32 ]]; then
    err "Invalid --sparkle-public-ed-key: expected 32 decoded bytes, got" \
      "${decoded_bytes}."
    return 1
  fi
}

xml_escape() {
  local raw="$1"
  raw="${raw//&/&amp;}"
  raw="${raw//</&lt;}"
  raw="${raw//>/&gt;}"
  raw="${raw//\"/&quot;}"
  raw="${raw//\'/&apos;}"
  printf '%s' "${raw}"
}

normalize_sparkle_framework_path() {
  local raw_path="$1"
  [[ -n "${raw_path}" ]] || return 1
  raw_path="$(strip_trailing_slashes "${raw_path}")"
  if [[ "${raw_path}" == *.xcframework && -d "${raw_path}" ]]; then
    local candidate=""
    candidate="$(
      find "${raw_path}" -maxdepth 2 -type d -name "Sparkle.framework" \
        2>/dev/null | grep '/macos-' | sort | head -n 1 || true
    )"
    if [[ -n "${candidate}" && -d "${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
    return 1
  fi
  if [[ "${raw_path}" == *.framework && -d "${raw_path}" ]]; then
    printf '%s\n' "${raw_path}"
    return 0
  fi
  return 1
}

resolve_sparkle_framework() {
  local explicit_path="$1"
  local binary_path="${2:-}"

  if [[ -n "${explicit_path}" ]]; then
    if ! normalize_sparkle_framework_path "${explicit_path}"; then
      err "Invalid --sparkle-framework path: ${explicit_path}"
      return 1
    fi
    return 0
  fi

  if [[ -n "${binary_path}" ]]; then
    local adjacent_fw
    adjacent_fw="$(dirname "${binary_path}")/Sparkle.framework"
    if [[ -d "${adjacent_fw}" ]]; then
      printf '%s\n' "${adjacent_fw}"
      return 0
    fi
  fi

  if [[ -d "${PROJECT_DIR}/.build/artifacts" ]]; then
    local artifact_fw=""
    artifact_fw="$(
      find "${PROJECT_DIR}/.build/artifacts" -maxdepth 6 -type d \
        -name "Sparkle.framework" 2>/dev/null | grep '/macos-' \
        | sort | head -n 1 || true
    )"
    if [[ -n "${artifact_fw}" && -d "${artifact_fw}" ]]; then
      printf '%s\n' "${artifact_fw}"
      return 0
    fi
  fi

  return 1
}

validate_version() {
  local version="$1"
  local LC_ALL=C
  local num='(0|[1-9][0-9]*)'
  local pre="(${num}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
  local pattern="^${num}\\.${num}\\.${num}(-${pre}(\\.${pre})*)?\$"
  if [[ ! "${version}" =~ ${pattern} ]]; then
    err "Invalid --version '${version}'. Expected SemVer (e.g. 2.6.0)."
    return 1
  fi

  # SemanticVersion stores only the three core components as Swift Int.
  # Compare decimal strings so shell arithmetic cannot wrap large inputs.
  local major minor patch part
  IFS=. read -r major minor patch <<<"${version%%-*}"
  for part in "${major}" "${minor}" "${patch}"; do
    if [[ ${#part} -gt 19 || \
      ( ${#part} -eq 19 && "${part}" > 9223372036854775807 ) ]]; then
      err "Invalid --version '${version}'. Component exceeds Swift Int.max."
      return 1
    fi
  done
}

validate_build_number() {
  local build_number="$1"
  local pattern='^[0-9]+(\.[0-9]+)*$'
  if [[ ! "${build_number}" =~ ${pattern} ]]; then
    err "Invalid --build '${build_number}'. Expected numeric build version."
    return 1
  fi
}

validate_arch() {
  local arch="$1"
  case "${arch}" in
    arm64|x86_64|universal)
      return 0
      ;;
    *)
      err "Invalid --arch '${arch}'. Expected arm64, x86_64, or universal."
      return 1
      ;;
  esac
}

sdk_supports_swiftui() {
  local sdk_path="$1"
  local probe_dir
  probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/purept-sdk-probe.XXXXXX")"
  local probe_file="${probe_dir}/probe.swift"
  cat <<'SWIFT' >"${probe_file}"
import SwiftUI
struct ProbeView: View {
  @State private var value = 0
  var body: some View { EmptyView() }
}
SWIFT

  local host_arch
  host_arch="$(uname -m)"
  local status=0
  swiftc \
    -typecheck \
    -target "${host_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    "${probe_file}" >/dev/null 2>&1 || status=$?
  rm -rf "${probe_dir}"
  return "${status}"
}

resolve_compatible_sdk() {
  if [[ -n "${RESOLVED_SDK_PATH}" && -d "${RESOLVED_SDK_PATH}" ]]; then
    printf '%s\n' "${RESOLVED_SDK_PATH}"
    return 0
  fi

  local macos_sdk=""
  macos_sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  local active_sdk=""
  active_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"

  local -a candidates=()
  local raw_candidate
  for raw_candidate in \
    "${macos_sdk}" \
    "${active_sdk}" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX14.4.sdk"; do
    [[ -n "${raw_candidate}" && -d "${raw_candidate}" ]] || continue
    local seen=0
    local existing
    for existing in ${candidates[@]+"${candidates[@]}"}; do
      if [[ "${existing}" == "${raw_candidate}" ]]; then
        seen=1
        break
      fi
    done
    if [[ "${seen}" -eq 0 ]]; then
      candidates+=("${raw_candidate}")
    fi
  done

  if [[ "${#candidates[@]}" -eq 0 ]]; then
    err "No usable macOS SDK found."
    return 1
  fi

  local candidate
  for candidate in "${candidates[@]}"; do
    if sdk_supports_swiftui "${candidate}"; then
      RESOLVED_SDK_PATH="${candidate}"
      printf '%s\n' "${candidate}"
      return 0
    fi
  done

  RESOLVED_SDK_PATH="${candidates[0]}"
  printf '%s\n' "${candidates[0]}"
}

ensure_compatible_sdk() {
  if [[ -z "${RESOLVED_SDK_PATH}" || ! -d "${RESOLVED_SDK_PATH}" ]]; then
    RESOLVED_SDK_PATH="$(resolve_compatible_sdk)"
  fi
}

resolve_swiftc_threads() {
  local ncpu=""
  ncpu="$(sysctl -n hw.ncpu 2>/dev/null || true)"
  if [[ "${ncpu}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' "${ncpu}"
  else
    printf '1\n'
  fi
}

resolve_widget_swift_opt() {
  local opt="${PUREPT_WIDGET_SWIFT_OPT:--O}"
  case "${opt}" in
    -O|-Onone)
      printf '%s\n' "${opt}"
      ;;
    *)
      err "Invalid PUREPT_WIDGET_SWIFT_OPT '${opt}'. Expected '-O' or '-Onone'."
      return 2
      ;;
  esac
}

compute_widget_core_fingerprint() {
  local target_arch="$1"
  local sdk_path="$2"
  local opt_flag="$3"

  local compiler_version=""
  compiler_version="$(swiftc --version 2>/dev/null)" || return 1

  local core_src_dir="${PROJECT_DIR}/Sources/PurePTCore"
  if [[ ! -d "${core_src_dir}" ]]; then
    return 1
  fi

  local sdk_settings_hash="absent"
  if [[ -f "${sdk_path}/SDKSettings.plist" ]]; then
    sdk_settings_hash="$(
      shasum -a 256 "${sdk_path}/SDKSettings.plist" 2>/dev/null \
        | awk '{print $1}'
    )" || return 1
    if [[ ! "${sdk_settings_hash}" =~ ^[0-9a-f]{64}$ ]]; then
      return 1
    fi
  fi

  local source_digest=""
  source_digest="$(
    set -o pipefail
    CDPATH="" cd "${core_src_dir}" || exit 1
    local src_list=""
    src_list="$(find . -name '*.swift' -type f | LC_ALL=C sort)" || exit 1
    [[ -n "${src_list}" ]] || exit 1
    local -a src_files=()
    local rel=""
    while IFS= read -r rel; do
      [[ -n "${rel}" ]] && src_files+=("${rel}")
    done < <(printf '%s\n' "${src_list}")
    [[ "${#src_files[@]}" -gt 0 ]] || exit 1
    shasum -a 256 ${src_files[@]+"${src_files[@]}"} || exit 1
  )" || return 1

  local fingerprint=""
  fingerprint="$(
    set -o pipefail
    {
      printf 'arch=%s\ntarget=macosx14.0\nswift_version=6\n' "${target_arch}"
      printf 'app_extension=1\nopt=%s\nsdk=%s\n' "${opt_flag}" "${sdk_path}"
      printf 'sdk_settings=%s\n' "${sdk_settings_hash}"
      printf 'swiftc=%s\n' "${compiler_version}"
      printf '%s\n' "${source_digest}"
    } | shasum -a 256 | awk '{print $1}'
  )" || return 1

  if [[ ! "${fingerprint}" =~ ^[0-9a-f]{64}$ ]]; then
    return 1
  fi
  printf '%s\n' "${fingerprint}"
}

compile_swiftc_core_arch() {
  local target_arch="$1"
  local sdk_path="$2"
  local app_ext_mode="${3:-0}"

  local jobs
  jobs="$(resolve_swiftc_threads)"
  local opt_flag="-O"
  local core_dir="${BUILD_DIR}/purept-core-${target_arch}"
  local -a ext_flags=()
  local core_fingerprint=""
  local fingerprint_file=""
  if [[ "${app_ext_mode}" -eq 1 ]]; then
    opt_flag="$(resolve_widget_swift_opt)" || return $?
    if [[ "${opt_flag}" == "-Onone" ]]; then
      core_dir="${BUILD_DIR}/purept-core-appex-onone-${target_arch}"
    else
      core_dir="${BUILD_DIR}/purept-core-appex-${target_arch}"
    fi
    ext_flags+=(-application-extension)
    fingerprint_file="${core_dir}/.purept-core.fingerprint"
    rm -f "${fingerprint_file}"
    if ! core_fingerprint="$(
      compute_widget_core_fingerprint \
        "${target_arch}" "${sdk_path}" "${opt_flag}"
    )"; then
      err "Warning: unable to compute widget PurePTCore fingerprint."
      core_fingerprint=""
    fi
  fi
  local core_lib="${core_dir}/libPurePTCore.a"
  mkdir -p "${core_dir}"

  local -a core_sources=()
  local file
  while IFS= read -r file; do
    core_sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePTCore" -name '*.swift' | sort)

  swiftc \
    "${opt_flag}" \
    -num-threads "${jobs}" \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    ${ext_flags[@]+"${ext_flags[@]}"} \
    -emit-module \
    -emit-library \
    -static \
    -module-name PurePTCore \
    -emit-module-path "${core_dir}/PurePTCore.swiftmodule" \
    "${core_sources[@]}" \
    -o "${core_lib}" || return 1

  if [[ "${app_ext_mode}" -eq 1 && -n "${core_fingerprint}" ]]; then
    local fp_tmp=""
    if fp_tmp="$(mktemp "${fingerprint_file}.$$.XXXXXX")"; then
      if printf '%s\n' "${core_fingerprint}" >"${fp_tmp}" \
        && mv -f "${fp_tmp}" "${fingerprint_file}"; then
        :
      else
        rm -f "${fp_tmp}" 2>/dev/null || true
        err "Warning: failed to persist widget PurePTCore fingerprint."
      fi
    else
      err "Warning: failed to persist widget PurePTCore fingerprint."
    fi
  fi
}

compile_swiftc_foundation_models_arch() {
  local target_arch="$1"
  local sdk_path="$2"

  local jobs
  jobs="$(resolve_swiftc_threads)"
  local core_dir="${BUILD_DIR}/purept-core-${target_arch}"
  local fm_dir="${BUILD_DIR}/purept-foundation-models-${target_arch}"
  local fm_lib="${fm_dir}/libPurePTFoundationModels.a"
  mkdir -p "${fm_dir}"

  local -a fm_sources=()
  local file
  while IFS= read -r file; do
    fm_sources+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Sources/PurePTFoundationModels" \
      -name '*.swift' | sort
  )
  if [[ "${#fm_sources[@]}" -eq 0 ]]; then
    err "No Swift sources found in Sources/PurePTFoundationModels."
    return 1
  fi

  swiftc \
    -O \
    -num-threads "${jobs}" \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -I "${core_dir}" \
    -emit-module \
    -emit-library \
    -static \
    -module-name PurePTFoundationModels \
    -emit-module-path "${fm_dir}/PurePTFoundationModels.swiftmodule" \
    "${fm_sources[@]}" \
    -o "${fm_lib}" || return 1
}

compile_swiftc_arch() {
  local target_arch="$1"
  local sdk_path="$2"
  local output_bin="$3"
  shift 3
  local -a sources=("$@")

  compile_swiftc_core_arch "${target_arch}" "${sdk_path}"
  compile_swiftc_foundation_models_arch "${target_arch}" "${sdk_path}"

  local core_dir="${BUILD_DIR}/purept-core-${target_arch}"
  local core_lib="${core_dir}/libPurePTCore.a"
  local fm_dir="${BUILD_DIR}/purept-foundation-models-${target_arch}"
  local fm_lib="${fm_dir}/libPurePTFoundationModels.a"

  local -a framework_flags=()
  if [[ -n "${SPARKLE_FRAMEWORK_SEARCH_DIR}" \
    && -d "${SPARKLE_FRAMEWORK_SEARCH_DIR}" ]]; then
    framework_flags=(
      -F "${SPARKLE_FRAMEWORK_SEARCH_DIR}"
      -framework Sparkle
      -Xlinker -rpath
      -Xlinker "@executable_path/../Frameworks"
    )
  fi

  swiftc \
    -O \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -I "${core_dir}" \
    -I "${fm_dir}" \
    -Xlinker -dead_strip \
    -module-name "${APP_NAME}" \
    ${framework_flags[@]+"${framework_flags[@]}"} \
    "${sources[@]}" \
    "${fm_lib}" \
    "${core_lib}" \
    -o "${output_bin}"
}

write_helper_info_plist() {
  local plist_path="$1"
  local bundle_id="$2"
  local bundle_name="$3"
  local version="$4"
  local build_number="$5"

  local esc_id esc_name esc_version esc_build
  esc_id="$(xml_escape "${bundle_id}")"
  esc_name="$(xml_escape "${bundle_name}")"
  esc_version="$(xml_escape "${version}")"
  esc_build="$(xml_escape "${build_number}")"

  mkdir -p "$(dirname "${plist_path}")" || return 1
  cat <<PLIST >"${plist_path}" || return 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>${esc_id}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${esc_name}</string>
  <key>CFBundleShortVersionString</key>
  <string>${esc_version}</string>
  <key>CFBundleVersion</key>
  <string>${esc_build}</string>
</dict>
</plist>
PLIST

  plutil -lint "${plist_path}" >/dev/null
}

compile_swiftc_helper_arch() {
  local helper_module="$1"
  local source_dir="$2"
  local target_arch="$3"
  local sdk_path="$4"
  local output_bin="$5"
  local helper_plist="$6"

  local core_dir="${BUILD_DIR}/purept-core-${target_arch}"
  local core_lib="${core_dir}/libPurePTCore.a"
  local core_mod="${core_dir}/PurePTCore.swiftmodule"
  if [[ ! -f "${core_lib}" || ! -f "${core_mod}" ]]; then
    compile_swiftc_core_arch "${target_arch}" "${sdk_path}" || return 1
  fi

  local -a helper_sources=()
  local file
  while IFS= read -r file; do
    helper_sources+=("${file}")
  done < <(find "${source_dir}" -name '*.swift' | sort)

  swiftc \
    -O \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -I "${core_dir}" \
    -Xlinker -dead_strip \
    -Xlinker -sectcreate \
    -Xlinker __TEXT \
    -Xlinker __info_plist \
    -Xlinker "${helper_plist}" \
    -module-name "${helper_module}" \
    "${helper_sources[@]}" \
    "${core_lib}" \
    -o "${output_bin}"
}

build_helper_with_spm() {
  local spm_product="$1"
  local arch="$2"
  local spm_bin_dir="$3"
  local helper_plist="$4"

  local -a arch_flags=()
  if [[ "${arch}" == "universal" ]]; then
    arch_flags=(--arch arm64 --arch x86_64)
  else
    arch_flags=(--arch "${arch}")
  fi

  local spm_bin="${spm_bin_dir}/${spm_product}"
  rm -f "${spm_bin}" || return 1
  mkdir -p "${BUILD_DIR}" || return 1

  if ! (
    cd "${PROJECT_DIR}" && \
    swift build -c release "${arch_flags[@]}" \
      --product "${spm_product}" \
      -Xlinker -dead_strip \
      -Xlinker -sectcreate \
      -Xlinker __TEXT \
      -Xlinker __info_plist \
      -Xlinker "${helper_plist}" \
      >>"${BUILD_DIR}/swift-build.log" 2>&1
  ); then
    err "SwiftPM build failed for ${spm_product}." \
      "(See ${BUILD_DIR}/swift-build.log for diagnostics.)"
    return 1
  fi

  if [[ ! -x "${spm_bin}" ]]; then
    err "SwiftPM helper binary missing or not executable: ${spm_bin}"
    return 1
  fi

  printf '%s\n' "${spm_bin}"
}

resolve_or_build_helper_binary() {
  local dest_name="$1"
  local spm_product="$2"
  local helper_module="$3"
  local source_dir="$4"
  local arch="$5"
  local main_binary_path="$6"
  local version="$7"
  local build_number="$8"
  local bundle_id="$9"

  local helpers_build_dir="${BUILD_DIR}/helpers"
  # Command substitution can disable errexit. Propagate build failures before
  # returning any path that may still contain a previous release.
  mkdir -p "${helpers_build_dir}" || return 1
  # A fresh linker input forces SwiftPM to relink even for universal builds.
  # Keep the filename independent of potentially long prerelease identifiers.
  local plist_prefix="${helpers_build_dir}/${dest_name}-Info.plist."
  rm -f "${plist_prefix}"* || return 1
  local helper_plist
  helper_plist="$(mktemp "${plist_prefix}XXXXXXXX")" || return 1
  write_helper_info_plist \
    "${helper_plist}" "${bundle_id}" "${dest_name}" \
    "${version}" "${build_number}" || return 1

  if [[ "${main_binary_path}" != "${BUILD_DIR}/${APP_NAME}" ]]; then
    local spm_bin_dir
    spm_bin_dir="$(dirname "${main_binary_path}")"
    build_helper_with_spm \
      "${spm_product}" "${arch}" "${spm_bin_dir}" "${helper_plist}"
    return $?
  fi

  ensure_compatible_sdk || return 1
  local sdk_path="${RESOLVED_SDK_PATH}"
  local output_bin="${helpers_build_dir}/${dest_name}"
  rm -f "${output_bin}" || return 1

  if [[ "${arch}" == "universal" ]]; then
    local arm64_bin="${helpers_build_dir}/${dest_name}-arm64"
    local x86_bin="${helpers_build_dir}/${dest_name}-x86_64"
    rm -f "${arm64_bin}" "${x86_bin}" || return 1
    compile_swiftc_helper_arch \
      "${helper_module}" "${source_dir}" "arm64" "${sdk_path}" \
      "${arm64_bin}" "${helper_plist}" >&2 || return 1
    compile_swiftc_helper_arch \
      "${helper_module}" "${source_dir}" "x86_64" "${sdk_path}" \
      "${x86_bin}" "${helper_plist}" >&2 || return 1
    lipo -create "${arm64_bin}" "${x86_bin}" -output "${output_bin}" || return 1
  else
    compile_swiftc_helper_arch \
      "${helper_module}" "${source_dir}" "${arch}" "${sdk_path}" \
      "${output_bin}" "${helper_plist}" >&2 || return 1
  fi

  printf '%s\n' "${output_bin}"
}

bundle_helper_binaries() {
  local helpers_dir="$1"
  local arch="$2"
  local main_binary_path="$3"
  local version="$4"
  local build_number="$5"

  mkdir -p "${helpers_dir}"

  local entry dest_name spm_product helper_module source_rel bundle_id
  local rest built_helper dest_helper
  for entry in \
    "purept:purept-cli:PurePTCLI:Sources/PurePTCLI:com.purept.app.cli" \
    "purept-mcp:purept-mcp:PurePTMCP:Sources/PurePTMCP:com.purept.app.mcp"; do
    dest_name="${entry%%:*}"
    rest="${entry#*:}"
    spm_product="${rest%%:*}"
    rest="${rest#*:}"
    helper_module="${rest%%:*}"
    rest="${rest#*:}"
    source_rel="${rest%%:*}"
    bundle_id="${rest#*:}"
    built_helper="$(
      resolve_or_build_helper_binary \
        "${dest_name}" "${spm_product}" "${helper_module}" \
        "${PROJECT_DIR}/${source_rel}" "${arch}" "${main_binary_path}" \
        "${version}" "${build_number}" "${bundle_id}"
    )" || return 1
    dest_helper="${helpers_dir}/${dest_name}"
    cp "${built_helper}" "${dest_helper}"
    chmod 755 "${dest_helper}"
    sanitize_binary_rpaths "${dest_helper}" 0
  done
}

compile_swiftc_widget_arch() {
  local target_arch="$1"
  local sdk_path="$2"
  local output_bin="$3"

  local jobs
  jobs="$(resolve_swiftc_threads)"
  local opt_flag
  opt_flag="$(resolve_widget_swift_opt)" || return $?

  local core_dir="${BUILD_DIR}/purept-core-appex-${target_arch}"
  local widget_dir="${BUILD_DIR}/purept-widget-${target_arch}"
  if [[ "${opt_flag}" == "-Onone" ]]; then
    core_dir="${BUILD_DIR}/purept-core-appex-onone-${target_arch}"
    widget_dir="${BUILD_DIR}/purept-widget-onone-${target_arch}"
  fi
  local core_lib="${core_dir}/libPurePTCore.a"
  local core_mod="${core_dir}/PurePTCore.swiftmodule"
  local core_fp_file="${core_dir}/.purept-core.fingerprint"
  local expected_fp=""
  local cached_fp=""
  local needs_core_build=1
  if expected_fp="$(
    compute_widget_core_fingerprint \
      "${target_arch}" "${sdk_path}" "${opt_flag}"
  )"; then
    if [[ -s "${core_lib}" && ( -s "${core_mod}" || -d "${core_mod}" ) \
      && -f "${core_fp_file}" ]]; then
      cached_fp="$(cat "${core_fp_file}" 2>/dev/null || true)"
      if [[ "${cached_fp}" == "${expected_fp}" ]]; then
        needs_core_build=0
      fi
    fi
  fi
  if [[ "${needs_core_build}" -eq 1 ]]; then
    compile_swiftc_core_arch "${target_arch}" "${sdk_path}" 1 || return 1
  fi

  local widget_lib="${widget_dir}/libPurePTWidget.a"
  mkdir -p "${widget_dir}"

  local -a widget_sources=()
  local file
  while IFS= read -r file; do
    widget_sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePTWidget" -name '*.swift' | sort)

  swiftc \
    "${opt_flag}" \
    -num-threads "${jobs}" \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -application-extension \
    -parse-as-library \
    -emit-module \
    -emit-library \
    -static \
    -I "${core_dir}" \
    -module-name PurePTWidget \
    -emit-module-path "${widget_dir}/PurePTWidget.swiftmodule" \
    "${widget_sources[@]}" \
    -o "${widget_lib}"

  local entry_swift
  entry_swift="${PROJECT_DIR}/Extensions/Widget/"
  entry_swift+="PurePTWidgetExtensionMain.swift"

  swiftc \
    "${opt_flag}" \
    -num-threads "${jobs}" \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -application-extension \
    -parse-as-library \
    -I "${core_dir}" \
    -I "${widget_dir}" \
    -Xlinker -dead_strip \
    -Xlinker -e \
    -Xlinker _NSExtensionMain \
    -module-name PurePTWidgetExtension \
    "${entry_swift}" \
    "${widget_lib}" \
    "${core_lib}" \
    -o "${output_bin}"
}

bundle_widget_extension() {
  local plugins_dir="$1"
  local arch="$2"
  local version="$3"
  local build_number="$4"
  local app_group="${5:-}"

  local appex_dir="${plugins_dir}/PurePTWidgetExtension.appex"
  local appex_exec="${appex_dir}/Contents/MacOS/PurePTWidgetExtension"
  local appex_res="${appex_dir}/Contents/Resources"
  local appex_plist="${appex_dir}/Contents/Info.plist"
  local template_plist="${PROJECT_DIR}/Extensions/Widget/Info.plist"

  if [[ ! -f "${template_plist}" ]]; then
    err "Widget Info.plist template not found: ${template_plist}"
    return 1
  fi

  echo "==> Building PurePTWidgetExtension.appex [${arch}]..."
  ensure_compatible_sdk
  local sdk_path="${RESOLVED_SDK_PATH}"

  local widget_build_dir="${BUILD_DIR}/widget"
  mkdir -p "${widget_build_dir}" "$(dirname "${appex_exec}")" "${appex_res}"

  if [[ "${arch}" == "universal" ]]; then
    local arm64_bin="${widget_build_dir}/PurePTWidgetExtension-arm64"
    local x86_bin="${widget_build_dir}/PurePTWidgetExtension-x86_64"
    compile_swiftc_widget_arch "arm64" "${sdk_path}" "${arm64_bin}"
    compile_swiftc_widget_arch "x86_64" "${sdk_path}" "${x86_bin}"
    lipo -create "${arm64_bin}" "${x86_bin}" -output "${appex_exec}"
  else
    compile_swiftc_widget_arch "${arch}" "${sdk_path}" "${appex_exec}"
  fi

  chmod 755 "${appex_exec}"
  sanitize_binary_rpaths "${appex_exec}" 0

  awk '
    {
      gsub(/\$\(EXECUTABLE_NAME\)/, "PurePTWidgetExtension")
      print
    }
  ' "${template_plist}" >"${appex_plist}"

  if grep -Fq '$(' "${appex_plist}"; then
    err "Unresolved Xcode variable in widget Info.plist: ${appex_plist}"
    rm -f "${appex_plist}"
    return 1
  fi

  if command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleShortVersionString ${version}" "${appex_plist}"
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleVersion ${build_number}" "${appex_plist}"
    if [[ -n "${app_group}" ]]; then
      /usr/libexec/PlistBuddy \
        -c "Set :PurePTAppGroupIdentifier ${app_group}" "${appex_plist}" \
        2>/dev/null || \
      /usr/libexec/PlistBuddy \
        -c "Add :PurePTAppGroupIdentifier string ${app_group}" \
        "${appex_plist}"
    fi
  fi

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "${appex_plist}" >/dev/null
  fi

  bundle_localizations "${appex_res}"
}

compile_swiftc_quicklook_arch() {
  local target_arch="$1"
  local sdk_path="$2"
  local output_bin="$3"

  local jobs
  jobs="$(resolve_swiftc_threads)"
  local opt_flag
  opt_flag="$(resolve_widget_swift_opt)" || return $?

  local core_dir="${BUILD_DIR}/purept-core-appex-${target_arch}"
  if [[ "${opt_flag}" == "-Onone" ]]; then
    core_dir="${BUILD_DIR}/purept-core-appex-onone-${target_arch}"
  fi
  local core_lib="${core_dir}/libPurePTCore.a"
  local core_mod="${core_dir}/PurePTCore.swiftmodule"
  local core_fp_file="${core_dir}/.purept-core.fingerprint"
  local expected_fp=""
  local cached_fp=""
  local needs_core_build=1
  if expected_fp="$(
    compute_widget_core_fingerprint \
      "${target_arch}" "${sdk_path}" "${opt_flag}"
  )"; then
    if [[ -s "${core_lib}" && ( -s "${core_mod}" || -d "${core_mod}" ) \
      && -f "${core_fp_file}" ]]; then
      cached_fp="$(cat "${core_fp_file}" 2>/dev/null || true)"
      if [[ "${cached_fp}" == "${expected_fp}" ]]; then
        needs_core_build=0
      fi
    fi
  fi
  if [[ "${needs_core_build}" -eq 1 ]]; then
    compile_swiftc_core_arch "${target_arch}" "${sdk_path}" 1 || return 1
  fi

  local entry_swift
  entry_swift="${PROJECT_DIR}/Extensions/QuickLook/"
  entry_swift+="TorrentPreviewProvider.swift"

  swiftc \
    "${opt_flag}" \
    -num-threads "${jobs}" \
    -target "${target_arch}-apple-macosx14.0" \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -application-extension \
    -parse-as-library \
    -I "${core_dir}" \
    -framework QuickLookUI \
    -framework UniformTypeIdentifiers \
    -Xlinker -dead_strip \
    -Xlinker -e \
    -Xlinker _NSExtensionMain \
    -module-name PurePTQuickLookExtension \
    "${entry_swift}" \
    "${core_lib}" \
    -o "${output_bin}"
}

bundle_quicklook_extension() {
  local plugins_dir="$1"
  local arch="$2"
  local version="$3"
  local build_number="$4"

  local appex_dir="${plugins_dir}/PurePTQuickLookExtension.appex"
  local appex_exec="${appex_dir}/Contents/MacOS/PurePTQuickLookExtension"
  local appex_res="${appex_dir}/Contents/Resources"
  local appex_plist="${appex_dir}/Contents/Info.plist"
  local template_plist="${PROJECT_DIR}/Extensions/QuickLook/Info.plist"
  local ql_entitlements
  ql_entitlements="${PROJECT_DIR}/Extensions/QuickLook/"
  ql_entitlements+="PurePTQuickLook.entitlements"

  if [[ ! -f "${template_plist}" ]]; then
    err "Quick Look Info.plist template not found: ${template_plist}"
    return 1
  fi
  if [[ ! -f "${ql_entitlements}" ]]; then
    err "Quick Look entitlements not found: ${ql_entitlements}"
    return 1
  fi

  echo "==> Building PurePTQuickLookExtension.appex [${arch}]..."
  ensure_compatible_sdk
  local sdk_path="${RESOLVED_SDK_PATH}"

  local ql_build_dir="${BUILD_DIR}/quicklook"
  mkdir -p "${ql_build_dir}" "$(dirname "${appex_exec}")" "${appex_res}"

  if [[ "${arch}" == "universal" ]]; then
    local arm64_bin="${ql_build_dir}/PurePTQuickLookExtension-arm64"
    local x86_bin="${ql_build_dir}/PurePTQuickLookExtension-x86_64"
    compile_swiftc_quicklook_arch "arm64" "${sdk_path}" "${arm64_bin}"
    compile_swiftc_quicklook_arch "x86_64" "${sdk_path}" "${x86_bin}"
    lipo -create "${arm64_bin}" "${x86_bin}" -output "${appex_exec}"
  else
    compile_swiftc_quicklook_arch "${arch}" "${sdk_path}" "${appex_exec}"
  fi

  chmod 755 "${appex_exec}"
  sanitize_binary_rpaths "${appex_exec}" 0

  awk '
    {
      gsub(/\$\(EXECUTABLE_NAME\)/, "PurePTQuickLookExtension")
      gsub(/\$\(PRODUCT_MODULE_NAME\)/, "PurePTQuickLookExtension")
      print
    }
  ' "${template_plist}" >"${appex_plist}"

  if grep -Fq '$(' "${appex_plist}"; then
    err "Unresolved Xcode variable in Quick Look Info.plist: ${appex_plist}"
    rm -f "${appex_plist}"
    return 1
  fi

  if command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleShortVersionString ${version}" "${appex_plist}"
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleVersion ${build_number}" "${appex_plist}"
  fi

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "${appex_plist}" >/dev/null
  fi

  bundle_localizations "${appex_res}"
}

build_release_binary() {
  local arch="$1"
  local bin_dir
  local -a arch_flags=()
  if [[ "${arch}" == "universal" ]]; then
    arch_flags=(--arch arm64 --arch x86_64)
  else
    arch_flags=(--arch "${arch}")
  fi

  mkdir -p "${BUILD_DIR}"

  if (
    cd "${PROJECT_DIR}" && \
    swift build -c release "${arch_flags[@]}" \
      --product "${APP_NAME}" \
      -Xlinker -dead_strip \
      >&2 2>"${BUILD_DIR}/swift-build.log"
  ); then
    bin_dir="$(
      cd "${PROJECT_DIR}" && \
      swift build -c release "${arch_flags[@]}" --show-bin-path
    )"
    echo "${bin_dir}/${APP_NAME}"
    return 0
  fi

  err "SwiftPM manifest build failed; falling back to direct swiftc build."
  err "(See ${BUILD_DIR}/swift-build.log for SwiftPM diagnostics.)"

  ensure_compatible_sdk
  local sdk_path="${RESOLVED_SDK_PATH}"

  local -a sources=()
  local file
  while IFS= read -r file; do
    sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePT" -name '*.swift' | sort)

  local binary_path="${BUILD_DIR}/${APP_NAME}"
  if [[ "${arch}" == "universal" ]]; then
    local arm64_bin="${BUILD_DIR}/${APP_NAME}-arm64"
    local x86_bin="${BUILD_DIR}/${APP_NAME}-x86_64"
    compile_swiftc_arch "arm64" "${sdk_path}" "${arm64_bin}" "${sources[@]}"
    compile_swiftc_arch "x86_64" "${sdk_path}" "${x86_bin}" "${sources[@]}"
    lipo -create "${arm64_bin}" "${x86_bin}" -output "${binary_path}"
  else
    compile_swiftc_arch "${arch}" "${sdk_path}" "${binary_path}" "${sources[@]}"
  fi

  echo "${binary_path}"
}

generate_app_icon() {
  local resources_dir="$1"
  local icon_src="${PROJECT_DIR}/Assets/AppIcon.png"
  local iconset_dir="${BUILD_DIR}/AppIcon.iconset"

  if [[ ! -f "${icon_src}" ]]; then
    err "Missing app icon artwork at ${icon_src}"
    return 1
  fi

  rm -rf "${iconset_dir}"
  mkdir -p "${iconset_dir}"

  local -a entries=(
    "16:icon_16x16.png"
    "32:icon_16x16@2x.png"
    "32:icon_32x32.png"
    "64:icon_32x32@2x.png"
    "128:icon_128x128.png"
    "256:icon_128x128@2x.png"
    "256:icon_256x256.png"
    "512:icon_256x256@2x.png"
    "512:icon_512x512.png"
    "1024:icon_512x512@2x.png"
  )

  local entry px filename out_png
  for entry in "${entries[@]}"; do
    px="${entry%%:*}"
    filename="${entry#*:}"
    out_png="${iconset_dir}/${filename}"
    if [[ "${px}" -eq 1024 ]]; then
      cp "${icon_src}" "${out_png}"
    else
      sips -z "${px}" "${px}" "${icon_src}" --out "${out_png}" >/dev/null
    fi
  done

  iconutil -c icns "${iconset_dir}" -o "${resources_dir}/AppIcon.icns"
}

bundle_localizations() {
  local resources_dir="$1"
  local xcstrings_src
  xcstrings_src="${PROJECT_DIR}/Sources/PurePTCore/Resources/"
  xcstrings_src+="Localizable.xcstrings"

  if [[ ! -f "${xcstrings_src}" ]]; then
    err "Missing String Catalog at ${xcstrings_src}"
    return 1
  fi

  cp "${xcstrings_src}" "${resources_dir}/Localizable.xcstrings"

  # Mirrors StringCatalog.renderDotStrings(forLocale:) for standalone CLI use.
  local strings_gen_swift="${BUILD_DIR}/generate_strings.swift"
  cat <<'SWIFT' >"${strings_gen_swift}"
import Foundation

struct Catalog: Decodable {
  struct Entry: Decodable {
    let localizations: [String: LocValue]?
  }
  struct LocValue: Decodable {
    let stringUnit: StringUnit?
  }
  struct StringUnit: Decodable {
    let value: String
  }
  let sourceLanguage: String
  let strings: [String: Entry]
}

func escapeDotStrings(_ text: String) -> String {
  var out = ""
  out.reserveCapacity(text.count)
  for scalar in text.unicodeScalars {
    switch scalar {
    case "\\": out.append("\\\\")
    case "\"": out.append("\\\"")
    case "\n": out.append("\\n")
    case "\r": out.append("\\r")
    case "\t": out.append("\\t")
    default: out.unicodeScalars.append(scalar)
    }
  }
  return out
}

guard CommandLine.arguments.count == 3 else {
  fputs("Usage: generate_strings <xcstrings> <resources_dir>\n", stderr)
  exit(2)
}

let srcURL = URL(fileURLWithPath: CommandLine.arguments[1])
let resURL = URL(fileURLWithPath: CommandLine.arguments[2])
let data = try Data(contentsOf: srcURL)
let catalog = try JSONDecoder().decode(Catalog.self, from: data)

for locale in ["en", "es", "zh-Hans"] {
  let lprojURL = resURL.appendingPathComponent("\(locale).lproj")
  try FileManager.default.createDirectory(
    at: lprojURL,
    withIntermediateDirectories: true
  )
  var lines: [String] = []
  lines.reserveCapacity(catalog.strings.count)
  for key in catalog.strings.keys.sorted() {
    let entry = catalog.strings[key]
    let value = entry?.localizations?[locale]?.stringUnit?.value
      ?? entry?.localizations?[catalog.sourceLanguage]?.stringUnit?.value
      ?? key
    let escapedKey = escapeDotStrings(key)
    let escapedValue = escapeDotStrings(value)
    lines.append("\"\(escapedKey)\" = \"\(escapedValue)\";")
  }
  let outURL = lprojURL.appendingPathComponent("Localizable.strings")
  let content = lines.joined(separator: "\n") + "\n"
  try content.write(to: outURL, atomically: true, encoding: .utf8)
}
SWIFT

  ensure_compatible_sdk
  local sdk_path="${RESOLVED_SDK_PATH}"
  swiftc -sdk "${sdk_path}" "${strings_gen_swift}" \
    -o "${BUILD_DIR}/generate_strings"
  "${BUILD_DIR}/generate_strings" "${xcstrings_src}" "${resources_dir}"

  local locale
  for locale in en es zh-Hans; do
    plutil -lint "${resources_dir}/${locale}.lproj/Localizable.strings" \
      >/dev/null
  done
}

bundle_static_resources() {
  local resources_dir="$1"
  local dict_src
  dict_src="${PROJECT_DIR}/Sources/PurePTCore/Resources/"
  dict_src+="TrackerErrorDictionary.json"

  if [[ ! -f "${dict_src}" ]]; then
    err "Missing tracker error dictionary at ${dict_src}"
    return 1
  fi

  cp "${dict_src}" "${resources_dir}/TrackerErrorDictionary.json"
}

resolve_appintents_processor() {
  if [[ -n "${PUREPT_APPINTENTS_PROCESSOR:-}" ]]; then
    if [[ -x "${PUREPT_APPINTENTS_PROCESSOR}" ]]; then
      printf '%s\n' "${PUREPT_APPINTENTS_PROCESSOR}"
      return 0
    fi
    return 1
  fi
  xcrun --find appintentsmetadataprocessor 2>/dev/null || return 1
}

resolve_toolchain_dir() {
  local processor_bin="$1"
  if [[ "${processor_bin}" == *".xctoolchain/usr/bin/"* ]]; then
    printf '%s\n' "${processor_bin%/usr/bin/*}"
    return 0
  fi

  local dev_dir=""
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ -d "${dev_dir}/Toolchains/XcodeDefault.xctoolchain" ]]; then
    printf '%s\n' "${dev_dir}/Toolchains/XcodeDefault.xctoolchain"
    return 0
  fi

  dirname "$(dirname "${processor_bin}")"
}

compute_appintents_cache_key() {
  local const_arch="$1"
  local sdk_path="$2"
  local protocols_json="$3"
  shift 3

  local compiler_version=""
  compiler_version="$(swiftc --version 2>/dev/null)" || return 1

  local sparkle_dir="${SPARKLE_FRAMEWORK_SEARCH_DIR:-}"
  local -a hash_inputs=("${protocols_json}")
  local input_path
  for input_path in "$@"; do
    hash_inputs+=("${input_path}")
  done

  local sparkle_fw=""
  local sparkle_present="0"
  local sparkle_digest=""
  if [[ -n "${sparkle_dir}" && -d "${sparkle_dir}/Sparkle.framework" ]]; then
    sparkle_fw="${sparkle_dir}/Sparkle.framework"
    sparkle_present="1"
    sparkle_digest="$(
      set -o pipefail
      CDPATH="" cd "${sparkle_fw}" || exit 1
      fw_list="$(
        find -L . -maxdepth 5 \
          \( -name '*.h' -o -name '*.modulemap' \
          -o -name '*.swiftinterface' -o -name 'Info.plist' \) \
          -type f
      )" || exit 1
      [[ -n "${fw_list}" ]] || exit 1
      local -a fw_files=()
      while IFS= read -r input_path; do
        [[ -n "${input_path}" ]] && fw_files+=("${input_path}")
      done < <(printf '%s\n' "${fw_list}" | sort)
      [[ "${#fw_files[@]}" -gt 0 ]] || exit 1
      shasum -a 256 "${fw_files[@]}" || exit 1
    )" || return 1
  fi

  local key=""
  key="$(
    set -o pipefail
    {
      printf 'arch=%s\nsdk=%s\n' "${const_arch}" "${sdk_path}"
      printf 'swiftc=%s\n' "${compiler_version}"
      printf 'sparkle_present=%s\n' "${sparkle_present}"
      if [[ -n "${sparkle_digest}" ]]; then
        printf '%s\n' "${sparkle_digest}"
      fi
      shasum -a 256 ${hash_inputs[@]+"${hash_inputs[@]}"} || exit 1
    } | shasum -a 256 | awk '{print $1}'
  )" || return 1

  if [[ ! "${key}" =~ ^[0-9a-f]{64}$ ]]; then
    return 1
  fi
  printf '%s\n' "${key}"
}

resolve_prebuilt_core_module_dir() {
  local source_binary="$1"
  local arch="$2"
  local const_arch="$3"

  [[ -n "${source_binary}" ]] || return 1
  local bin_dir=""
  bin_dir="$(cd "$(dirname "${source_binary}")" 2>/dev/null && pwd -P)" \
    || return 1
  local proj_real=""
  proj_real="$(cd "${PROJECT_DIR}" 2>/dev/null && pwd -P)" || return 1
  local build_real=""
  build_real="$(cd "${BUILD_DIR}" 2>/dev/null && pwd -P)" \
    || build_real="${proj_real}/.build/bundle"

  case "${bin_dir}/" in
    "${build_real}/"*) return 1 ;;
    "${proj_real}/.build/"*) ;;
    *) return 1 ;;
  esac

  local -a candidates=()
  if [[ "${arch}" == "universal" ]]; then
    local rel_dir="${proj_real}/.build/${const_arch}-apple-macosx/release"
    candidates=(
      "${rel_dir}/Modules"
      "${rel_dir}"
      "${bin_dir}/Modules"
      "${bin_dir}"
    )
  else
    candidates=("${bin_dir}/Modules" "${bin_dir}")
  fi

  local dir
  for dir in "${candidates[@]}"; do
    if [[ -e "${dir}/PurePTCore.swiftmodule" \
      && -e "${dir}/PurePTFoundationModels.swiftmodule" ]]; then
      printf '%s\n' "${dir}"
      return 0
    fi
  done
  return 1
}

emit_appintents_const_values() {
  local const_arch="$1"
  local sdk_path="$2"
  local protocols_json="$3"
  local const_vals_file="$4"
  shift 4
  local -a sources=("$@")

  local protocols_tmp=""
  protocols_tmp="$(mktemp "${protocols_json}.$$.XXXXXX")"
  if ! cat <<'JSON' >"${protocols_tmp}"; then
[
  "AppIntent",
  "AppEntity",
  "AppEnum",
  "EntityQuery",
  "EntityStringQuery",
  "AppShortcutsProvider",
  "TransientAppEntity",
  "IndexedEntity",
  "DynamicOptionsProvider",
  "AppIntentsPackage"
]
JSON
    rm -f "${protocols_tmp}"
    return 1
  fi
  if ! mv -f "${protocols_tmp}" "${protocols_json}"; then
    rm -f "${protocols_tmp}"
    return 1
  fi

  local core_const_dir="${BUILD_DIR}/appintents-core-${const_arch}"
  mkdir -p "${core_const_dir}"
  local -a core_sources=()
  local core_file
  while IFS= read -r core_file; do
    core_sources+=("${core_file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePTCore" -name '*.swift' | sort)

  local -a fm_sources=()
  local fm_file
  while IFS= read -r fm_file; do
    fm_sources+=("${fm_file}")
  done < <(
    find "${PROJECT_DIR}/Sources/PurePTFoundationModels" \
      -name '*.swift' | sort
  )
  if [[ "${#fm_sources[@]}" -eq 0 ]]; then
    err "No Swift sources found in Sources/PurePTFoundationModels."
    return 1
  fi

  local cache_dir="${BUILD_DIR}/appintents-const-cache-${const_arch}"
  local cache_key=""
  local cache_file=""
  local const_vals_tmp=""
  if cache_key="$(
    compute_appintents_cache_key \
      "${const_arch}" \
      "${sdk_path}" \
      "${protocols_json}" \
      ${core_sources[@]+"${core_sources[@]}"} \
      ${fm_sources[@]+"${fm_sources[@]}"} \
      ${sources[@]+"${sources[@]}"}
  )"; then
    cache_file="${cache_dir}/${cache_key}.swiftconstvalues"
    if [[ -s "${cache_file}" ]]; then
      echo "    Reusing cached AppIntents const values (${cache_key:0:12})."
      const_vals_tmp="$(mktemp "${const_vals_file}.$$.XXXXXX")"
      if cp "${cache_file}" "${const_vals_tmp}" \
        && mv -f "${const_vals_tmp}" "${const_vals_file}"; then
        return 0
      fi
      rm -f "${const_vals_tmp}" 2>/dev/null || true
      return 1
    fi
  else
    err "Warning: unable to compute AppIntents cache key; emitting fresh."
  fi

  local jobs
  jobs="$(resolve_swiftc_threads)"

  local -a framework_flags=()
  if [[ -n "${SPARKLE_FRAMEWORK_SEARCH_DIR:-}" \
    && -d "${SPARKLE_FRAMEWORK_SEARCH_DIR}" ]]; then
    framework_flags=(-F "${SPARKLE_FRAMEWORK_SEARCH_DIR}")
  fi

  local prebuilt_dir="${APPINTENTS_PREBUILT_CORE_DIR:-}"
  local emitted=0
  const_vals_tmp="$(mktemp "${const_vals_file}.$$.XXXXXX")"

  if [[ -n "${prebuilt_dir}" \
    && -e "${prebuilt_dir}/PurePTCore.swiftmodule" \
    && -e "${prebuilt_dir}/PurePTFoundationModels.swiftmodule" ]]; then
    local probe_dir=""
    local probe_ok=0
    if probe_dir="$(mktemp -d "${BUILD_DIR}/appintents-probe.$$.XXXXXX")" \
      && printf 'import PurePTCore\nimport PurePTFoundationModels\n' \
        >"${probe_dir}/probe.swift" \
      && swiftc \
        -typecheck \
        -target "${const_arch}-apple-macosx14.0" \
        -sdk "${sdk_path}" \
        -swift-version 6 \
        -I "${prebuilt_dir}" \
        "${probe_dir}/probe.swift" >/dev/null 2>&1; then
      probe_ok=1
    fi
    if [[ -n "${probe_dir}" ]]; then
      rm -rf "${probe_dir}" 2>/dev/null || true
    fi

    if [[ "${probe_ok}" -eq 1 ]] \
      && swiftc \
        -typecheck \
        -whole-module-optimization \
        -num-threads "${jobs}" \
        -target "${const_arch}-apple-macosx14.0" \
        -sdk "${sdk_path}" \
        -swift-version 6 \
        -parse-as-library \
        -I "${prebuilt_dir}" \
        -module-name "${APP_NAME}" \
        ${framework_flags[@]+"${framework_flags[@]}"} \
        -Xfrontend -const-gather-protocols-file \
        -Xfrontend "${protocols_json}" \
        -emit-const-values-path "${const_vals_tmp}" \
        "${sources[@]}" >/dev/null 2>&1 \
      && [[ -s "${const_vals_tmp}" ]]; then
      echo "    Reused SwiftPM PurePTCore.swiftmodule and" \
        "PurePTFoundationModels.swiftmodule for AppIntents extraction."
      emitted=1
    else
      rm -f "${const_vals_tmp}" 2>/dev/null || true
      const_vals_tmp="$(mktemp "${const_vals_file}.$$.XXXXXX")"
      err "    Note: prebuilt PurePTCore.swiftmodule incompatible;" \
        "emitting modules fresh."
    fi
  fi

  if [[ "${emitted}" -eq 0 ]]; then
    if ! swiftc \
      -num-threads "${jobs}" \
      -target "${const_arch}-apple-macosx14.0" \
      -sdk "${sdk_path}" \
      -swift-version 6 \
      -parse-as-library \
      -emit-module \
      -module-name PurePTCore \
      -emit-module-path "${core_const_dir}/PurePTCore.swiftmodule" \
      "${core_sources[@]}" >/dev/null; then
      rm -f "${const_vals_tmp}" 2>/dev/null || true
      return 1
    fi

    if ! swiftc \
      -num-threads "${jobs}" \
      -target "${const_arch}-apple-macosx14.0" \
      -sdk "${sdk_path}" \
      -swift-version 6 \
      -parse-as-library \
      -I "${core_const_dir}" \
      -emit-module \
      -module-name PurePTFoundationModels \
      -emit-module-path \
      "${core_const_dir}/PurePTFoundationModels.swiftmodule" \
      "${fm_sources[@]}" >/dev/null; then
      rm -f "${const_vals_tmp}" 2>/dev/null || true
      return 1
    fi

    if ! swiftc \
      -typecheck \
      -whole-module-optimization \
      -num-threads "${jobs}" \
      -target "${const_arch}-apple-macosx14.0" \
      -sdk "${sdk_path}" \
      -swift-version 6 \
      -parse-as-library \
      -I "${core_const_dir}" \
      -module-name "${APP_NAME}" \
      ${framework_flags[@]+"${framework_flags[@]}"} \
      -Xfrontend -const-gather-protocols-file \
      -Xfrontend "${protocols_json}" \
      -emit-const-values-path "${const_vals_tmp}" \
      "${sources[@]}" >/dev/null; then
      rm -f "${const_vals_tmp}" 2>/dev/null || true
      return 1
    fi
  fi

  if [[ ! -s "${const_vals_tmp}" ]]; then
    rm -f "${const_vals_tmp}" 2>/dev/null || true
    err "Failed to emit AppIntents const values to ${const_vals_file}"
    return 1
  fi
  if ! mv -f "${const_vals_tmp}" "${const_vals_file}"; then
    rm -f "${const_vals_tmp}" 2>/dev/null || true
    return 1
  fi

  if [[ -n "${cache_file}" ]]; then
    local cache_tmp="${cache_dir}/.${cache_key}.$$.tmp"
    if mkdir -p "${cache_dir}" \
      && cp "${const_vals_file}" "${cache_tmp}" \
      && mv -f "${cache_tmp}" "${cache_file}"; then
      :
    else
      rm -f "${cache_tmp}" 2>/dev/null || true
      err "Warning: failed to persist AppIntents const cache at ${cache_file}"
    fi
  fi
}

extract_appintents_metadata() {
  local app_exec="$1"
  local resources_dir="$2"
  local arch="$3"
  local require_appintents="$4"
  local source_binary="${5:-}"

  local processor_bin=""
  if ! processor_bin="$(resolve_appintents_processor)"; then
    if [[ "${require_appintents}" == "1" ]]; then
      err "appintentsmetadataprocessor not found (--require-appintents)."
      return 1
    fi
    err "Warning: appintentsmetadataprocessor unavailable;" \
      "skipping Metadata.appintents extraction."
    return 0
  fi

  echo "==> Extracting AppIntents metadata..."
  ensure_compatible_sdk
  local sdk_path="${RESOLVED_SDK_PATH}"

  local const_arch="${arch}"
  if [[ "${arch}" == "universal" ]]; then
    const_arch="arm64"
  fi

  local protocols_json="${BUILD_DIR}/appintents-protocols.json"
  local source_list_file="${BUILD_DIR}/appintents-sources.txt"
  local const_vals_file="${BUILD_DIR}/${APP_NAME}.swiftconstvalues"
  local const_vals_list_file="${BUILD_DIR}/appintents-const-vals.txt"
  local staging_dir="${BUILD_DIR}/appintents-out"

  mkdir -p "${BUILD_DIR}"
  local -a sources=()
  local file
  : >"${source_list_file}"
  while IFS= read -r file; do
    sources+=("${file}")
    printf '%s\n' "${file}" >>"${source_list_file}"
  done < <(find "${PROJECT_DIR}/Sources/PurePT" -name '*.swift' | sort)

  local prebuilt_core_dir=""
  prebuilt_core_dir="$(
    resolve_prebuilt_core_module_dir \
      "${source_binary}" "${arch}" "${const_arch}" || true
  )"
  local APPINTENTS_PREBUILT_CORE_DIR="${prebuilt_core_dir}"
  emit_appintents_const_values \
    "${const_arch}" \
    "${sdk_path}" \
    "${protocols_json}" \
    "${const_vals_file}" \
    "${sources[@]}"
  printf '%s\n' "${const_vals_file}" >"${const_vals_list_file}"

  local toolchain_dir
  toolchain_dir="$(resolve_toolchain_dir "${processor_bin}")"

  local xcode_version=""
  if command -v xcodebuild >/dev/null 2>&1; then
    xcode_version="$(
      xcodebuild -version 2>/dev/null | awk '/^Xcode / {print $2; exit}' || true
    )"
  fi

  rm -rf "${staging_dir}"
  mkdir -p "${staging_dir}"

  local -a processor_args=(
    --compile-time-extraction
    --output "${staging_dir}"
    --toolchain-dir "${toolchain_dir}"
    --module-name "${APP_NAME}"
    --sdk-root "${sdk_path}"
    --platform-family macOS
    --deployment-target 14.0
    --target-triple "${const_arch}-apple-macos14.0"
    --binary-file "${app_exec}"
    --source-file-list "${source_list_file}"
    --swift-const-vals-list "${const_vals_list_file}"
  )
  if [[ -n "${xcode_version}" ]]; then
    processor_args+=(--xcode-version "${xcode_version}")
  fi

  "${processor_bin}" "${processor_args[@]}"

  local dest_dir="${resources_dir}/Metadata.appintents"
  rm -rf "${dest_dir}"
  if [[ -f "${staging_dir}/Metadata.appintents/extract.actionsdata" ]]; then
    cp -R "${staging_dir}/Metadata.appintents" "${dest_dir}"
  elif [[ -f "${staging_dir}/extract.actionsdata" ]]; then
    mkdir -p "${dest_dir}"
    cp -R "${staging_dir}/." "${dest_dir}/"
  else
    err "appintentsmetadataprocessor did not produce extract.actionsdata."
    return 1
  fi

  local req_file
  for req_file in extract.actionsdata version.json; do
    if [[ ! -s "${dest_dir}/${req_file}" ]]; then
      err "Missing or empty AppIntents metadata: ${dest_dir}/${req_file}"
      return 1
    fi
  done
}

write_info_plist() {
  local plist_path="$1"
  local version="$2"
  local build_number="$3"
  local feed_url="${4:-${DEFAULT_SPARKLE_FEED_URL}}"
  local public_ed_key="${5:-}"
  local app_group="${6:-}"

  local esc_version esc_build esc_feed_url esc_public_key esc_app_group
  esc_version="$(xml_escape "${version}")"
  esc_build="$(xml_escape "${build_number}")"
  esc_feed_url="$(xml_escape "${feed_url}")"
  esc_public_key="$(xml_escape "${public_ed_key}")"
  esc_app_group="$(xml_escape "${app_group}")"

  local sparkle_key_xml=""
  if [[ -n "${public_ed_key}" ]]; then
    sparkle_key_xml=$'  <key>SUPublicEDKey</key>\n'
    sparkle_key_xml+="  <string>${esc_public_key}</string>"
  fi

  local app_group_xml=""
  if [[ -n "${app_group}" ]]; then
    app_group_xml=$'  <key>PurePTAppGroupIdentifier</key>\n'
    app_group_xml+="  <string>${esc_app_group}</string>"
  fi

  cat <<PLIST >"${plist_path}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>es</string>
    <string>zh-Hans</string>
  </array>
  <key>CFBundleDisplayName</key>
  <string>PurePT</string>
  <key>CFBundleExecutable</key>
  <string>PurePT</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.purept.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>PurePT</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>MacOSX</string>
  </array>
  <key>DTPlatformName</key>
  <string>macosx</string>
  <key>CFBundleShortVersionString</key>
  <string>${esc_version}</string>
  <key>CFBundleVersion</key>
  <string>${esc_build}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>SUFeedURL</key>
  <string>${esc_feed_url}</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUScheduledCheckInterval</key>
  <integer>86400</integer>
${sparkle_key_xml}
${app_group_xml}
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>torrent</string>
      </array>
      <key>CFBundleTypeIconFile</key>
      <string>AppIcon</string>
      <key>CFBundleTypeName</key>
      <string>BitTorrent Document</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Default</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>org.bittorrent.torrent</string>
      </array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeConformsTo</key>
      <array>
        <string>public.data</string>
      </array>
      <key>UTTypeDescription</key>
      <string>BitTorrent Document</string>
      <key>UTTypeIconFile</key>
      <string>AppIcon</string>
      <key>UTTypeIdentifier</key>
      <string>org.bittorrent.torrent</string>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array>
          <string>torrent</string>
        </array>
        <key>public.mime-type</key>
        <array>
          <string>application/x-bittorrent</string>
        </array>
      </dict>
    </dict>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>Magnet Link</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>magnet</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleURLName</key>
      <string>PurePT Action Link</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>purept</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

  plutil -lint "${plist_path}" >/dev/null
}

sanitize_thin_binary_rpaths() {
  local thin_exec="$1"
  local ensure_frameworks_rpath="${2:-0}"

  local -a current_rpaths=()
  local rpath_line
  while IFS= read -r rpath_line; do
    [[ -n "${rpath_line}" ]] && current_rpaths+=("${rpath_line}")
  done < <(
    otool -l "${thin_exec}" 2>/dev/null | awk '
      /cmd LC_RPATH/ { in_rpath=1; next }
      in_rpath && /^[[:space:]]*path / {
        line=$0
        sub(/^[[:space:]]*path /, "", line)
        sub(/ \(offset [0-9]+\)$/, "", line)
        print line
        in_rpath=0
      }
    ' | sort -u
  )

  local has_frameworks_rpath=0
  local rpath
  for rpath in ${current_rpaths[@]+"${current_rpaths[@]}"}; do
    if [[ "${rpath}" == "@executable_path/../Frameworks" ]]; then
      has_frameworks_rpath=1
    fi
    if [[ "${rpath}" == *"/.build/"* || "${rpath}" == "${PROJECT_DIR}"* ]]; then
      install_name_tool -delete_rpath "${rpath}" "${thin_exec}"
    fi
  done

  if [[ "${ensure_frameworks_rpath}" -eq 1 \
    && "${has_frameworks_rpath}" -eq 0 ]]; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${thin_exec}"
  fi
}

sanitize_binary_rpaths() {
  local app_exec="$1"
  local ensure_frameworks_rpath="${2:-0}"

  local archs_raw=""
  archs_raw="$(lipo -archs "${app_exec}" 2>/dev/null || true)"
  local -a arch_list=()
  if [[ -n "${archs_raw}" ]]; then
    read -r -a arch_list <<<"${archs_raw}"
  fi

  if [[ "${#arch_list[@]}" -le 1 ]]; then
    sanitize_thin_binary_rpaths "${app_exec}" "${ensure_frameworks_rpath}"
    return 0
  fi

  (
    local lipo_tmp=""
    lipo_tmp="$(mktemp -d "${TMPDIR:-/tmp}/purept-rpath.XXXXXX")"
    trap 'rm -rf "${lipo_tmp}"' EXIT

    local -a thin_files=()
    local slice_arch
    for slice_arch in "${arch_list[@]}"; do
      local thin_bin="${lipo_tmp}/PurePT-${slice_arch}"
      lipo "${app_exec}" -thin "${slice_arch}" -output "${thin_bin}"
      sanitize_thin_binary_rpaths "${thin_bin}" "${ensure_frameworks_rpath}"
      thin_files+=("${thin_bin}")
    done

    local rebuilt_bin="${lipo_tmp}/PurePT-universal"
    lipo -create "${thin_files[@]}" -output "${rebuilt_bin}"
    cp "${rebuilt_bin}" "${app_exec}"
  )
}

embed_sparkle_framework() {
  local app_exec="$1"
  local frameworks_dir="$2"
  local binary_path="$3"
  local explicit_sparkle_fw="$4"
  local require_sparkle="$5"

  local links_sparkle=0
  if otool -L "${app_exec}" 2>/dev/null | grep -q 'Sparkle\.framework'; then
    links_sparkle=1
  fi

  if [[ "${require_sparkle}" -eq 1 && "${links_sparkle}" -ne 1 ]]; then
    err "PurePT binary does not link Sparkle.framework" \
      "(required by --require-sparkle)."
    return 1
  fi

  local need_sparkle=0
  if [[ "${links_sparkle}" -eq 1 || -n "${explicit_sparkle_fw}" \
    || "${require_sparkle}" -eq 1 ]]; then
    need_sparkle=1
  fi

  if [[ "${need_sparkle}" -eq 0 ]]; then
    sanitize_binary_rpaths "${app_exec}" 0
    return 0
  fi

  local resolved_fw=""
  if ! resolved_fw="$(
    resolve_sparkle_framework "${explicit_sparkle_fw}" "${binary_path}"
  )"; then
    err "Sparkle.framework not found (required when linked/requested)."
    return 1
  fi

  echo "==> Embedding Sparkle.framework from ${resolved_fw}..."
  mkdir -p "${frameworks_dir}"
  rm -rf "${frameworks_dir}/Sparkle.framework"
  ditto "${resolved_fw}" "${frameworks_dir}/Sparkle.framework"
  sanitize_binary_rpaths "${app_exec}" 1
}

extract_team_id_from_identity() {
  local identity="$1"
  if [[ "${identity}" =~ \(([A-Z0-9]{10})\)[[:space:]]*$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

render_entitlements_plist() {
  local template_path="$1"
  local output_path="$2"
  local team_id="${3:-}"
  local app_group="${4:-}"

  if [[ ! -f "${template_path}" ]]; then
    err "Entitlements template not found: ${template_path}"
    return 1
  fi

  local resolved_group="${app_group}"
  if [[ -z "${resolved_group}" ]]; then
    if [[ -n "${team_id}" ]]; then
      resolved_group="${team_id}.group.com.purept.shared"
    else
      resolved_group="group.com.purept.shared"
    fi
  fi

  local prefix=""
  if [[ -n "${team_id}" ]]; then
    prefix="${team_id}."
  fi

  mkdir -p "$(dirname "${output_path}")"
  local grp_pat='$(TeamIdentifierPrefix)group.com.purept.shared'
  local pfx_pat='$(TeamIdentifierPrefix)'
  awk -v grp="${resolved_group}" -v pfx="${prefix}" \
    -v gpat="${grp_pat}" -v ppat="${pfx_pat}" '
    function replace_lit(str, pat, rep,    idx, out, plen) {
      out = ""
      plen = length(pat)
      while ((idx = index(str, pat)) > 0) {
        out = out substr(str, 1, idx - 1) rep
        str = substr(str, idx + plen)
      }
      return out str
    }
    {
      line = replace_lit($0, gpat, grp)
      line = replace_lit(line, ppat, pfx)
      print line
    }
  ' "${template_path}" >"${output_path}"

  if grep -Fq '$(' "${output_path}"; then
    err "Unresolved Xcode variable in entitlements: ${template_path}"
    rm -f "${output_path}"
    return 1
  fi

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "${output_path}" >/dev/null
  fi
}

plist_read_string_array() {
  local plist_path="$1"
  local key_path="$2"
  local idx=0
  local value
  while value="$(
    /usr/libexec/PlistBuddy -c "Print ${key_path}:${idx}" "${plist_path}" \
      2>/dev/null
  )"; do
    printf '%s\n' "${value}"
    idx=$((idx + 1))
  done
}

decode_provision_profile() {
  local profile_path="$1"
  local output_plist="$2"
  local err_log="${output_plist}.err"

  if [[ ! -f "${profile_path}" || ! -s "${profile_path}" ]]; then
    err "Provisioning profile missing or empty: ${profile_path}"
    return 1
  fi
  if ! security cms -D -i "${profile_path}" \
    >"${output_plist}" 2>"${err_log}"; then
    err "Failed to decode provisioning profile ${profile_path}:" \
      "$(cat "${err_log}" 2>/dev/null || true)"
    rm -f "${err_log}" "${output_plist}"
    return 1
  fi
  rm -f "${err_log}"
  if command -v plutil >/dev/null 2>&1; then
    if ! plutil -lint "${output_plist}" >/dev/null; then
      err "Decoded provisioning profile is invalid plist: ${profile_path}"
      rm -f "${output_plist}"
      return 1
    fi
  fi
}

check_profile_expiration() {
  local decoded_plist="$1"
  local profile_path="$2"

  local exp_raw=""
  if ! exp_raw="$(
    plutil -extract ExpirationDate raw -o - "${decoded_plist}" 2>/dev/null
  )" || [[ -z "${exp_raw}" ]]; then
    err "Provisioning profile missing ExpirationDate: ${profile_path}"
    return 1
  fi
  local iso_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
  if [[ ! "${exp_raw}" =~ ${iso_re} ]]; then
    err "Provisioning profile has invalid ExpirationDate '${exp_raw}':" \
      "${profile_path}"
    return 1
  fi
  local exp_epoch now_epoch
  if ! exp_epoch="$(
    TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "${exp_raw}" +%s 2>/dev/null
  )"; then
    err "Failed to parse ExpirationDate '${exp_raw}': ${profile_path}"
    return 1
  fi
  now_epoch="$(TZ=UTC date +%s)"
  if [[ "${exp_epoch}" -le "${now_epoch}" ]]; then
    err "Provisioning profile expired (${exp_raw}): ${profile_path}"
    return 1
  fi
}

read_profile_team_id() {
  local profile_path="$1"
  (
    local tmp_dir=""
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/purept-prof.XXXXXX")"
    trap 'rm -rf "${tmp_dir}"' EXIT
    local decoded="${tmp_dir}/profile.plist"
    decode_provision_profile "${profile_path}" "${decoded}" || exit 1
    /usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "${decoded}" \
      2>/dev/null || true
  )
}

validate_provision_profile() {
  local profile_path="$1"
  local expected_bundle_id="$2"
  local expected_team_id="${3:-}"
  local entitlements_plist="${4:-}"

  (
    local tmp_dir=""
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/purept-prof.XXXXXX")"
    trap 'rm -rf "${tmp_dir}"' EXIT
    local decoded="${tmp_dir}/profile.plist"
    decode_provision_profile "${profile_path}" "${decoded}" || exit 1
    check_profile_expiration "${decoded}" "${profile_path}" || exit 1

    local -a profile_teams=()
    local team
    while IFS= read -r team; do
      [[ -n "${team}" ]] && profile_teams+=("${team}")
    done < <(plist_read_string_array "${decoded}" ":TeamIdentifier")

    if [[ "${#profile_teams[@]}" -eq 0 ]]; then
      err "Provisioning profile missing TeamIdentifier: ${profile_path}"
      exit 1
    fi

    local matched_team="${profile_teams[0]}"
    if [[ -n "${expected_team_id}" ]]; then
      local found_team=0
      for team in "${profile_teams[@]}"; do
        if [[ "${team}" == "${expected_team_id}" ]]; then
          found_team=1
          matched_team="${team}"
          break
        fi
      done
      if [[ "${found_team}" -ne 1 ]]; then
        err "Provisioning profile TeamIdentifier mismatch:" \
          "${profile_path} (expected '${expected_team_id}')."
        exit 1
      fi
    fi

    local app_id=""
    if ! app_id="$(
      /usr/libexec/PlistBuddy \
        -c "Print :Entitlements:com.apple.application-identifier" \
        "${decoded}" 2>/dev/null
    )" || [[ -z "${app_id}" ]]; then
      err "Provisioning profile missing application-identifier: ${profile_path}"
      exit 1
    fi

    local expected_app_id="${matched_team}.${expected_bundle_id}"
    if [[ "${app_id}" != "${expected_app_id}" ]]; then
      err "Provisioning profile application-identifier mismatch:" \
        "got '${app_id}', expected '${expected_app_id}'."
      exit 1
    fi

    if [[ -n "${entitlements_plist}" && -f "${entitlements_plist}" ]]; then
      local -a req_groups=()
      local grp
      while IFS= read -r grp; do
        [[ -n "${grp}" ]] && req_groups+=("${grp}")
      done < <(
        plist_read_string_array \
          "${entitlements_plist}" ":com.apple.security.application-groups"
      )
      if [[ "${#req_groups[@]}" -gt 0 ]]; then
        local -a prof_groups=()
        local pgrp
        while IFS= read -r pgrp; do
          [[ -n "${pgrp}" ]] && prof_groups+=("${pgrp}")
        done < <(
          plist_read_string_array \
            "${decoded}" ":Entitlements:com.apple.security.application-groups"
        )
        for grp in "${req_groups[@]}"; do
          local grp_ok=0
          for pgrp in ${prof_groups[@]+"${prof_groups[@]}"}; do
            # Mac profiles can authorize all groups for this team.
            if [[ "${grp}" != *'*'* ]] && {
              [[ "${pgrp}" == "${grp}" ]] ||
                [[ "${pgrp}" == "${matched_team}.*" &&
                  "${grp}" == "${matched_team}."?* ]]
            }; then
              grp_ok=1
              break
            fi
          done
          if [[ "${grp_ok}" -ne 1 ]]; then
            err "Provisioning profile ${profile_path} omits" \
              "App Group '${grp}'."
            exit 1
          fi
        done
      fi
    fi
  )
}

embed_provision_profile() {
  local profile_path="$1"
  local dest_contents_dir="$2"
  if [[ -z "${profile_path}" ]]; then
    return 0
  fi
  mkdir -p "${dest_contents_dir}"
  install -m 0644 "${profile_path}" \
    "${dest_contents_dir}/embedded.provisionprofile"
}

validate_provision_profile_pair() {
  local host_profile="$1"
  local widget_profile="$2"
  local team_id="${3:-}"
  local host_entitlements="${4:-}"
  local widget_entitlements="${5:-}"

  if [[ -n "${host_profile}" ]]; then
    validate_provision_profile \
      "${host_profile}" \
      "com.purept.app" \
      "${team_id}" \
      "${host_entitlements}" || return 1
  fi
  if [[ -n "${widget_profile}" ]]; then
    validate_provision_profile \
      "${widget_profile}" \
      "com.purept.app.widget" \
      "${team_id}" \
      "${widget_entitlements}" || return 1
    if [[ -z "${team_id}" && -n "${host_profile}" ]]; then
      local host_prof_team widget_prof_team
      host_prof_team="$(read_profile_team_id "${host_profile}")"
      widget_prof_team="$(read_profile_team_id "${widget_profile}")"
      if [[ -z "${host_prof_team}" \
        || "${host_prof_team}" != "${widget_prof_team}" ]]; then
        err "Host and widget provisioning profiles must share a TeamIdentifier."
        return 1
      fi
    fi
  fi
}

resolve_widget_app_group() {
  local app_group="$1"
  local team_id="$2"
  local sign_identity="$3"
  local embed_widget="$4"

  local resolved="${app_group}"
  if [[ -z "${resolved}" && -n "${team_id}" ]]; then
    resolved="${team_id}.group.com.purept.shared"
  fi
  if [[ "${embed_widget}" -eq 1 && -z "${sign_identity}" \
    && -z "${resolved}" ]]; then
    resolved="group.com.purept.shared"
  fi
  printf '%s\n' "${resolved}"
}

codesign_item() {
  local target="$1"
  local sign_identity="$2"
  local entitlements_path="${3:-}"
  local -a extra_flags=()

  if [[ "${target}" == */Downloader.xpc ]]; then
    extra_flags+=(--preserve-metadata=entitlements)
  elif [[ -n "${entitlements_path}" ]]; then
    extra_flags+=(--entitlements "${entitlements_path}")
  fi

  if [[ -n "${sign_identity}" ]]; then
    codesign \
      --force \
      --options runtime \
      --timestamp \
      ${extra_flags[@]+"${extra_flags[@]}"} \
      --sign "${sign_identity}" \
      "${target}"
  else
    codesign \
      --force \
      ${extra_flags[@]+"${extra_flags[@]}"} \
      --sign - \
      "${target}" >/dev/null
  fi
}

collect_nested_sign_targets() {
  local contents_dir="$1"
  local main_exec="$2"

  local raw_list=""
  local item
  while IFS= read -r item; do
    [[ -n "${item}" ]] && raw_list+="${item}"$'\n'
  done < <(
    find "${contents_dir}" \
      \( -name '*.appintents' -o -name '*.lproj' \) -prune -o \
      \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' \
         -o -name '*.bundle' -o -name '*.app' \) -print
  )

  while IFS= read -r item; do
    [[ -n "${item}" ]] && raw_list+="${item}"$'\n'
  done < <(
    find "${contents_dir}" \
      \( -name '*.appintents' -o -name '*.lproj' \) -prune -o \
      -type f \( -name '*.dylib' -o -name '*.so' \) -print
  )

  local subdir
  for subdir in \
    "${contents_dir}/Frameworks" \
    "${contents_dir}/PlugIns" \
    "${contents_dir}/Helpers" \
    "${contents_dir}/XPCServices" \
    "${contents_dir}/Library" \
    "${contents_dir}/Resources" \
    "${contents_dir}/MacOS"; do
    [[ -d "${subdir}" ]] || continue
    while IFS= read -r item; do
      [[ -n "${item}" && "${item}" != "${main_exec}" ]] || continue
      case "${item}" in
        *.xpc/Contents/MacOS/*|*.app/Contents/MacOS/*|*.appex/Contents/MacOS/*)
          continue
          ;;
        *.framework/Versions/*/Sparkle)
          continue
          ;;
      esac
      if file -b "${item}" 2>/dev/null | grep -q "Mach-O"; then
        raw_list+="${item}"$'\n'
      fi
    done < <(
      find "${subdir}" \
        \( -name '*.appintents' -o -name '*.lproj' \) -prune -o \
        -type f -perm -111 ! -name '*.dylib' ! -name '*.so' -print
    )
  done

  if [[ -n "${raw_list}" ]]; then
    printf '%s' "${raw_list}" \
      | awk 'NF && !seen[$0]++ { n = split($0, a, "/"); print n "\t" $0 }' \
      | sort -t$'\t' -k1,1nr -k2,2r \
      | cut -f2-
  fi
}

sign_app_bundle() {
  local app_path="$1"
  local sign_identity="$2"
  local host_entitlements="${3:-}"
  local widget_entitlements="${4:-}"
  local contents_dir="${app_path}/Contents"
  local main_exec="${contents_dir}/MacOS/${APP_NAME}"

  if [[ -n "${sign_identity}" ]]; then
    echo "==> Code signing ${app_path} with Developer ID (inside-out)..."
  else
    echo "==> Ad-hoc signing ${app_path} (inside-out)..."
  fi

  local item
  local ql_entitlements
  ql_entitlements="${PROJECT_DIR}/Extensions/QuickLook/"
  ql_entitlements+="PurePTQuickLook.entitlements"
  while IFS= read -r item; do
    [[ -n "${item}" ]] || continue
    if [[ "${item}" == *"/PurePTQuickLookExtension.appex" ]]; then
      if [[ ! -f "${ql_entitlements}" ]]; then
        err "Quick Look entitlements not found: ${ql_entitlements}"
        return 1
      fi
      codesign_item "${item}" "${sign_identity}" "${ql_entitlements}"
    elif [[ "${item}" == *.appex && -n "${widget_entitlements}" ]]; then
      codesign_item "${item}" "${sign_identity}" "${widget_entitlements}"
    else
      codesign_item "${item}" "${sign_identity}"
    fi
  done < <(collect_nested_sign_targets "${contents_dir}" "${main_exec}")

  if [[ -e "${main_exec}" ]]; then
    codesign_item "${main_exec}" "${sign_identity}" "${host_entitlements}"
  fi
  codesign_item "${app_path}" "${sign_identity}" "${host_entitlements}"
  codesign --verify --deep --strict --verbose=2 "${app_path}"
}

main() (
  local version="${PUREPT_VERSION:-2.6.0}"
  local build_number="${PUREPT_BUILD_NUMBER:-1}"
  local arch="${PUREPT_ARCH:-arm64}"
  local sign_identity="${DEVELOPER_ID_APPLICATION:-}"
  local team_id="${PUREPT_TEAM_ID:-${APPLE_TEAM_ID:-}}"
  local app_group="${PUREPT_APP_GROUP:-}"
  local host_entitlements="${PUREPT_ENTITLEMENTS:-}"
  local widget_entitlements="${PUREPT_WIDGET_ENTITLEMENTS:-}"
  local host_profile="${PUREPT_HOST_PROVISION_PROFILE:-}"
  local widget_profile="${PUREPT_WIDGET_PROVISION_PROFILE:-}"
  local embed_widget="${PUREPT_EMBED_WIDGET_EXTENSION:-0}"
  local embed_quicklook="${PUREPT_EMBED_QUICKLOOK_EXTENSION:-0}"
  local require_appintents="${PUREPT_REQUIRE_APPINTENTS:-0}"
  local sparkle_framework="${PUREPT_SPARKLE_FRAMEWORK:-}"
  local sparkle_feed_url=""
  sparkle_feed_url="${PUREPT_SPARKLE_FEED_URL:-${DEFAULT_SPARKLE_FEED_URL}}"
  local sparkle_public_ed_key=""
  sparkle_public_ed_key="${PUREPT_SPARKLE_PUBLIC_ED_KEY:-}"
  if [[ -z "${sparkle_public_ed_key}" ]]; then
    sparkle_public_ed_key="${SPARKLE_EDDSA_PUBLIC_KEY:-}"
  fi
  local require_sparkle="${PUREPT_REQUIRE_SPARKLE:-0}"
  local output_app=""

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --version)
        [[ "$#" -ge 2 ]] || { err "--version requires a value."; exit 2; }
        version="$2"
        shift 2
        ;;
      --build)
        [[ "$#" -ge 2 ]] || { err "--build requires a value."; exit 2; }
        build_number="$2"
        shift 2
        ;;
      --arch)
        [[ "$#" -ge 2 ]] || { err "--arch requires a value."; exit 2; }
        arch="$2"
        shift 2
        ;;
      --sign-identity)
        [[ "$#" -ge 2 ]] || { err "--sign-identity requires a value."; exit 2; }
        sign_identity="$2"
        shift 2
        ;;
      --team-id)
        [[ "$#" -ge 2 ]] || { err "--team-id requires a value."; exit 2; }
        team_id="$2"
        shift 2
        ;;
      --app-group)
        [[ "$#" -ge 2 ]] || { err "--app-group requires a value."; exit 2; }
        app_group="$2"
        shift 2
        ;;
      --entitlements)
        [[ "$#" -ge 2 ]] || { err "--entitlements requires a value."; exit 2; }
        host_entitlements="$2"
        shift 2
        ;;
      --widget-entitlements)
        [[ "$#" -ge 2 ]] || {
          err "--widget-entitlements requires a value."
          exit 2
        }
        widget_entitlements="$2"
        shift 2
        ;;
      --host-provision-profile)
        [[ "$#" -ge 2 ]] || {
          err "--host-provision-profile requires a value."
          exit 2
        }
        host_profile="$2"
        shift 2
        ;;
      --widget-provision-profile)
        [[ "$#" -ge 2 ]] || {
          err "--widget-provision-profile requires a value."
          exit 2
        }
        widget_profile="$2"
        shift 2
        ;;
      --embed-widget-extension)
        embed_widget=1
        shift
        ;;
      --embed-quicklook-extension)
        embed_quicklook=1
        shift
        ;;
      --output)
        [[ "$#" -ge 2 ]] || { err "--output requires a value."; exit 2; }
        output_app="$2"
        shift 2
        ;;
      --require-appintents)
        require_appintents=1
        shift
        ;;
      --sparkle-framework)
        [[ "$#" -ge 2 ]] || {
          err "--sparkle-framework requires a value."
          exit 2
        }
        sparkle_framework="$2"
        shift 2
        ;;
      --sparkle-feed-url)
        [[ "$#" -ge 2 ]] || {
          err "--sparkle-feed-url requires a value."
          exit 2
        }
        sparkle_feed_url="$2"
        shift 2
        ;;
      --sparkle-public-ed-key)
        [[ "$#" -ge 2 ]] || {
          err "--sparkle-public-ed-key requires a value."
          exit 2
        }
        sparkle_public_ed_key="$2"
        shift 2
        ;;
      --require-sparkle)
        require_sparkle=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        err "Unknown option: $1"
        usage >&2
        exit 2
        ;;
      *)
        if [[ -n "${output_app}" ]]; then
          err "Unexpected extra positional argument: $1"
          usage >&2
          exit 2
        fi
        output_app="$1"
        shift
        ;;
    esac
  done

  if [[ -z "${output_app}" ]]; then
    output_app="${PROJECT_DIR}/${APP_NAME}.app"
  else
    output_app="$(strip_trailing_slashes "${output_app}")"
  fi

  validate_output_app_path "${output_app}"
  validate_version "${version}"
  validate_build_number "${build_number}"
  validate_arch "${arch}"
  local widget_opt=""
  widget_opt="$(resolve_widget_swift_opt)" || exit 2
  if [[ "${widget_opt}" == "-Onone" && -n "${sign_identity}" ]]; then
    err "PUREPT_WIDGET_SWIFT_OPT=-Onone is disallowed with --sign-identity."
    exit 2
  fi
  validate_sparkle_feed_url "${sparkle_feed_url}"
  validate_sparkle_public_ed_key "${sparkle_public_ed_key}"

  local identity_team_id=""
  if [[ -n "${sign_identity}" ]]; then
    identity_team_id="$(extract_team_id_from_identity "${sign_identity}")"
  fi
  if [[ -n "${team_id}" && -n "${identity_team_id}" \
    && "${team_id}" != "${identity_team_id}" ]]; then
    err "--team-id '${team_id}' does not match Team ID" \
      "'${identity_team_id}' in --sign-identity."
    exit 2
  fi
  if [[ -z "${team_id}" && -n "${identity_team_id}" ]]; then
    team_id="${identity_team_id}"
  fi

  if [[ -n "${widget_profile}" && "${embed_widget}" -ne 1 ]]; then
    err "--widget-provision-profile requires --embed-widget-extension."
    exit 2
  fi
  if [[ "${embed_widget}" -eq 1 ]] \
    && { [[ -n "${host_profile}" && -z "${widget_profile}" ]] \
      || [[ -z "${host_profile}" && -n "${widget_profile}" ]]; }; then
    err "Both --host-provision-profile and --widget-provision-profile" \
      "are required when provisioning the widget extension."
    exit 2
  fi

  local resolved_app_group
  resolved_app_group="$(
    resolve_widget_app_group \
      "${app_group}" "${team_id}" "${sign_identity}" "${embed_widget}"
  )"
  if [[ "${embed_widget}" -eq 1 && -n "${sign_identity}" ]]; then
    if [[ -z "${resolved_app_group}" ]]; then
      err "--embed-widget-extension with --sign-identity requires a Team ID" \
        "or --app-group for a team-prefixed App Group."
      exit 2
    fi
    if [[ -n "${team_id}" && "${resolved_app_group}" != "${team_id}."* ]]; then
      err "App Group '${resolved_app_group}' must start with Team ID" \
        "prefix '${team_id}.' when signing with --sign-identity."
      exit 2
    fi
    if [[ -z "${team_id}" \
      && ! "${resolved_app_group}" =~ ^[A-Z0-9]{10}\. ]]; then
      err "--embed-widget-extension with --sign-identity requires a Team ID" \
        "or team-prefixed --app-group."
      exit 2
    fi
  fi

  # SwiftPM releases its build lock before we copy the products. Serialize
  # packaging in this checkout through the copy and signing steps. The shell
  # keeps the descriptor open, so the lock is released even on failure.
  mkdir -p "${BUILD_DIR}"
  exec 9>>"${BUILD_DIR}/package.lock"
  python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'

  local rendered_host_entitlements=""
  if [[ -z "${host_entitlements}" ]] \
    && { [[ "${embed_widget}" -eq 1 ]] \
      || [[ -n "${sign_identity}" && -n "${resolved_app_group}" ]]; }; then
    local default_host_ent
    default_host_ent="${PROJECT_DIR}/Extensions/Widget/PurePT.entitlements"
    if [[ -f "${default_host_ent}" ]]; then
      host_entitlements="${default_host_ent}"
    fi
  fi
  if [[ -n "${host_entitlements}" ]]; then
    rendered_host_entitlements="${BUILD_DIR}/PurePT.rendered.entitlements"
    render_entitlements_plist \
      "${host_entitlements}" \
      "${rendered_host_entitlements}" \
      "${team_id}" \
      "${resolved_app_group}"
  fi

  local rendered_widget_entitlements=""
  if [[ "${embed_widget}" -eq 1 ]]; then
    if [[ -z "${widget_entitlements}" ]]; then
      widget_entitlements="${PROJECT_DIR}/Extensions/Widget/"
      widget_entitlements+="PurePTWidget.entitlements"
    fi
    rendered_widget_entitlements="${BUILD_DIR}/PurePTWidget.rendered"
    rendered_widget_entitlements+=".entitlements"
    render_entitlements_plist \
      "${widget_entitlements}" \
      "${rendered_widget_entitlements}" \
      "${team_id}" \
      "${resolved_app_group}"
  fi

  # A rebuild may reuse profiles embedded in the app about to be replaced.
  # Validate and embed the same bytes, even if the originals change.
  if [[ -n "${host_profile}" ]]; then
    local profile_dir
    mkdir -p "${BUILD_DIR}"
    profile_dir="$(mktemp -d "${BUILD_DIR}/profiles.XXXXXX")"
    trap 'rm -rf "${profile_dir}"' EXIT
    install -m 0600 "${host_profile}" "${profile_dir}/host.provisionprofile"
    host_profile="${profile_dir}/host.provisionprofile"
    if [[ -n "${widget_profile}" ]]; then
      install -m 0600 "${widget_profile}" \
        "${profile_dir}/widget.provisionprofile"
      widget_profile="${profile_dir}/widget.provisionprofile"
    fi
  fi

  validate_provision_profile_pair \
    "${host_profile}" \
    "${widget_profile}" \
    "${team_id}" \
    "${rendered_host_entitlements}" \
    "${rendered_widget_entitlements}"

  if [[ -n "${sparkle_framework}" ]]; then
    local resolved_explicit_fw
    resolved_explicit_fw="$(
      resolve_sparkle_framework "${sparkle_framework}" ""
    )"
    SPARKLE_FRAMEWORK_SEARCH_DIR="$(dirname "${resolved_explicit_fw}")"
  else
    local prebuild_fw=""
    if prebuild_fw="$(
      resolve_sparkle_framework "" "" 2>/dev/null || true
    )" && [[ -n "${prebuild_fw}" ]]; then
      SPARKLE_FRAMEWORK_SEARCH_DIR="$(dirname "${prebuild_fw}")"
    fi
  fi

  echo "==> Building ${APP_NAME} ${version} (${build_number}) [${arch}]..."
  local binary_path
  binary_path="$(build_release_binary "${arch}")"

  if [[ -z "${SPARKLE_FRAMEWORK_SEARCH_DIR}" ]]; then
    local discovered_fw=""
    if discovered_fw="$(
      resolve_sparkle_framework "" "${binary_path}" 2>/dev/null || true
    )" && [[ -n "${discovered_fw}" ]]; then
      SPARKLE_FRAMEWORK_SEARCH_DIR="$(dirname "${discovered_fw}")"
    fi
  fi

  echo "==> Packaging ${output_app}..."
  rm -rf "${output_app}"
  mkdir -p "${output_app}/Contents/MacOS" "${output_app}/Contents/Resources"

  local app_exec="${output_app}/Contents/MacOS/${APP_NAME}"
  cp "${binary_path}" "${app_exec}"
  chmod +x "${app_exec}"

  bundle_helper_binaries \
    "${output_app}/Contents/Helpers" \
    "${arch}" \
    "${binary_path}" \
    "${version}" \
    "${build_number}"

  if [[ "${embed_widget}" -eq 1 ]]; then
    bundle_widget_extension \
      "${output_app}/Contents/PlugIns" \
      "${arch}" \
      "${version}" \
      "${build_number}" \
      "${resolved_app_group}"
    embed_provision_profile \
      "${widget_profile}" \
      "${output_app}/Contents/PlugIns/PurePTWidgetExtension.appex/Contents"
  fi
  if [[ "${embed_quicklook}" -eq 1 ]]; then
    bundle_quicklook_extension \
      "${output_app}/Contents/PlugIns" \
      "${arch}" \
      "${version}" \
      "${build_number}"
  fi
  embed_provision_profile "${host_profile}" "${output_app}/Contents"

  embed_sparkle_framework \
    "${app_exec}" \
    "${output_app}/Contents/Frameworks" \
    "${binary_path}" \
    "${sparkle_framework}" \
    "${require_sparkle}"

  generate_app_icon "${output_app}/Contents/Resources"
  bundle_localizations "${output_app}/Contents/Resources"
  bundle_static_resources "${output_app}/Contents/Resources"
  write_info_plist \
    "${output_app}/Contents/Info.plist" \
    "${version}" \
    "${build_number}" \
    "${sparkle_feed_url}" \
    "${sparkle_public_ed_key}" \
    "${resolved_app_group}"
  extract_appintents_metadata \
    "${app_exec}" \
    "${output_app}/Contents/Resources" \
    "${arch}" \
    "${require_appintents}" \
    "${binary_path}"
  sign_app_bundle \
    "${output_app}" \
    "${sign_identity}" \
    "${rendered_host_entitlements}" \
    "${rendered_widget_entitlements}"

  echo "✅ Successfully created: ${output_app}"
  echo "   Launch with: open \"${output_app}\""
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
