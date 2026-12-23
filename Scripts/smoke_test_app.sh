#!/usr/bin/env bash
#
# Validates a packaged PurePT.app bundle (signature, Info.plist, resources,
# localizations) and performs an isolated launch stability & clean-exit check.
#
# Usage:
#   ./Scripts/smoke_test_app.sh [options] [app_path]
#
# Options:
#   --launch-seconds <sec>  Seconds to wait before SIGTERM (default: 3)
#   --skip-launch           Run static bundle & codesign checks only
#   --require-appintents    Require Contents/Resources/Metadata.appintents
#   --require-sparkle       Require embedded Sparkle.framework & metadata
#   -h, --help              Show this help message

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly PLIST_BUDDY="/usr/libexec/PlistBuddy"

TEMP_HOME=""
APP_PID=""
SMOKE_SUITE=""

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

usage() {
  cat <<EOF
Usage: $0 [options] [app_path]

Options:
  --launch-seconds <sec>  Stability window in seconds (default: 3)
  --skip-launch           Run static bundle and signature checks only
  --require-appintents    Require Contents/Resources/Metadata.appintents
  --require-sparkle       Require embedded Sparkle.framework & metadata
  -h, --help              Show this help message
EOF
}

cleanup() {
  if [[ -n "${APP_PID}" ]] && kill -0 "${APP_PID}" 2>/dev/null; then
    kill -TERM "${APP_PID}" 2>/dev/null || true
    sleep 0.5
    if kill -0 "${APP_PID}" 2>/dev/null; then
      kill -KILL "${APP_PID}" 2>/dev/null || true
    fi
    wait "${APP_PID}" 2>/dev/null || true
  fi
  if [[ -n "${SMOKE_SUITE}" ]]; then
    defaults delete "${SMOKE_SUITE}" >/dev/null 2>&1 || true
    rm -f "${HOME}/Library/Preferences/${SMOKE_SUITE}.plist" \
      >/dev/null 2>&1 || true
  fi
  if [[ -n "${TEMP_HOME}" ]] && [[ -d "${TEMP_HOME}" ]]; then
    rm -rf "${TEMP_HOME}"
  fi
}

plist_print() {
  local plist_path="$1"
  local key_path="$2"
  "${PLIST_BUDDY}" -c "Print ${key_path}" "${plist_path}"
}

assert_plist_equals() {
  local plist_path="$1"
  local key_path="$2"
  local expected="$3"
  local actual
  actual="$(plist_print "${plist_path}" "${key_path}")"
  if [[ "${actual}" != "${expected}" ]]; then
    err "Info.plist ${key_path} mismatch:" \
      "got '${actual}', expected '${expected}'."
    return 1
  fi
}

assert_plist_contains() {
  local plist_path="$1"
  local key_path="$2"
  local expected="$3"
  local output
  output="$(plist_print "${plist_path}" "${key_path}")"
  if ! grep -qE "(^|[[:space:]])${expected}([[:space:]]|$)" <<<"${output}"; then
    err "Info.plist ${key_path} missing expected value '${expected}'."
    return 1
  fi
}

assert_plist_absent() {
  local plist_path="$1"
  local key_path="$2"
  if plist_print "${plist_path}" "${key_path}" >/dev/null 2>&1; then
    err "Info.plist ${key_path} must not be present."
    return 1
  fi
}

validate_bundle_structure() {
  local app_path="$1"
  local app_exec="${app_path}/Contents/MacOS/PurePT"

  if [[ ! -d "${app_path}" ]]; then
    err "App bundle not found: ${app_path}"
    return 1
  fi
  if [[ ! -x "${app_exec}" ]]; then
    err "App executable missing or not executable: ${app_exec}"
    return 1
  fi

  echo "==> Verifying code signature on ${app_path}..."
  codesign --verify --deep --strict --verbose=2 "${app_path}"
}

validate_helper_binaries() {
  local app_path="$1"
  local info_plist="${app_path}/Contents/Info.plist"
  if [[ ! -f "${info_plist}" ]]; then
    err "Missing Info.plist: ${info_plist}"
    return 1
  fi
  local expected_version=""
  if ! expected_version="$(plist_print "${info_plist}" \
    ":CFBundleShortVersionString")" || [[ -z "${expected_version}" ]]; then
    err "Info.plist missing or empty :CFBundleShortVersionString."
    return 1
  fi

  local helpers_dir="${app_path}/Contents/Helpers"
  local helper_name
  for helper_name in purept purept-mcp; do
    local helper_bin="${helpers_dir}/${helper_name}"
    if [[ ! -x "${helper_bin}" ]]; then
      err "Helper executable missing or not executable: ${helper_bin}"
      return 1
    fi
    local rpaths
    rpaths="$(otool -l "${helper_bin}" 2>/dev/null || true)"
    if grep -Fq "/.build/" <<<"${rpaths}"; then
      err "Helper ${helper_name} contains forbidden /.build/ LC_RPATH."
      return 1
    fi
    local ver_out=""
    if ! ver_out="$("${helper_bin}" --version 2>&1)"; then
      err "Helper ${helper_name} --version failed: ${ver_out}"
      return 1
    fi
    local expected_ver_out="${helper_name} ${expected_version}"
    if [[ "${ver_out}" != "${expected_ver_out}" ]]; then
      err "Helper ${helper_name} --version mismatch:" \
        "got '${ver_out}', expected '${expected_ver_out}'."
      return 1
    fi
    if [[ "${helper_name}" == "purept-mcp" ]]; then
      local init_req
      init_req='{"jsonrpc":"2.0","id":1,"method":"initialize",'
      init_req+='"params":{"protocolVersion":"2025-03-26"}}'
      local init_out=""
      if ! init_out="$(printf '%s\n' "${init_req}" | "${helper_bin}")"; then
        err "Helper purept-mcp initialize request failed."
        return 1
      fi
      if ! printf '%s\n' "${init_out}" | python3 -c '
import json
import sys

expected_name = sys.argv[1]
expected_ver = sys.argv[2]
raw = sys.stdin.read()
lines = [line for line in raw.splitlines() if line.strip()]
if len(lines) != 1:
  raise SystemExit(f"expected 1 JSON line, got {len(lines)}")
msg = json.loads(lines[0])
rpc_err = msg.get("error")
if rpc_err is not None:
  raise SystemExit(f"unexpected JSON-RPC error: {rpc_err}")
info = msg.get("result", {}).get("serverInfo", {})
name = info.get("name")
ver = info.get("version")
if name != expected_name:
  raise SystemExit(f"name mismatch: got {name!r}, expected {expected_name!r}")
if ver != expected_ver:
  raise SystemExit(f"version mismatch: got {ver!r}, expected {expected_ver!r}")
' "purept-mcp" "${expected_version}"; then
        err "Helper purept-mcp initialize serverInfo mismatch."
        return 1
      fi
    fi
  done
}

validate_info_plist() {
  local plist_path="$1"

  if [[ ! -f "${plist_path}" ]]; then
    err "Missing Info.plist: ${plist_path}"
    return 1
  fi

  echo "==> Validating Info.plist..."
  plutil -lint "${plist_path}" >/dev/null

  assert_plist_equals "${plist_path}" ":CFBundleIdentifier" "com.purept.app"
  assert_plist_equals "${plist_path}" ":CFBundleExecutable" "PurePT"
  assert_plist_equals "${plist_path}" ":CFBundleIconFile" "AppIcon"
  assert_plist_equals \
    "${plist_path}" ":NSAppTransportSecurity:NSAllowsArbitraryLoads" "true"
  assert_plist_absent \
    "${plist_path}" ":NSAppTransportSecurity:NSAllowsLocalNetworking"
  assert_plist_contains "${plist_path}" ":CFBundleURLTypes" "magnet"
  assert_plist_contains "${plist_path}" ":CFBundleURLTypes" "purept"
  assert_plist_contains "${plist_path}" ":CFBundleDocumentTypes" "torrent"
  assert_plist_contains \
    "${plist_path}" ":CFBundleDocumentTypes" "org.bittorrent.torrent"
  assert_plist_equals \
    "${plist_path}" ":CFBundleDocumentTypes:0:LSHandlerRank" "Default"
  assert_plist_equals \
    "${plist_path}" \
    ":UTImportedTypeDeclarations:0:UTTypeIdentifier" \
    "org.bittorrent.torrent"
  assert_plist_contains \
    "${plist_path}" ":UTImportedTypeDeclarations:0:UTTypeConformsTo" \
    "public.data"
  local ext_key
  ext_key=":UTImportedTypeDeclarations:0:UTTypeTagSpecification"
  ext_key="${ext_key}:public.filename-extension"
  assert_plist_contains "${plist_path}" "${ext_key}" "torrent"
  assert_plist_contains \
    "${plist_path}" \
    ":UTImportedTypeDeclarations:0:UTTypeTagSpecification:public.mime-type" \
    "application/x-bittorrent"
  assert_plist_contains "${plist_path}" ":CFBundleLocalizations" "en"
  assert_plist_contains "${plist_path}" ":CFBundleLocalizations" "es"
  assert_plist_contains "${plist_path}" ":CFBundleLocalizations" "zh-Hans"

  local feed_url
  feed_url="$(plist_print "${plist_path}" ":SUFeedURL")"
  local feed_pattern='^https://[^/:@[:space:]?#]+(:443)?(/.*)?$'
  if [[ ! "${feed_url}" =~ ${feed_pattern} ]]; then
    err "Info.plist :SUFeedURL must be https:// (got '${feed_url}')."
    return 1
  fi
  assert_plist_equals "${plist_path}" ":SUEnableAutomaticChecks" "true"
  assert_plist_equals "${plist_path}" ":SUScheduledCheckInterval" "86400"

  if plist_print "${plist_path}" ":SUPublicEDKey" >/dev/null 2>&1; then
    local pub_key
    pub_key="$(plist_print "${plist_path}" ":SUPublicEDKey")"
    local b64_pattern='^[A-Za-z0-9+/]+=*$'
    if [[ ! "${pub_key}" =~ ${b64_pattern} ]]; then
      err "Info.plist :SUPublicEDKey is not valid base64."
      return 1
    fi
    local decoded_len
    decoded_len="$(
      printf '%s' "${pub_key}" | base64 --decode 2>/dev/null | wc -c | tr -d ' '
    )"
    if [[ "${decoded_len}" -ne 32 ]]; then
      err "Info.plist :SUPublicEDKey must decode to 32 bytes" \
        "(got ${decoded_len})."
      return 1
    fi
  fi
}

validate_sparkle_framework() {
  local app_path="$1"
  local require_sparkle="${2:-0}"
  local app_exec="${app_path}/Contents/MacOS/PurePT"
  local sparkle_fw="${app_path}/Contents/Frameworks/Sparkle.framework"

  local links_sparkle=0
  if otool -L "${app_exec}" 2>/dev/null | grep -q 'Sparkle\.framework'; then
    links_sparkle=1
  fi

  if [[ "${require_sparkle}" -eq 1 && "${links_sparkle}" -ne 1 ]]; then
    err "PurePT executable does not link Sparkle.framework (otool -L)."
    return 1
  fi

  if [[ "${require_sparkle}" -eq 1 || "${links_sparkle}" -eq 1 ]]; then
    if [[ ! -d "${sparkle_fw}" ]]; then
      err "Missing embedded Sparkle.framework: ${sparkle_fw}"
      return 1
    fi
  fi

  if [[ -d "${sparkle_fw}" || "${links_sparkle}" -eq 1 ]]; then
    echo "==> Validating embedded Sparkle.framework and rpaths..."
    if [[ ! -e "${sparkle_fw}/Sparkle" ]]; then
      err "Embedded Sparkle.framework missing binary:" \
        "${sparkle_fw}/Sparkle"
      return 1
    fi
    local rpaths
    rpaths="$(
      otool -l "${app_exec}" 2>/dev/null | awk '
        /cmd LC_RPATH/ { in_rpath=1; next }
        in_rpath && /^[[:space:]]*path / {
          line=$0
          sub(/^[[:space:]]*path /, "", line)
          sub(/ \(offset [0-9]+\)$/, "", line)
          print line
          in_rpath=0
        }
      '
    )"
    if ! grep -Fxq "@executable_path/../Frameworks" <<<"${rpaths}"; then
      err "PurePT executable missing @executable_path/../Frameworks LC_RPATH."
      return 1
    fi
    if grep -Fq "/.build/" <<<"${rpaths}"; then
      err "PurePT executable contains forbidden /.build/ LC_RPATH."
      return 1
    fi
  fi
}

validate_appintents_metadata() {
  local resources_dir="$1"
  local require_appintents="${2:-0}"
  local metadata_dir="${resources_dir}/Metadata.appintents"

  local should_require=0
  if [[ "${require_appintents}" -eq 1 || -e "${metadata_dir}" ]]; then
    should_require=1
  elif xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
    should_require=1
  fi

  if [[ "${should_require}" -eq 0 ]]; then
    echo "==> Skipping Metadata.appintents check" \
      "(appintentsmetadataprocessor unavailable)."
    return 0
  fi

  if [[ ! -d "${metadata_dir}" ]]; then
    err "Missing Metadata.appintents directory: ${metadata_dir}"
    return 1
  fi

  local file
  for file in extract.actionsdata version.json; do
    local target="${metadata_dir}/${file}"
    if [[ ! -s "${target}" ]]; then
      err "Missing or empty AppIntents metadata file: ${target}"
      return 1
    fi
    plutil -convert json -o /dev/null "${target}"
  done
}

validate_resources() {
  local resources_dir="$1"
  local require_appintents="${2:-0}"
  local icon_path="${resources_dir}/AppIcon.icns"
  local xcstrings_path="${resources_dir}/Localizable.xcstrings"
  local dict_path="${resources_dir}/TrackerErrorDictionary.json"

  echo "==> Validating bundle resources and localizations..."
  local redundant_bundle
  for redundant_bundle in PurePT_PurePT.bundle PurePT_PurePTCore.bundle; do
    if [[ -e "${resources_dir}/${redundant_bundle}" ]]; then
      err "Redundant ${redundant_bundle} must not exist in ${resources_dir}."
      return 1
    fi
  done

  if [[ ! -s "${icon_path}" ]]; then
    err "Missing or empty AppIcon.icns: ${icon_path}"
    return 1
  fi

  if [[ ! -s "${xcstrings_path}" ]]; then
    err "Missing or empty Localizable.xcstrings: ${xcstrings_path}"
    return 1
  fi
  plutil -convert json -o /dev/null "${xcstrings_path}"
  if ! grep -q '"strings"' "${xcstrings_path}"; then
    err "Localizable.xcstrings does not contain 'strings' catalog entries."
    return 1
  fi

  if [[ ! -s "${dict_path}" ]]; then
    err "Missing or empty TrackerErrorDictionary.json: ${dict_path}"
    return 1
  fi
  plutil -convert json -o /dev/null "${dict_path}"
  if ! grep -q '"entries"' "${dict_path}"; then
    err "TrackerErrorDictionary.json does not contain 'entries'."
    return 1
  fi

  local locale
  for locale in en es zh-Hans; do
    local strings_file="${resources_dir}/${locale}.lproj/Localizable.strings"
    if [[ ! -s "${strings_file}" ]]; then
      err "Missing or empty localization file: ${strings_file}"
      return 1
    fi
    plutil -lint "${strings_file}" >/dev/null
  done

  validate_appintents_metadata "${resources_dir}" "${require_appintents}"
}

verify_isolated_launch() {
  local app_exec="$1"
  local launch_seconds="$2"

  TEMP_HOME="$(mktemp -d "${TMPDIR:-/tmp}/purept-smoke.XXXXXX")"
  mkdir -p \
    "${TEMP_HOME}/Library/Preferences" \
    "${TEMP_HOME}/Library/Application Support" \
    "${TEMP_HOME}/Library/Caches" \
    "${TEMP_HOME}/Downloads"

  SMOKE_SUITE="com.purept.smoke.$$.${RANDOM}"
  local launch_log="${TEMP_HOME}/launch.log"
  echo "==> Launching PurePT in isolated smoke mode (${launch_seconds}s)..."

  HOME="${TEMP_HOME}" \
  XDG_CONFIG_HOME="${TEMP_HOME}/.config" \
  PUREPT_SMOKE_TEST=1 \
  PUREPT_SMOKE_DEFAULTS_SUITE="${SMOKE_SUITE}" \
  "${app_exec}" \
    -ApplePersistenceIgnoreState YES \
    >"${launch_log}" 2>&1 &
  APP_PID=$!

  local total_ticks=$((launch_seconds * 4))
  local tick=0
  while [[ "${tick}" -lt "${total_ticks}" ]]; do
    if ! kill -0 "${APP_PID}" 2>/dev/null; then
      local early_status=0
      wait "${APP_PID}" || early_status=$?
      APP_PID=""
      err "PurePT exited early during launch (status=${early_status})."
      if [[ -s "${launch_log}" ]]; then
        err "Launch log:"
        cat "${launch_log}" >&2
      fi
      return 1
    fi
    sleep 0.25
    tick=$((tick + 1))
  done

  echo "==> Sending SIGTERM to PurePT (pid=${APP_PID})..."
  kill -TERM "${APP_PID}"

  local wait_tick=0
  while [[ "${wait_tick}" -lt 25 ]]; do
    if ! kill -0 "${APP_PID}" 2>/dev/null; then
      break
    fi
    sleep 0.2
    wait_tick=$((wait_tick + 1))
  done

  if kill -0 "${APP_PID}" 2>/dev/null; then
    err "PurePT did not exit within 5s after SIGTERM; escalating to SIGKILL."
    kill -KILL "${APP_PID}" 2>/dev/null || true
    wait "${APP_PID}" 2>/dev/null || true
    APP_PID=""
    return 1
  fi

  local exit_status=0
  wait "${APP_PID}" || exit_status=$?
  APP_PID=""

  if [[ "${exit_status}" -ne 0 ]] && [[ "${exit_status}" -ne 143 ]]; then
    err "PurePT terminated with unexpected status ${exit_status}."
    if [[ -s "${launch_log}" ]]; then
      err "Launch log:"
      cat "${launch_log}" >&2
    fi
    return 1
  fi
}

main() {
  trap cleanup EXIT

  local launch_seconds=3
  local skip_launch=0
  local require_appintents=0
  local require_sparkle=0
  local app_path=""

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --launch-seconds)
        if [[ "$#" -lt 2 ]]; then
          err "--launch-seconds requires a value."
          exit 2
        fi
        launch_seconds="$2"
        if [[ ! "${launch_seconds}" =~ ^[1-9][0-9]*$ ]]; then
          err "Invalid --launch-seconds '${launch_seconds}';" \
            "expected positive integer."
          exit 2
        fi
        shift 2
        ;;
      --skip-launch)
        skip_launch=1
        shift
        ;;
      --require-appintents)
        require_appintents=1
        shift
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
        if [[ -n "${app_path}" ]]; then
          err "Unexpected positional argument: $1"
          usage >&2
          exit 2
        fi
        app_path="$1"
        shift
        ;;
    esac
  done

  if [[ -z "${app_path}" ]]; then
    app_path="${PROJECT_DIR}/PurePT.app"
  else
    app_path="$(strip_trailing_slashes "${app_path}")"
  fi

  validate_bundle_structure "${app_path}"
  validate_info_plist "${app_path}/Contents/Info.plist"
  validate_helper_binaries "${app_path}"
  validate_sparkle_framework "${app_path}" "${require_sparkle}"
  validate_resources "${app_path}/Contents/Resources" "${require_appintents}"

  if [[ "${skip_launch}" -eq 0 ]]; then
    local app_exec="${app_path}/Contents/MacOS/PurePT"
    verify_isolated_launch "${app_exec}" "${launch_seconds}"
  else
    echo "==> Skipping launch stability check (--skip-launch)."
  fi

  echo "✅ PurePT.app smoke test passed: ${app_path}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
