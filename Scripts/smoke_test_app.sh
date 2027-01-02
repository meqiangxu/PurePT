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
#   --require-appintents           Require Metadata.appintents directory
#   --require-sparkle              Require embedded Sparkle.framework & metadata
#   --require-widget-extension     Require PurePTWidgetExtension.appex
#   --forbid-widget-extension      Fail if PurePTWidgetExtension.appex exists
#   --require-widget-provisioning  Require non-ad-hoc signing & profiles
#   --require-quicklook-extension  Require PurePTQuickLookExtension.appex
#   --forbid-quicklook-extension   Fail if PurePTQuickLookExtension.appex exists
#   -h, --help                     Show this help message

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
  --require-appintents           Require Contents/Resources/Metadata.appintents
  --require-sparkle              Require embedded Sparkle.framework & metadata
  --require-widget-extension     Require & validate PurePTWidgetExtension.appex
  --forbid-widget-extension      Fail if PurePTWidgetExtension.appex exists
  --require-widget-provisioning  Require non-ad-hoc signing & matching profiles
  --require-quicklook-extension  Require & validate Quick Look .appex
  --forbid-quicklook-extension   Fail if PurePTQuickLookExtension.appex exists
  -h, --help                     Show this help message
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

validate_binary_entitlements() {
  local label="$1"
  local bin_path="$2"
  local forbid_app_groups="$3"
  local raw_entitlements=""
  if ! raw_entitlements="$(
    codesign -d --entitlements - --xml "${bin_path}" 2>/dev/null
  )"; then
    err "Could not inspect signed entitlements on ${label}."
    return 1
  fi
  if [[ -z "${raw_entitlements}" ]]; then
    return 0
  fi
  if grep -Fq "<key>keychain-access-groups</key>" <<<"${raw_entitlements}"; then
    err "${label} carries unexpected keychain-access-groups entitlement."
    return 1
  fi
  if [[ "${forbid_app_groups}" -eq 1 ]] \
    && grep -Fq "<key>com.apple.security.application-groups</key>" \
      <<<"${raw_entitlements}"; then
    local expected_group="${4:-}"
    if [[ -z "${expected_group}" || "${expected_group}" == *'$('* ]] \
      || ! python3 -c '
import plistlib, sys
entitlements = plistlib.load(sys.stdin.buffer)
groups = entitlements["com.apple.security.application-groups"]
sys.exit(groups != [sys.argv[1]])
' "${expected_group}" <<<"${raw_entitlements}"; then
      err "${label} carries unexpected com.apple.security.application-groups" \
        "entitlement."
      return 1
    fi
  fi
}

validate_helper_entitlements() {
  local app_path="$1"
  local helpers_dir="${app_path}/Contents/Helpers"
  local helper_name
  for helper_name in purept purept-mcp; do
    validate_binary_entitlements \
      "Helper ${helper_name}" "${helpers_dir}/${helper_name}" 1
  done
  local deny_groups=1
  if [[ -d "${app_path}/Contents/PlugIns/PurePTWidgetExtension.appex" ]]; then
    # The widget check validates the shared group against the host.
    deny_groups=0
  fi
  # Developer ID hosts can carry the configured group even without a widget.
  local group=""
  group="$(
    plist_print "${app_path}/Contents/Info.plist" ":PurePTAppGroupIdentifier" \
      2>/dev/null || true
  )"
  validate_binary_entitlements "PurePT.app" "${app_path}" "${deny_groups}" \
    "${group}"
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
    "${plist_path}" ":CFBundleDocumentTypes:0:CFBundleTypeIconFile" "AppIcon"
  assert_plist_equals \
    "${plist_path}" ":CFBundleDocumentTypes:0:LSHandlerRank" "Default"
  assert_plist_equals \
    "${plist_path}" \
    ":UTImportedTypeDeclarations:0:UTTypeIdentifier" \
    "org.bittorrent.torrent"
  assert_plist_equals \
    "${plist_path}" \
    ":UTImportedTypeDeclarations:0:UTTypeIconFile" \
    "AppIcon"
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
    plutil -lint "${strings_file}" >/dev/null || return 1
  done

  validate_appintents_metadata "${resources_dir}" "${require_appintents}"
}

plist_read_string_array() {
  local plist_path="$1"
  local key_path="$2"
  local idx=0
  local value
  while value="$(
    "${PLIST_BUDDY}" -c "Print ${key_path}:${idx}" "${plist_path}" \
      2>/dev/null
  )"; do
    printf '%s\n' "${value}"
    idx=$((idx + 1))
  done
}

extract_signing_team_id() {
  local target="$1"
  local info
  info="$(codesign -dv "${target}" 2>&1 || true)"
  local line
  line="$(grep -m 1 '^TeamIdentifier=' <<<"${info}" || true)"
  local tid="${line#TeamIdentifier=}"
  if [[ "${tid}" == "not set" ]]; then
    tid=""
  fi
  printf '%s\n' "${tid}"
}

is_adhoc_signed() {
  local target="$1"
  local info
  info="$(codesign -dv "${target}" 2>&1 || true)"
  grep -q '^Signature=adhoc$' <<<"${info}"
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
  plutil -lint "${output_plist}" >/dev/null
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

validate_profile_signer() {
  local target="$1"
  local decoded="$2"
  local prefix="${decoded}.cert-"
  if ! codesign -d --extract-certificates="${prefix}" "${target}" \
    2>/dev/null || [[ ! -s "${prefix}0" ]]; then
    err "Cannot extract signing certificate for ${target}."
    return 1
  fi
  local signer allowed idx=0
  signer="$(base64 -i "${prefix}0")" || return 1
  while allowed="$(
    plutil -extract "DeveloperCertificates.${idx}" raw -expect data \
      -o - "${decoded}" 2>/dev/null
  )"; do
    if [[ "${allowed}" == "${signer}" ]]; then
      return 0
    fi
    idx=$((idx + 1))
  done
  err "Provisioning profile does not authorize the signer of ${target}."
  return 1
}

validate_profile_matches_signed_target() {
  local profile_path="$1"
  local expected_bundle_id="$2"
  local expected_team_id="$3"
  local entitlements_plist="$4"
  local label="$5"
  local require_distribution="${6:-0}"
  local target="${7:-}"

  local tmp_dir
  tmp_dir="$(dirname "${entitlements_plist}")"
  local decoded="${tmp_dir}/${label}.profile.plist"
  decode_provision_profile "${profile_path}" "${decoded}" || return 1
  check_profile_expiration "${decoded}" "${profile_path}" || return 1

  if [[ "${require_distribution}" -eq 1 ]]; then
    if plist_print "${decoded}" ":ProvisionedDevices" >/dev/null 2>&1; then
      err "${label} provisioning profile must be a distribution profile" \
        "(ProvisionedDevices is not allowed)."
      return 1
    fi
    local provisions_all=""
    provisions_all="$(
      plist_print "${decoded}" ":ProvisionsAllDevices" 2>/dev/null || true
    )"
    if [[ "${provisions_all}" != "true" ]]; then
      err "${label} provisioning profile must set" \
        "ProvisionsAllDevices = true for Developer ID releases."
      return 1
    fi
  fi

  local -a prof_teams=()
  local team
  while IFS= read -r team; do
    [[ -n "${team}" ]] && prof_teams+=("${team}")
  done < <(plist_read_string_array "${decoded}" ":TeamIdentifier")
  if [[ "${#prof_teams[@]}" -eq 0 ]]; then
    err "${label} provisioning profile missing TeamIdentifier:" \
      "${profile_path}"
    return 1
  fi

  local matched_team="${prof_teams[0]}"
  if [[ -n "${expected_team_id}" ]]; then
    local found_team=0
    for team in "${prof_teams[@]}"; do
      if [[ "${team}" == "${expected_team_id}" ]]; then
        found_team=1
        matched_team="${team}"
        break
      fi
    done
    if [[ "${found_team}" -ne 1 ]]; then
      err "${label} provisioning profile TeamIdentifier mismatch:" \
        "expected '${expected_team_id}'."
      return 1
    fi
  fi

  local app_id=""
  if ! app_id="$(
    "${PLIST_BUDDY}" \
      -c "Print :Entitlements:com.apple.application-identifier" \
      "${decoded}" 2>/dev/null
  )" || [[ -z "${app_id}" ]]; then
    err "${label} provisioning profile missing application-identifier."
    return 1
  fi
  local expected_app_id="${matched_team}.${expected_bundle_id}"
  if [[ "${app_id}" != "${expected_app_id}" ]]; then
    err "${label} provisioning profile application-identifier mismatch:" \
      "got '${app_id}', expected '${expected_app_id}'."
    return 1
  fi

  local -a req_groups=()
  local grp
  while IFS= read -r grp; do
    [[ -n "${grp}" ]] && req_groups+=("${grp}")
  done < <(
    plist_read_string_array \
      "${entitlements_plist}" ":com.apple.security.application-groups"
  )
  local -a prof_groups=()
  local pgrp
  while IFS= read -r pgrp; do
    [[ -n "${pgrp}" ]] && prof_groups+=("${pgrp}")
  done < <(
    plist_read_string_array \
      "${decoded}" ":Entitlements:com.apple.security.application-groups"
  )
  for grp in ${req_groups[@]+"${req_groups[@]}"}; do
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
      err "${label} provisioning profile omits App Group '${grp}'."
      return 1
    fi
  done
  if [[ "${require_distribution}" -eq 1 ]]; then
    validate_profile_signer "${target}" "${decoded}" || return 1
  fi
  printf '%s\n' "${matched_team}" >"${tmp_dir}/${label}.team"
}

# Mirror PurePTStore.resolveAppGroupIdentifier without runtime overrides.
effective_widget_group() {
  local fallback="${1:-group.com.purept.shared}"
  shift
  local group
  for group in "$@"; do
    case "${group}" in
      group.com.purept.shared|*.group.com.purept.shared)
        printf '%s\n' "${group}"
        return 0 ;;
    esac
  done
  printf '%s\n' "${fallback}"
}

validate_widget_extension() {
  local app_path="$1"
  local require_widget="${2:-0}"
  local forbid_widget="${3:-0}"
  local require_provisioning="${4:-0}"

  local appex_dir="${app_path}/Contents/PlugIns/PurePTWidgetExtension.appex"
  local appex_exec="${appex_dir}/Contents/MacOS/PurePTWidgetExtension"
  local appex_plist="${appex_dir}/Contents/Info.plist"
  local host_plist="${app_path}/Contents/Info.plist"
  local appex_res="${appex_dir}/Contents/Resources"
  local host_profile="${app_path}/Contents/embedded.provisionprofile"
  local widget_profile="${appex_dir}/Contents/embedded.provisionprofile"

  if [[ "${forbid_widget}" -eq 1 ]]; then
    if [[ -e "${appex_dir}" ]]; then
      err "PurePTWidgetExtension.appex must not be present" \
        "(--forbid-widget-extension)."
      return 1
    fi
    echo "==> Verified PurePTWidgetExtension.appex is absent."
    return 0
  fi

  if [[ "${require_widget}" -eq 0 && ! -e "${appex_dir}" ]]; then
    echo "==> Skipping widget extension check" \
      "(PurePTWidgetExtension.appex not present)."
    return 0
  fi

  echo "==> Validating PurePTWidgetExtension.appex..."
  if [[ ! -d "${appex_dir}" ]]; then
    err "Missing PurePTWidgetExtension.appex: ${appex_dir}"
    return 1
  fi
  if [[ ! -x "${appex_exec}" ]]; then
    err "Widget executable missing or not executable: ${appex_exec}"
    return 1
  fi

  local rpaths
  rpaths="$(otool -l "${appex_exec}" 2>/dev/null || true)"
  if grep -Fq "/.build/" <<<"${rpaths}"; then
    err "PurePTWidgetExtension contains forbidden /.build/ LC_RPATH."
    return 1
  fi
  local undefined_syms
  undefined_syms="$(nm -u "${appex_exec}" 2>/dev/null || true)"
  if ! grep -Eq '(^|[[:space:]])_NSExtensionMain$' <<<"${undefined_syms}"; then
    err "PurePTWidgetExtension must import _NSExtensionMain."
    return 1
  fi
  if ! printf '%s\n' "${rpaths}" | python3 -c '
import sys

slices = []
cur = None
mode = None
sec_name = None
sec_seg = None
stubs_size = None
stubs_off = None

def flush_section():
  global sec_name, sec_seg, stubs_size, stubs_off
  if cur is None:
    return
  if sec_name == "__swift5_entry" and sec_seg == "__TEXT":
    cur["has_swift5_entry"] = True
  elif sec_name == "__stubs" and sec_seg == "__TEXT":
    if stubs_size is not None and stubs_off is not None:
      cur["stubs_range"] = (stubs_off, stubs_size)
  sec_name = None
  sec_seg = None
  stubs_size = None
  stubs_off = None

for raw in sys.stdin:
  line = raw.strip()
  if line == "Load command 0":
    flush_section()
    cur = {"has_swift5_entry": False, "stubs_range": None, "entryoff": None}
    slices.append(cur)
    mode = None
    continue
  if cur is None:
    continue
  if line.startswith("Load command "):
    flush_section()
    mode = None
    continue
  if line == "Section":
    flush_section()
    mode = "section"
    continue
  if line == "cmd LC_MAIN":
    flush_section()
    mode = "lc_main"
    continue
  if mode == "section":
    if line.startswith("sectname "):
      sec_name = line.split()[1]
    elif line.startswith("segname "):
      sec_seg = line.split()[1]
    elif line.startswith("size "):
      stubs_size = int(line.split()[1], 16)
    elif line.startswith("offset "):
      stubs_off = int(line.split()[1])
  elif mode == "lc_main" and line.startswith("entryoff "):
    cur["entryoff"] = int(line.split()[1])

flush_section()
if not slices:
  sys.exit(1)
for s in slices:
  if not s["has_swift5_entry"] or s["stubs_range"] is None:
    sys.exit(1)
  if s["entryoff"] is None:
    sys.exit(1)
  off, size = s["stubs_range"]
  if not (off <= s["entryoff"] < off + size):
    sys.exit(1)
'; then
    err "PurePTWidgetExtension must set LC_MAIN to _NSExtensionMain" \
      "stub and retain __TEXT,__swift5_entry."
    return 1
  fi

  if [[ ! -f "${appex_plist}" ]]; then
    err "Missing widget Info.plist: ${appex_plist}"
    return 1
  fi
  plutil -lint "${appex_plist}" >/dev/null || return 1
  assert_plist_equals \
    "${appex_plist}" ":CFBundleIdentifier" "com.purept.app.widget" || return 1
  assert_plist_equals \
    "${appex_plist}" ":CFBundleExecutable" "PurePTWidgetExtension" || return 1
  assert_plist_equals \
    "${appex_plist}" ":CFBundleName" "PurePTWidgetExtension" || return 1
  assert_plist_contains \
    "${appex_plist}" ":CFBundleSupportedPlatforms" "MacOSX" || return 1
  assert_plist_equals \
    "${appex_plist}" ":DTPlatformName" "macosx" || return 1
  assert_plist_equals \
    "${appex_plist}" ":NSExtension:NSExtensionPointIdentifier" \
    "com.apple.widgetkit-extension" || return 1
  assert_plist_contains "${appex_plist}" ":CFBundleLocalizations" "en" \
    || return 1
  assert_plist_contains "${appex_plist}" ":CFBundleLocalizations" "es" \
    || return 1
  assert_plist_contains "${appex_plist}" ":CFBundleLocalizations" "zh-Hans" \
    || return 1

  local host_group=""
  local widget_group=""
  local has_host_group=0
  local has_widget_group=0
  if host_group="$(
    plist_print "${host_plist}" ":PurePTAppGroupIdentifier" 2>/dev/null
  )"; then
    has_host_group=1
  fi
  if widget_group="$(
    plist_print "${appex_plist}" ":PurePTAppGroupIdentifier" 2>/dev/null
  )"; then
    has_widget_group=1
  fi
  if [[ "${require_widget}" -eq 1 \
    || "${has_host_group}" -eq 1 || "${has_widget_group}" -eq 1 ]]; then
    if [[ -z "${host_group}" || "${host_group}" == *'$('* ]]; then
      err "Host Info.plist missing valid PurePTAppGroupIdentifier."
      return 1
    fi
    if [[ -z "${widget_group}" || "${widget_group}" == *'$('* ]]; then
      err "Widget Info.plist missing valid PurePTAppGroupIdentifier."
      return 1
    fi
    if [[ "${host_group}" != "${widget_group}" ]]; then
      err "PurePTAppGroupIdentifier mismatch:" \
        "host='${host_group}', widget='${widget_group}'."
      return 1
    fi
  fi

  local locale
  for locale in en es zh-Hans; do
    local strings_file="${appex_res}/${locale}.lproj/Localizable.strings"
    if [[ ! -s "${strings_file}" ]]; then
      err "Missing or empty widget localization file: ${strings_file}"
      return 1
    fi
    plutil -lint "${strings_file}" >/dev/null || return 1
  done

  (
    local tmp_dir=""
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/purept-widget-smoke.XXXXXX")"
    trap 'rm -rf "${tmp_dir}"' EXIT

    local host_ent="${tmp_dir}/host.entitlements.plist"
    local widget_ent="${tmp_dir}/widget.entitlements.plist"
    if ! codesign -d --entitlements - --xml "${app_path}" \
      >"${host_ent}" 2>/dev/null || [[ ! -s "${host_ent}" ]]; then
      err "Missing signed entitlements on host app: ${app_path}"
      exit 1
    fi
    if ! codesign -d --entitlements - --xml "${appex_dir}" \
      >"${widget_ent}" 2>/dev/null || [[ ! -s "${widget_ent}" ]]; then
      err "Missing signed entitlements on widget extension: ${appex_dir}"
      exit 1
    fi
    plutil -lint "${host_ent}" >/dev/null || exit 1
    plutil -lint "${widget_ent}" >/dev/null || exit 1

    local sandbox_val=""
    sandbox_val="$(
      plist_print "${widget_ent}" ":com.apple.security.app-sandbox" \
        2>/dev/null || true
    )"
    if [[ "${sandbox_val}" != "true" ]]; then
      err "Widget extension must be signed with" \
        "com.apple.security.app-sandbox = true."
      exit 1
    fi

    local -a host_groups=()
    local -a widget_groups=()
    local grp
    while IFS= read -r grp; do
      if [[ -z "${grp}" || "${grp}" == *'$('* ]]; then
        err "Invalid host App Group entitlement: '${grp}'."
        exit 1
      fi
      host_groups+=("${grp}")
    done < <(
      plist_read_string_array \
        "${host_ent}" ":com.apple.security.application-groups"
    )
    while IFS= read -r grp; do
      if [[ -z "${grp}" || "${grp}" == *'$('* ]]; then
        err "Invalid widget App Group entitlement: '${grp}'."
        exit 1
      fi
      widget_groups+=("${grp}")
    done < <(
      plist_read_string_array \
        "${widget_ent}" ":com.apple.security.application-groups"
    )

    if [[ "${#host_groups[@]}" -eq 0 || "${#widget_groups[@]}" -eq 0 ]]; then
      err "Host and widget must declare com.apple.security.application-groups."
      exit 1
    fi

    local host_sorted widget_sorted
    host_sorted="$(printf '%s\n' "${host_groups[@]}" | sort -u)"
    widget_sorted="$(printf '%s\n' "${widget_groups[@]}" | sort -u)"
    if [[ "${host_sorted}" != "${widget_sorted}" ]]; then
      err "Host and widget App Group entitlements mismatch:" \
        "host='${host_sorted}', widget='${widget_sorted}'."
      exit 1
    fi
    if [[ -n "${host_group}" ]] \
      && ! grep -Fxq "${host_group}" <<<"${host_sorted}"; then
      err "Signed App Group entitlements do not include" \
        "PurePTAppGroupIdentifier '${host_group}'."
      exit 1
    fi

    local host_container widget_container
    host_container="$(effective_widget_group "${host_group}" \
      "${host_groups[@]}")"
    widget_container="$(effective_widget_group "${widget_group}" \
      "${widget_groups[@]}")"
    if [[ "${host_container}" != "${widget_container}" ]]; then
      err "Different snapshot App Groups:" \
        "host='${host_container}', widget='${widget_container}'."
      exit 1
    fi

    local host_team widget_team
    host_team="$(extract_signing_team_id "${app_path}")"
    widget_team="$(extract_signing_team_id "${appex_dir}")"
    if [[ "${host_team}" != "${widget_team}" ]]; then
      err "Host and widget signing TeamIdentifier mismatch:" \
        "host='${host_team}', widget='${widget_team}'."
      exit 1
    fi

    if [[ -n "${host_team}" ]]; then
      for grp in "${host_groups[@]}"; do
        if [[ "${grp}" != "${host_team}."* ]]; then
          err "App Group '${grp}' does not start with signing Team ID" \
            "'${host_team}.'."
          exit 1
        fi
      done
    fi

    local check_profiles=0
    if [[ "${require_provisioning}" -eq 1 \
      || -e "${host_profile}" || -e "${widget_profile}" ]]; then
      check_profiles=1
    fi

    if [[ "${check_profiles}" -eq 1 ]]; then
      if [[ "${require_provisioning}" -eq 1 ]]; then
        if is_adhoc_signed "${app_path}" || is_adhoc_signed "${appex_dir}"; then
          err "--require-widget-provisioning requires non-ad-hoc signing."
          exit 1
        fi
        if [[ -z "${host_team}" ]]; then
          err "--require-widget-provisioning requires a signing TeamIdentifier."
          exit 1
        fi
      fi
      validate_profile_matches_signed_target \
        "${host_profile}" "com.purept.app" "${host_team}" "${host_ent}" \
        "host" "${require_provisioning}" "${app_path}" || exit 1
      validate_profile_matches_signed_target \
        "${widget_profile}" "com.purept.app.widget" "${widget_team}" \
        "${widget_ent}" "widget" "${require_provisioning}" "${appex_dir}" \
        || exit 1
      local host_prof_team widget_prof_team
      host_prof_team="$(cat "${tmp_dir}/host.team")"
      widget_prof_team="$(cat "${tmp_dir}/widget.team")"
      if [[ "${host_prof_team}" != "${widget_prof_team}" ]]; then
        err "Host and widget provisioning profile TeamIdentifier mismatch."
        exit 1
      fi
    fi
  )
}

validate_quicklook_extension() {
  local app_path="$1"
  local require_ql="${2:-0}"
  local forbid_ql="${3:-0}"
  local appex_dir="${app_path}/Contents/PlugIns/PurePTQuickLookExtension.appex"
  local appex_plist="${appex_dir}/Contents/Info.plist"
  local appex_exec="${appex_dir}/Contents/MacOS/PurePTQuickLookExtension"
  local appex_res="${appex_dir}/Contents/Resources"

  if [[ "${forbid_ql}" -eq 1 ]]; then
    if [[ -e "${appex_dir}" ]]; then
      err "Unexpected Quick Look extension present at ${appex_dir}" \
        "(--forbid-quicklook-extension)."
      return 1
    fi
    return 0
  fi

  if [[ "${require_ql}" -eq 0 && ! -e "${appex_dir}" ]]; then
    echo "==> Skipping Quick Look extension check (not embedded)."
    return 0
  fi

  echo "==> Validating PurePTQuickLookExtension.appex..."
  if [[ ! -d "${appex_dir}" ]]; then
    err "Missing Quick Look extension bundle: ${appex_dir}"
    return 1
  fi
  if [[ ! -x "${appex_exec}" ]]; then
    err "Missing or non-executable Quick Look binary: ${appex_exec}"
    return 1
  fi
  if [[ ! -f "${appex_plist}" ]]; then
    err "Missing Quick Look Info.plist: ${appex_plist}"
    return 1
  fi
  plutil -lint "${appex_plist}" >/dev/null || return 1
  assert_plist_equals \
    "${appex_plist}" ":CFBundleIdentifier" "com.purept.app.quicklook" \
    || return 1
  assert_plist_equals \
    "${appex_plist}" ":NSExtension:NSExtensionPointIdentifier" \
    "com.apple.quicklook.preview" || return 1
  assert_plist_contains \
    "${appex_plist}" \
    ":NSExtension:NSExtensionAttributes:QLSupportedContentTypes" \
    "org.bittorrent.torrent" || return 1
  local data_based=""
  data_based="$(
    plist_print "${appex_plist}" \
      ":NSExtension:NSExtensionAttributes:QLIsDataBasedPreview" 2>/dev/null \
      || true
  )"
  if [[ "${data_based}" != "true" ]]; then
    err "Quick Look extension must declare QLIsDataBasedPreview=true."
    return 1
  fi

  local lang
  for lang in en es zh-Hans; do
    local strings_file="${appex_res}/${lang}.lproj/Localizable.strings"
    if [[ ! -s "${strings_file}" ]]; then
      err "Missing or empty Quick Look localization file: ${strings_file}"
      return 1
    fi
  done

  (
    local tmp_dir=""
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/purept-ql-smoke.XXXXXX")"
    trap 'rm -rf "${tmp_dir}"' EXIT
    local ql_ent="${tmp_dir}/ql.entitlements.plist"
    if ! codesign -d --entitlements - --xml "${appex_dir}" \
      >"${ql_ent}" 2>/dev/null || [[ ! -s "${ql_ent}" ]]; then
      err "Missing signed entitlements on Quick Look extension: ${appex_dir}"
      exit 1
    fi
    plutil -lint "${ql_ent}" >/dev/null || exit 1
    local sandbox=""
    sandbox="$(
      plist_print "${ql_ent}" ":com.apple.security.app-sandbox" 2>/dev/null \
        || true
    )"
    if [[ "${sandbox}" != "true" ]]; then
      err "Quick Look extension must enable com.apple.security.app-sandbox."
      exit 1
    fi
    local net_key
    for net_key in \
      com.apple.security.network.client \
      com.apple.security.network.server; do
      local net_val=""
      net_val="$(plist_print "${ql_ent}" ":${net_key}" 2>/dev/null || true)"
      if [[ "${net_val}" == "true" ]]; then
        err "Quick Look extension must remain offline (found ${net_key}=true)."
        exit 1
      fi
    done
  )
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
  local require_widget=0
  local forbid_widget=0
  local require_widget_provisioning=0
  local require_quicklook=0
  local forbid_quicklook=0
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
      --require-widget-extension)
        require_widget=1
        shift
        ;;
      --forbid-widget-extension)
        forbid_widget=1
        shift
        ;;
      --require-widget-provisioning)
        require_widget_provisioning=1
        shift
        ;;
      --require-quicklook-extension)
        require_quicklook=1
        shift
        ;;
      --forbid-quicklook-extension)
        forbid_quicklook=1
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

  if [[ "${require_widget_provisioning}" -eq 1 ]]; then
    require_widget=1
  fi
  if [[ "${require_widget}" -eq 1 && "${forbid_widget}" -eq 1 ]]; then
    err "Cannot combine --require-widget-extension" \
      "with --forbid-widget-extension."
    exit 2
  fi
  if [[ "${require_quicklook}" -eq 1 && "${forbid_quicklook}" -eq 1 ]]; then
    err "Cannot combine --require-quicklook-extension" \
      "with --forbid-quicklook-extension."
    exit 2
  fi

  validate_bundle_structure "${app_path}"
  validate_info_plist "${app_path}/Contents/Info.plist"
  validate_helper_binaries "${app_path}"
  validate_helper_entitlements "${app_path}"
  validate_sparkle_framework "${app_path}" "${require_sparkle}"
  validate_resources "${app_path}/Contents/Resources" "${require_appintents}"
  validate_widget_extension \
    "${app_path}" \
    "${require_widget}" \
    "${forbid_widget}" \
    "${require_widget_provisioning}"
  validate_quicklook_extension \
    "${app_path}" \
    "${require_quicklook}" \
    "${forbid_quicklook}"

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
