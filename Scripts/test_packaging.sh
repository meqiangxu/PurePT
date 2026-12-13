#!/usr/bin/env bash
#
# Runs offline automated tests for bundle_app.sh, smoke_test_app.sh,
# notarize_app.sh, and package_release.sh.
#
# Usage:
#   ./Scripts/test_packaging.sh

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly BUNDLE_SCRIPT="${SCRIPT_DIR}/bundle_app.sh"
readonly SMOKE_SCRIPT="${SCRIPT_DIR}/smoke_test_app.sh"
readonly NOTARIZE_SCRIPT="${SCRIPT_DIR}/notarize_app.sh"
readonly PACKAGE_SCRIPT="${SCRIPT_DIR}/package_release.sh"

TEST_TMP_DIR=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

cleanup() {
  if [[ -n "${TEST_TMP_DIR}" && -d "${TEST_TMP_DIR}" ]]; then
    rm -rf "${TEST_TMP_DIR}"
  fi
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local message="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    err "FAIL (${message}): expected '${expected}', got '${actual}'"
    return 1
  fi
}

assert_contains() {
  local haystack_file="$1"
  local needle="$2"
  local message="$3"
  if ! grep -Fq -- "${needle}" "${haystack_file}"; then
    err "FAIL (${message}): missing '${needle}' in ${haystack_file}"
    return 1
  fi
}

assert_fails() {
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    err "FAIL (${description}): expected non-zero exit status"
    return 1
  fi
}

test_bundle_output_validation() {
  echo "==> Testing bundle_app.sh --output validation..."
  local keep_dir="${TEST_TMP_DIR}/not-an-app"
  mkdir -p "${keep_dir}"
  printf 'preserve\n' >"${keep_dir}/keep.txt"

  assert_fails "reject non-.app output" \
    "${BUNDLE_SCRIPT}" --output "${keep_dir}"
  assert_fails "reject root output" \
    "${BUNDLE_SCRIPT}" --output "/"
  assert_fails "reject bare .app output" \
    "${BUNDLE_SCRIPT}" --output ".app"

  if [[ ! -f "${keep_dir}/keep.txt" ]]; then
    err "FAIL: non-.app output directory contents were deleted"
    return 1
  fi
}

test_resolve_compatible_sdk_with_failing_xcrun() {
  echo "==> Testing resolve_compatible_sdk with failing xcrun..."
  local stub_bin="${TEST_TMP_DIR}/stub-xcrun-fail"
  mkdir -p "${stub_bin}"
  cat <<'EOF' >"${stub_bin}/xcrun"
#!/usr/bin/env bash
exit 1
EOF
  chmod 755 "${stub_bin}/xcrun"

  local resolved=""
  resolved="$(
    PATH="${stub_bin}:${PATH}" \
    bash -c 'source "$1"; resolve_compatible_sdk' _ "${BUNDLE_SCRIPT}"
  )"
  if [[ -z "${resolved}" || ! -d "${resolved}" ]]; then
    err "FAIL: resolve_compatible_sdk returned invalid path '${resolved}'"
    return 1
  fi
}

test_inside_out_signing_order() {
  echo "==> Testing inside-out signing order without codesign --deep..."
  if grep -Eq 'codesign[[:space:]].*--force[[:space:]].*--deep' \
    "${BUNDLE_SCRIPT}"; then
    err "FAIL: bundle_app.sh still uses codesign --deep for signing"
    return 1
  fi

  local fixture_app="${TEST_TMP_DIR}/Fixture.app"
  local nested_bundle="${fixture_app}/Contents/PlugIns/Helper.bundle"
  local nested_dylib="${nested_bundle}/Contents/MacOS/libhelper.dylib"
  local main_exec="${fixture_app}/Contents/MacOS/PurePT"
  mkdir -p "$(dirname "${nested_dylib}")" "$(dirname "${main_exec}")"
  : >"${nested_dylib}"
  : >"${main_exec}"
  chmod 755 "${main_exec}"

  local stub_bin="${TEST_TMP_DIR}/stub-codesign"
  local sign_log="${TEST_TMP_DIR}/codesign.log"
  mkdir -p "${stub_bin}"
  : >"${sign_log}"

  cat <<EOF >"${stub_bin}/codesign"
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${sign_log}"
exit 0
EOF
  chmod 755 "${stub_bin}/codesign"

  PATH="${stub_bin}:${PATH}" \
    bash -c 'source "$1"; sign_app_bundle "$2" ""' \
    _ "${BUNDLE_SCRIPT}" "${fixture_app}"

  local -a sign_targets=()
  local line
  while IFS= read -r line; do
    if [[ "${line}" == --verify* ]]; then
      continue
    fi
    if [[ "${line}" == *"--deep"* ]]; then
      err "FAIL: codesign sign invocation used --deep: ${line}"
      return 1
    fi
    local target="${line##* }"
    sign_targets+=("${target}")
  done <"${sign_log}"

  assert_eq "4" "${#sign_targets[@]}" "inside-out sign target count"
  assert_eq "${nested_dylib}" "${sign_targets[0]}" "1st signed: nested dylib"
  assert_eq "${nested_bundle}" "${sign_targets[1]}" \
    "2nd signed: nested bundle"
  assert_eq "${main_exec}" "${sign_targets[2]}" "3rd signed: main exec"
  assert_eq "${fixture_app}" "${sign_targets[3]}" "4th signed: outer app"
}

test_bundle_appintents_and_trailing_slash() {
  echo "==> Testing bundle_app.sh trailing slash, hygiene & AppIntents..."
  local stub_dir="${TEST_TMP_DIR}/appintents-stub"
  local proc_log="${TEST_TMP_DIR}/appintents-proc.log"
  local const_copy="${TEST_TMP_DIR}/captured.swiftconstvalues"
  mkdir -p "${stub_dir}"

  cat <<EOF >"${stub_dir}/appintentsmetadataprocessor"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$@" >"${proc_log}"
output_dir=""
const_list=""
while [[ "\$#" -gt 0 ]]; do
  case "\$1" in
    --output)
      output_dir="\$2"
      shift 2
      ;;
    --swift-const-vals-list)
      const_list="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
const_file="\$(head -n 1 "\${const_list}")"
cp "\${const_file}" "${const_copy}"
mkdir -p "\${output_dir}/Metadata.appintents"
printf '{"actions":[]}\n' \
  >"\${output_dir}/Metadata.appintents/extract.actionsdata"
printf '{"version":"1.0"}\n' >"\${output_dir}/Metadata.appintents/version.json"
EOF
  chmod 755 "${stub_dir}/appintentsmetadataprocessor"

  local built_app="${TEST_TMP_DIR}/PurePT.app"
  PUREPT_APPINTENTS_PROCESSOR="${stub_dir}/appintentsmetadataprocessor" \
    "${BUNDLE_SCRIPT}" --output "${built_app}/"

  assert_contains "${proc_log}" "--compile-time-extraction" \
    "processor compile-time flag"
  assert_contains "${proc_log}" "--swift-const-vals-list" \
    "processor const vals list flag"
  assert_contains "${proc_log}" "--source-file-list" \
    "processor source file list flag"
  assert_contains "${proc_log}" "--binary-file" "processor binary flag"
  assert_contains "${proc_log}" "--output" "processor output flag"

  assert_contains "${const_copy}" "ToggleTurtleModeIntent" \
    "constvalues ToggleTurtleModeIntent"
  assert_contains "${const_copy}" "PurePTAppShortcuts" \
    "constvalues PurePTAppShortcuts"

  "${SMOKE_SCRIPT}" --skip-launch --require-appintents "${built_app}/"

  local app_exec="${built_app}/Contents/MacOS/PurePT"
  local bin_strings="${TEST_TMP_DIR}/bin-strings.txt"
  strings "${app_exec}" >"${bin_strings}"
  if grep -Fq "/PurePT_PurePT.bundle" "${bin_strings}" \
    || grep -Fq "/.build/" "${bin_strings}"; then
    err "FAIL: PurePT binary leaked build or resource bundle path"
    return 1
  fi

  local missing_appintents="${TEST_TMP_DIR}/NoIntents.app"
  ditto "${built_app}" "${missing_appintents}"
  rm -rf "${missing_appintents}/Contents/Resources/Metadata.appintents"
  assert_fails "smoke_test_app --require-appintents fails when absent" \
    "${SMOKE_SCRIPT}" --skip-launch --require-appintents "${missing_appintents}"

  local fail_xcrun="${TEST_TMP_DIR}/stub-no-appintents"
  mkdir -p "${fail_xcrun}"
  cat <<'EOF' >"${fail_xcrun}/xcrun"
#!/usr/bin/env bash
if [[ "${1:-}" == "--find" ]]; then
  exit 1
fi
exec /usr/bin/xcrun "$@"
EOF
  chmod 755 "${fail_xcrun}/xcrun"

  assert_fails "require-appintents fails when processor missing" \
    env PATH="${fail_xcrun}:${PATH}" PUREPT_APPINTENTS_PROCESSOR="" \
    bash -c "
      source '${BUNDLE_SCRIPT}'
      extract_appintents_metadata \
        '${app_exec}' '${built_app}/Contents/Resources' arm64 1
    "
}

test_notarize_app_safeguards() {
  echo "==> Testing notarize_app.sh safeguards and ditto flags..."
  local built_app="${TEST_TMP_DIR}/PurePT.app"

  assert_fails "missing APPLE_NOTARY_KEY_PATH fails even without --require" \
    env APPLE_NOTARY_KEY_PATH="${TEST_TMP_DIR}/missing.p8" \
    APPLE_NOTARY_KEY_ID="KEY123" APPLE_NOTARY_ISSUER_ID="ISS123" \
    "${NOTARIZE_SCRIPT}" "${built_app}"

  local skip_out
  skip_out="$(
    env -u APPLE_NOTARY_KEY_PATH -u APPLE_NOTARY_KEY_BASE64 \
      -u APPLE_NOTARY_KEY_ID -u APPLE_NOTARY_ISSUER_ID \
      -u APPLE_ID -u APPLE_TEAM_ID -u APPLE_APP_SPECIFIC_PASSWORD \
      -u APPLE_NOTARY_KEYCHAIN_PROFILE \
      "${NOTARIZE_SCRIPT}" "${built_app}"
  )"
  assert_contains <(printf '%s\n' "${skip_out}") \
    "Notarization skipped" "clean skip without credentials"

  assert_fails "notarize --require fails without credentials" \
    env -u APPLE_NOTARY_KEY_PATH -u APPLE_NOTARY_KEY_BASE64 \
      -u APPLE_NOTARY_KEY_ID -u APPLE_NOTARY_ISSUER_ID \
      -u APPLE_ID -u APPLE_TEAM_ID -u APPLE_APP_SPECIFIC_PASSWORD \
      -u APPLE_NOTARY_KEYCHAIN_PROFILE \
      "${NOTARIZE_SCRIPT}" --require "${built_app}"

  local stub_bin="${TEST_TMP_DIR}/stub-notary-bin"
  local ditto_log="${TEST_TMP_DIR}/ditto.log"
  local notary_log="${TEST_TMP_DIR}/notary-calls.log"
  mkdir -p "${stub_bin}"

  cat <<EOF >"${stub_bin}/ditto"
#!/usr/bin/env bash
printf '%s\n' "\$*" >"${ditto_log}"
exec /usr/bin/ditto "\$@"
EOF
  cat <<EOF >"${stub_bin}/xcrun"
#!/usr/bin/env bash
printf 'xcrun %s\n' "\$*" >>"${notary_log}"
exit 0
EOF
  cat <<EOF >"${stub_bin}/spctl"
#!/usr/bin/env bash
printf 'spctl %s\n' "\$*" >>"${notary_log}"
exit 0
EOF
  chmod 755 "${stub_bin}/ditto" "${stub_bin}/xcrun" "${stub_bin}/spctl"

  local dummy_key="${TEST_TMP_DIR}/AuthKey.p8"
  printf 'dummy-key\n' >"${dummy_key}"

  PATH="${stub_bin}:${PATH}" \
  APPLE_NOTARY_KEY_PATH="${dummy_key}" \
  APPLE_NOTARY_KEY_ID="KEY123" \
  APPLE_NOTARY_ISSUER_ID="ISS123" \
    "${NOTARIZE_SCRIPT}" "${built_app}/"

  assert_contains "${ditto_log}" "--sequesterRsrc" "ditto --sequesterRsrc"
  assert_contains "${ditto_log}" "--keepParent" "ditto --keepParent"
  assert_contains "${ditto_log}" "${built_app} " "stripped trailing slash"
  assert_contains "${notary_log}" "xcrun notarytool submit" "notarytool submit"
  assert_contains "${notary_log}" "xcrun stapler staple ${built_app}" \
    "stapler staple"
}

test_package_release_safeguards() {
  echo "==> Testing package_release.sh trailing slash and --notarize..."
  local built_app="${TEST_TMP_DIR}/PurePT.app"
  local dist_dir="${TEST_TMP_DIR}/dist"

  "${PACKAGE_SCRIPT}" \
    --app "${built_app}/" \
    --version "1.2.3" \
    --output-dir "${dist_dir}"

  local expected_zip="${dist_dir}/PurePT-1.2.3-macOS.zip"
  local expected_dmg="${dist_dir}/PurePT-1.2.3.dmg"
  local expected_sums="${dist_dir}/SHA256SUMS.txt"

  if [[ ! -s "${expected_zip}" ]]; then
    err "Missing zip: ${expected_zip}"
    return 1
  fi
  if [[ ! -s "${expected_dmg}" ]]; then
    err "Missing dmg: ${expected_dmg}"
    return 1
  fi
  if [[ ! -s "${expected_sums}" ]]; then
    err "Missing sums: ${expected_sums}"
    return 1
  fi

  (
    cd "${dist_dir}"
    shasum -a 256 -c SHA256SUMS.txt >/dev/null
  )

  assert_fails "--notarize fails without credentials" \
    env -u APPLE_NOTARY_KEY_PATH -u APPLE_NOTARY_KEY_BASE64 \
      -u APPLE_NOTARY_KEY_ID -u APPLE_NOTARY_ISSUER_ID \
      -u APPLE_ID -u APPLE_TEAM_ID -u APPLE_APP_SPECIFIC_PASSWORD \
      -u APPLE_NOTARY_KEYCHAIN_PROFILE \
      "${PACKAGE_SCRIPT}" --app "${built_app}/" --version "1.2.3" \
      --output-dir "${dist_dir}" --notarize

  assert_fails "--notarize fails with missing APPLE_NOTARY_KEY_PATH" \
    env APPLE_NOTARY_KEY_PATH="${TEST_TMP_DIR}/missing.p8" \
      "${PACKAGE_SCRIPT}" --app "${built_app}/" --version "1.2.3" \
      --output-dir "${dist_dir}" --notarize
}

main() {
  trap cleanup EXIT
  TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-pkg-test.XXXXXX")"

  test_bundle_output_validation
  test_resolve_compatible_sdk_with_failing_xcrun
  test_inside_out_signing_order
  test_bundle_appintents_and_trailing_slash
  test_notarize_app_safeguards
  test_package_release_safeguards

  echo "✅ All packaging, signing, and notarization tests passed."
}

main "$@"
