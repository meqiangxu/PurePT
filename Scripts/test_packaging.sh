#!/usr/bin/env bash
#
# Runs offline automated tests for bundle_app.sh, smoke_test_app.sh,
# notarize_app.sh, and package_release.sh.
#
# Usage:
#   ./Scripts/test_packaging.sh

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly BUNDLE_SCRIPT="${SCRIPT_DIR}/bundle_app.sh"
readonly SMOKE_SCRIPT="${SCRIPT_DIR}/smoke_test_app.sh"
readonly NOTARIZE_SCRIPT="${SCRIPT_DIR}/notarize_app.sh"
readonly PACKAGE_SCRIPT="${SCRIPT_DIR}/package_release.sh"
readonly APPCAST_SCRIPT="${SCRIPT_DIR}/generate_appcast.sh"
readonly LINT_SCRIPT="${SCRIPT_DIR}/lint.sh"
readonly INSTALL_HOOKS_SCRIPT="${SCRIPT_DIR}/install_hooks.sh"
readonly RUN_TESTS_SCRIPT="${SCRIPT_DIR}/run_tests.sh"
readonly INSTALL_QBT_SCRIPT="${SCRIPT_DIR}/install_qbittorrent.sh"
readonly IOS_RC_VERIFY_SCRIPT="${SCRIPT_DIR}/verify_ios_rc_record.sh"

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

  local run_tests_script="${SCRIPT_DIR}/run_tests.sh"
  local rt_resolved=""
  rt_resolved="$(
    PATH="${stub_bin}:${PATH}" \
    bash -c 'source "$1"; resolve_compatible_sdk' _ "${run_tests_script}"
  )"
  if [[ -z "${rt_resolved}" || ! -d "${rt_resolved}" ]]; then
    err "FAIL: run_tests.sh resolve_compatible_sdk returned '${rt_resolved}'"
    return 1
  fi

  if grep -Fq '"${candidates[@]+"${candidates[@]}"}"' "${BUNDLE_SCRIPT}"; then
    err "FAIL: bundle_app.sh still outer-quotes candidates array expansion"
    return 1
  fi
  assert_contains "${BUNDLE_SCRIPT}" 'host_arch="$(uname -m)"' \
    "bundle_app.sh uses uname -m in sdk_supports_swiftui"
}

test_run_tests_toolchain_classifier() {
  echo "==> Testing run_tests.sh SwiftPM toolchain failure classifier..."
  local fixture_dir="${TEST_TMP_DIR}/toolchain-classifier"
  local fake_clt="${fixture_dir}/clt"
  local fake_fw="${fake_clt}/Library/Developer/Frameworks"
  local fake_lib="${fake_clt}/Library/Developer/usr/lib"
  local fake_plugin="${fake_clt}/usr/lib/swift/host/plugins/testing"
  local empty_dir="${fixture_dir}/empty"
  local stub_clt="${fixture_dir}/bin-clt"
  local stub_xcode="${fixture_dir}/bin-xcode"
  local stub_fail="${fixture_dir}/bin-fail"
  mkdir -p \
    "${fake_fw}/Testing.framework" \
    "${fake_lib}" \
    "${fake_plugin}" \
    "${empty_dir}" \
    "${stub_clt}" \
    "${stub_xcode}" \
    "${stub_fail}"
  : >"${fake_fw}/Testing.framework/Testing"

  cat <<EOF >"${stub_clt}/xcode-select"
#!/usr/bin/env bash
printf '%s/\n' "${fake_clt}"
EOF
  cat <<'EOF' >"${stub_xcode}/xcode-select"
#!/usr/bin/env bash
printf '/Applications/Xcode.app/Contents/Developer\n'
EOF
  cat <<'EOF' >"${stub_fail}/xcode-select"
#!/usr/bin/env bash
exit 1
EOF
  chmod 755 \
    "${stub_clt}/xcode-select" \
    "${stub_xcode}/xcode-select" \
    "${stub_fail}/xcode-select"

  local missing_testing_log="${fixture_dir}/missing-testing.log"
  cat <<'EOF' >"${missing_testing_log}"
error: emit-module command failed with exit code 1 (use -v to see invocation)
CoreDomainEnginesTests.swift:3:8: error: no such module 'Testing'
import Testing
       ^
/tmp/Sources/P T/Tests/PurePTTests/F.swift:1:8: error: no such module 'Testing'
    |        `- error: no such module 'Testing'
error: fatalError
EOF

  local mixed_log="${fixture_dir}/mixed.log"
  cat <<'EOF' >"${mixed_log}"
Sources/PurePT/App/PurePTApp.swift:17:8: error: cannot find 'bar' in scope
EOF
  cat "${missing_testing_log}" >>"${mixed_log}"

  local production_log="${fixture_dir}/production.log"
  cat <<'EOF' >"${production_log}"
Sources/PurePT/App/PurePTApp.swift:3:8: error: no such module 'Testing'
EOF

  local nested_log="${fixture_dir}/nested.log"
  sed 's|^Sources/|/tmp/Tests/PurePT/Sources/|' "${production_log}" \
    >"${nested_log}"

  local crash_log="${fixture_dir}/crash.log"
  cat <<'EOF' >"${crash_log}"
◇ Test run started.
Swift/Example.swift:3: Assertion failed: error: no such module 'Testing'
EOF

  local manifest_log="${fixture_dir}/manifest.log"
  cat <<'EOF' >"${manifest_log}"
error: link command failed with exit code 1
Undefined symbols: PackageDescription.Package.__allocating_init
EOF

  local valid_run_log="${fixture_dir}/valid-run.log"
  cat <<'EOF' >"${valid_run_log}"
Test run with 42 tests in 8 suites passed after 0.451 seconds.
EOF

  local compile_error_log="${fixture_dir}/compile-error.log"
  cat <<'EOF' >"${compile_error_log}"
Sources/PurePTCore/Foo.swift:12:5: error: cannot find 'bar' in scope
Tests/PurePTCoreTests/Bar.swift:3:8: error: no such module 'OtherModule'
EOF

  local assertion_log="${fixture_dir}/assertion.log"
  cat <<'EOF' >"${assertion_log}"
✘ Test "handles diagnostic" recorded an issue:
Expectation failed: error: no such module 'Testing'
Test run with 12 tests in 2 suites failed after 0.120 seconds with 1 issue.
EOF

  local assertion_quoted_log="${fixture_dir}/assertion-quoted.log"
  cat <<'EOF' >"${assertion_quoted_log}"
Assertion failed: expected "error: no such module 'Testing'"
EOF

  local valid_quoted_log="${fixture_dir}/valid-quoted.log"
  cat <<'EOF' >"${valid_quoted_log}"
Test run with 5 tests passed after 0.100 seconds.
error: no such module 'Testing'
PackageDescription
EOF

  local missing_fw="${fixture_dir}/missing-fw"
  mkdir -p "${missing_fw}/Testing.framework"

  local call_cmd='source "$1"; is_swiftpm_toolchain_failure'
  call_cmd+=' "$2" "$3" "$4" "$5" "$6" "$7"'

  PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  local failure_log
  for failure_log in "${mixed_log}" "${production_log}" \
    "${nested_log}" "${crash_log}"; do
    assert_fails "do not fall back for ${failure_log##*/}" \
      env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
      "${RUN_TESTS_SCRIPT}" "${failure_log}" "test" \
      "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"
  done

  assert_fails "missing Testing in build phase does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "build" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "missing Testing with Xcode active does not fallback" \
    env PATH="${stub_xcode}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "missing Testing with failing xcode-select does not fallback" \
    env PATH="${stub_fail}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "missing Testing.framework dir does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${empty_dir}" "${fake_lib}" "${fake_plugin}"

  assert_fails "missing Testing binary inside framework does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${missing_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "missing CLT dev_lib dir does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fixture_dir}/nope" "${fake_plugin}"

  assert_fails "missing CLT testing plugin dir does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${missing_testing_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fixture_dir}/nope"

  PATH="${stub_xcode}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${manifest_log}" "build" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "valid SwiftPM run does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${valid_run_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "valid SwiftPM run quoting errors does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${valid_quoted_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "source compile error does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${compile_error_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "assertion failure does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${assertion_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  assert_fails "quoted missing module diagnostic does not fallback" \
    env PATH="${stub_clt}:${PATH}" bash -c "${call_cmd}" _ \
    "${RUN_TESTS_SCRIPT}" "${assertion_quoted_log}" "test" \
    "${fake_clt}" "${fake_fw}" "${fake_lib}" "${fake_plugin}"

  local targets_all targets_unit targets_int
  targets_all="$(
    bash -c 'source "$1"; resolve_test_targets all' _ "${RUN_TESTS_SCRIPT}"
  )"
  targets_unit="$(
    bash -c 'source "$1"; resolve_test_targets unit-only' _ \
      "${RUN_TESTS_SCRIPT}"
  )"
  targets_int="$(
    bash -c 'source "$1"; resolve_test_targets integration-only' _ \
      "${RUN_TESTS_SCRIPT}"
  )"
  local expected_all expected_unit expected_int
  expected_all="$(printf '%s\n' \
    "PurePTCoreTests" "PurePTTests" "PurePTIntegrationTests")"
  expected_unit="$(printf '%s\n' "PurePTCoreTests" "PurePTTests")"
  expected_int="PurePTIntegrationTests"
  if [[ "${targets_all}" != "${expected_all}" ]]; then
    err "FAIL: resolve_test_targets all returned '${targets_all}'"
    return 1
  fi
  if [[ "${targets_unit}" != "${expected_unit}" ]]; then
    err "FAIL: resolve_test_targets unit-only returned '${targets_unit}'"
    return 1
  fi
  if [[ "${targets_int}" != "${expected_int}" ]]; then
    err "FAIL: resolve_test_targets integration-only returned '${targets_int}'"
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

  local short_ver
  short_ver="$(
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
      "${built_app}/Contents/Info.plist"
  )"
  if [[ "${short_ver}" != "2.6.0" ]]; then
    err "FAIL: Expected default CFBundleShortVersionString 2.6.0, got" \
      "'${short_ver}'"
    return 1
  fi

  local missing_dict="${TEST_TMP_DIR}/NoDict.app"
  ditto "${built_app}" "${missing_dict}"
  rm -f "${missing_dict}/Contents/Resources/TrackerErrorDictionary.json"
  assert_fails "validate_resources fails when TrackerErrorDictionary missing" \
    bash -c "
      source '${SMOKE_SCRIPT}'
      validate_resources '${missing_dict}/Contents/Resources' 0
    "

  local bad_json_dict="${TEST_TMP_DIR}/BadJsonDict.app"
  ditto "${built_app}" "${bad_json_dict}"
  printf '{invalid\n' \
    >"${bad_json_dict}/Contents/Resources/TrackerErrorDictionary.json"
  assert_fails "validate_resources fails on malformed TrackerErrorDictionary" \
    bash -c "
      source '${SMOKE_SCRIPT}'
      validate_resources '${bad_json_dict}/Contents/Resources' 0
    "

  local no_entries_dict="${TEST_TMP_DIR}/NoEntriesDict.app"
  ditto "${built_app}" "${no_entries_dict}"
  printf '{"version":1}\n' \
    >"${no_entries_dict}/Contents/Resources/TrackerErrorDictionary.json"
  assert_fails \
    "validate_resources fails when TrackerErrorDictionary lacks entries" \
    bash -c "
      source '${SMOKE_SCRIPT}'
      validate_resources '${no_entries_dict}/Contents/Resources' 0
    "

  local app_exec="${built_app}/Contents/MacOS/PurePT"
  local bin_strings="${TEST_TMP_DIR}/bin-strings.txt"
  strings "${app_exec}" >"${bin_strings}"
  if grep -Fq "/PurePT_PurePT.bundle" "${bin_strings}" \
    || grep -Fq "/PurePT_PurePTCore.bundle" "${bin_strings}" \
    || grep -Fq "/.build/" "${bin_strings}"; then
    err "FAIL: PurePT binary leaked build or resource bundle path"
    return 1
  fi

  local helper
  for helper in purept purept-mcp; do
    local helper_path="${built_app}/Contents/Helpers/${helper}"
    if [[ ! -x "${helper_path}" ]]; then
      err "FAIL: Missing bundled helper executable: ${helper_path}"
      return 1
    fi
    "${helper_path}" --version >/dev/null
  done

  local missing_appintents="${TEST_TMP_DIR}/NoIntents.app"
  ditto "${built_app}" "${missing_appintents}"
  rm -rf "${missing_appintents}/Contents/Resources/Metadata.appintents"
  assert_fails "smoke_test_app --require-appintents fails when absent" \
    "${SMOKE_SCRIPT}" --skip-launch --require-appintents "${missing_appintents}"

  local missing_es="${TEST_TMP_DIR}/NoSpanish.app"
  ditto "${built_app}" "${missing_es}"
  rm -rf "${missing_es}/Contents/Resources/es.lproj"
  assert_fails "smoke_test_app fails when es.lproj is absent" \
    "${SMOKE_SCRIPT}" --skip-launch "${missing_es}"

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

  local retry_root="${TEST_TMP_DIR}/hdiutil-retry"
  local retry_bin="${retry_root}/bin"
  local retry_dist="${retry_root}/dist"
  local busy_count="${retry_root}/busy.count"
  local fatal_count="${retry_root}/fatal.count"
  mkdir -p "${retry_bin}"
  cat >"${retry_bin}/hdiutil" <<'EOF'
#!/bin/bash
set -eu
count_file="${PUREPT_TEST_HDIUTIL_COUNT}"
count=0
if [[ -f "${count_file}" ]]; then
  count="$(cat "${count_file}")"
fi
count=$((count + 1))
printf '%s' "${count}" >"${count_file}"
if [[ "${PUREPT_TEST_HDIUTIL_MODE}" == "busy" && "${count}" -eq 1 ]]; then
  echo "hdiutil: create failed - Resource busy" >&2
  exit 1
fi
if [[ "${PUREPT_TEST_HDIUTIL_MODE}" == "fatal" ]]; then
  echo "hdiutil: create failed - No space left on device" >&2
  exit 1
fi
out_path=""
for arg in "$@"; do
  out_path="${arg}"
done
printf 'fake-dmg' >"${out_path}"
EOF
  chmod 755 "${retry_bin}/hdiutil"

  PATH="${retry_bin}:${PATH}" \
    PUREPT_HDIUTIL_RETRY_SLEEP_SECONDS=0 \
    PUREPT_TEST_HDIUTIL_MODE="busy" \
    PUREPT_TEST_HDIUTIL_COUNT="${busy_count}" \
    "${PACKAGE_SCRIPT}" \
      --app "${built_app}/" \
      --version "1.2.3" \
      --output-dir "${retry_dist}"
  assert_eq "2" "$(cat "${busy_count}")" \
    "hdiutil retries once on transient Resource busy"
  if [[ ! -s "${retry_dist}/PurePT-1.2.3.dmg" ]]; then
    err "Missing recovered dmg: ${retry_dist}/PurePT-1.2.3.dmg"
    return 1
  fi

  assert_fails "hdiutil fails fast on non-transient error" \
    env PATH="${retry_bin}:${PATH}" \
      PUREPT_HDIUTIL_RETRY_SLEEP_SECONDS=0 \
      PUREPT_TEST_HDIUTIL_MODE="fatal" \
      PUREPT_TEST_HDIUTIL_COUNT="${fatal_count}" \
      "${PACKAGE_SCRIPT}" \
        --app "${built_app}/" \
        --version "1.2.3" \
        --output-dir "${retry_root}/fatal-dist"
  assert_eq "1" "$(cat "${fatal_count}")" \
    "hdiutil does not retry non-transient errors"
}

test_lint_script_hygiene() {
  echo "==> Testing lint.sh UTF-8 column count, CLI args, and temp cleanup..."
  local utf8_dir="${TEST_TMP_DIR}/utf8-lint"
  local ok_ascii="${utf8_dir}/ok_ascii.sh"
  local ok_utf8="${utf8_dir}/ok_utf8.sh"
  local bad_ascii="${utf8_dir}/bad_ascii.sh"
  local bad_utf8="${utf8_dir}/bad_utf8.sh"
  mkdir -p "${utf8_dir}"

  printf '%080d\n' 0 | tr '0' 'a' >"${ok_ascii}"
  printf '%081d\n' 0 | tr '0' 'a' >"${bad_ascii}"
  python3 -c 'print("中" * 50)' >"${ok_utf8}"
  python3 -c 'print("中" * 81)' >"${bad_utf8}"

  bash -c 'source "$1"; check_line_length 80 "Test" "$2"' \
    _ "${LINT_SCRIPT}" "${ok_ascii}"
  bash -c 'source "$1"; check_line_length 80 "Test" "$2"' \
    _ "${LINT_SCRIPT}" "${ok_utf8}"
  assert_fails "81 ASCII chars exceeds 80-col limit" \
    bash -c 'source "$1"; check_line_length 80 "Test" "$2"' \
    _ "${LINT_SCRIPT}" "${bad_ascii}"
  assert_fails "81 UTF-8 chars exceeds 80-col limit" \
    bash -c 'source "$1"; check_line_length 80 "Test" "$2"' \
    _ "${LINT_SCRIPT}" "${bad_utf8}"

  assert_fails "lint.sh rejects --fix --bogus" \
    "${LINT_SCRIPT}" --fix --bogus
  assert_fails "lint.sh rejects --unknown" \
    "${LINT_SCRIPT}" --unknown
  assert_fails "lint.sh rejects empty arg" \
    "${LINT_SCRIPT}" ""

  if [[ "${PUREPT_SKIP_FULL_LINT_IN_PKG_TEST:-0}" == "1" ]]; then
    echo "    Skipping duplicate full lint.sh scan" \
      "(PUREPT_SKIP_FULL_LINT_IN_PKG_TEST=1)."
  else
    local custom_tmp="${TEST_TMP_DIR}/custom-lint-tmp"
    mkdir -p "${custom_tmp}"
    TMPDIR="${custom_tmp}" "${LINT_SCRIPT}" >/dev/null
    local leaked
    leaked="$(find "${custom_tmp}" -mindepth 1)"
    assert_eq "" "${leaked}" "lint.sh leaves no temp files in TMPDIR"
  fi
}

test_appintents_const_values_cache() {
  echo "==> Testing AppIntents const-value cache hit and invalidation..."
  local fx="${TEST_TMP_DIR}/appintents-cache-fx"
  local stub_bin="${TEST_TMP_DIR}/appintents-cache-stub"
  local calls_log="${TEST_TMP_DIR}/appintents-swiftc.log"
  local out_file="${TEST_TMP_DIR}/const-out.swiftconstvalues"
  local protocols="${TEST_TMP_DIR}/protocols.json"
  local fw_dir="${TEST_TMP_DIR}/sparkle-cache-dir"
  local fw_root="${fw_dir}/Sparkle.framework/Versions/B"
  mkdir -p \
    "${fx}/Scripts" \
    "${fx}/Sources/PurePTCore" \
    "${fx}/Sources/PurePTFoundationModels" \
    "${fx}/Sources/PurePT" \
    "${stub_bin}" \
    "${fw_root}/Headers"
  cp "${BUNDLE_SCRIPT}" "${fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' >"${fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${fx}/Sources/PurePT/AppA.swift"
  printf '// v1\n' >"${fw_root}/Headers/Sparkle.h"
  ln -s "B" "${fw_dir}/Sparkle.framework/Versions/Current"
  ln -s "Versions/Current/Headers" "${fw_dir}/Sparkle.framework/Headers"
  : >"${calls_log}"

  cat <<EOF >"${stub_bin}/swiftc"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "Apple Swift version \${STUB_SWIFT_VER:-6.1}"
  exit 0
fi
printf '%s\n' "\$*" >>"${calls_log}"
out=""
mod=""
while [[ "\$#" -gt 0 ]]; do
  case "\$1" in
    -emit-const-values-path)
      out="\$2"
      shift 2
      ;;
    -emit-module-path)
      mod="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [[ -n "\${mod}" ]]; then
  mkdir -p "\$(dirname "\${mod}")"
  printf 'mod\n' >"\${mod}"
fi
if [[ -n "\${out}" ]]; then
  printf 'const:%s\n' "\${STUB_CONST_TAG:-v1}" >"\${out}"
fi
EOF
  chmod 755 "${stub_bin}/swiftc"

  run_emit() {
    local tag="$1"
    local sdir="$2"
    local sver="${3:-6.1}"
    PATH="${stub_bin}:${PATH}" \
      STUB_CONST_TAG="${tag}" \
      STUB_SWIFT_VER="${sver}" \
      bash -c '
        source "$1"
        SPARKLE_FRAMEWORK_SEARCH_DIR="$2"
        emit_appintents_const_values \
          arm64 "/fake/sdk" "$3" "$4" "$5/Sources/PurePT/AppA.swift"
      ' _ "${fx}/Scripts/bundle_app.sh" "${sdir}" \
      "${protocols}" "${out_file}" "${fx}"
  }

  # 1. Cold miss runs swiftc (core + fm + app) and populates cache.
  run_emit "run1" "${fw_dir}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "cache miss invokes swiftc three times"
  assert_eq "const:run1" "$(cat "${out_file}")" "cache miss output"

  # 2. Warm hit skips swiftc and returns cached bytes.
  : >"${calls_log}"
  run_emit "run2" "${fw_dir}"
  assert_eq "0" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "cache hit skips swiftc"
  assert_eq "const:run1" "$(cat "${out_file}")" "cache hit reuses output"

  # 3. Empty cache entry forces recomputation.
  local cached
  cached="$(
    find "${fx}/.build/bundle/appintents-const-cache-arm64" \
      -name '*.swiftconstvalues' -type f | head -n 1
  )"
  [[ -n "${cached}" && -s "${cached}" ]]
  : >"${cached}"
  run_emit "run3" "${fw_dir}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "empty cache entry triggers recomputation"
  assert_eq "const:run3" "$(cat "${out_file}")" "recomputed output"

  # 4. Source change invalidates cache.
  : >"${calls_log}"
  printf 'struct AppA { let x = 1 }\n' >"${fx}/Sources/PurePT/AppA.swift"
  run_emit "run4" "${fw_dir}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "source edit invalidates cache"

  # 4b. PurePTFoundationModels source change invalidates cache.
  : >"${calls_log}"
  printf 'public struct FMA { let y = 2 }\n' \
    >"${fx}/Sources/PurePTFoundationModels/FM.swift"
  run_emit "run4b" "${fw_dir}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "FoundationModels edit invalidates cache"

  # 5. Sparkle header change invalidates cache.
  : >"${calls_log}"
  printf '// v2\n' >"${fw_root}/Headers/Sparkle.h"
  run_emit "run5" "${fw_dir}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "Sparkle header edit invalidates cache"

  # 6. Swift compiler version change invalidates cache.
  : >"${calls_log}"
  run_emit "run6" "${fw_dir}" "6.2"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "swiftc version change invalidates cache"

  # 7. Identical Sparkle.framework at a different directory reuses cache.
  local fw_dir_alt="${TEST_TMP_DIR}/sparkle-cache-dir-alt"
  mkdir -p "${fw_dir_alt}"
  ditto "${fw_dir}/Sparkle.framework" "${fw_dir_alt}/Sparkle.framework"
  : >"${calls_log}"
  run_emit "run7" "${fw_dir_alt}" "6.2"
  assert_eq "0" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "identical Sparkle.framework at different path reuses cache"
  assert_eq "const:run6" "$(cat "${out_file}")" "alt path reuses output"

  # 8. Missing Sparkle.framework invalidates cache.
  : >"${calls_log}"
  run_emit "run8" "" "6.2"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "removing Sparkle.framework invalidates cache"

  # 9. Empty/broken Sparkle.framework fails closed to uncached recomputation.
  local empty_fw_dir="${TEST_TMP_DIR}/sparkle-empty-dir"
  mkdir -p "${empty_fw_dir}/Sparkle.framework"
  : >"${calls_log}"
  local warn_log="${TEST_TMP_DIR}/empty-fw-warn.log"
  run_emit "run9" "${empty_fw_dir}" "6.2" 2>"${warn_log}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "empty Sparkle.framework bypasses cache"
  assert_contains "${warn_log}" "unable to compute AppIntents cache key" \
    "empty Sparkle.framework emits cache key warning"

  # 10. Broken symlink in Sparkle.framework fails closed without caching.
  local bad_fw_dir="${TEST_TMP_DIR}/sparkle-broken-link-dir"
  mkdir -p "${bad_fw_dir}/Sparkle.framework"
  ln -s "nonexistent/target" "${bad_fw_dir}/Sparkle.framework/Headers"
  : >"${calls_log}"
  : >"${warn_log}"
  run_emit "run10" "${bad_fw_dir}" "6.2" 2>"${warn_log}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "broken symlink Sparkle.framework bypasses cache"
  assert_contains "${warn_log}" "unable to compute AppIntents cache key" \
    "broken symlink Sparkle.framework emits cache key warning"

  # 11. Failed cache directory creation warns without failing build.
  local unwritable_fx="${TEST_TMP_DIR}/appintents-unwritable-fx"
  mkdir -p \
    "${unwritable_fx}/Scripts" \
    "${unwritable_fx}/Sources/PurePTCore" \
    "${unwritable_fx}/Sources/PurePTFoundationModels" \
    "${unwritable_fx}/Sources/PurePT" \
    "${unwritable_fx}/.build/bundle"
  cp "${BUNDLE_SCRIPT}" "${unwritable_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' \
    >"${unwritable_fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${unwritable_fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${unwritable_fx}/Sources/PurePT/AppA.swift"
  printf 'blocker\n' \
    >"${unwritable_fx}/.build/bundle/appintents-const-cache-arm64"
  : >"${warn_log}"
  PATH="${stub_bin}:${PATH}" \
    STUB_CONST_TAG="run11" \
    bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$2" "$3" "$4/Sources/PurePT/AppA.swift"
    ' _ "${unwritable_fx}/Scripts/bundle_app.sh" \
    "${protocols}" "${out_file}" "${unwritable_fx}" 2>"${warn_log}"
  assert_eq "const:run11" "$(cat "${out_file}")" \
    "cache mkdir failure still emits const values"
  assert_contains "${warn_log}" "failed to persist AppIntents const cache" \
    "cache mkdir failure logs non-fatal warning"

  # 12. Prebuilt modules reuse skips swiftc -emit-module.
  local reuse_fx="${TEST_TMP_DIR}/appintents-reuse-fx"
  local prebuilt_dir="${reuse_fx}/.build/arm64-apple-macosx/release/Modules"
  mkdir -p \
    "${reuse_fx}/Scripts" \
    "${reuse_fx}/Sources/PurePTCore" \
    "${reuse_fx}/Sources/PurePTFoundationModels" \
    "${reuse_fx}/Sources/PurePT" \
    "${prebuilt_dir}"
  cp "${BUNDLE_SCRIPT}" "${reuse_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' \
    >"${reuse_fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${reuse_fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${reuse_fx}/Sources/PurePT/AppA.swift"
  printf 'mod\n' >"${prebuilt_dir}/PurePTCore.swiftmodule"
  printf 'mod\n' >"${prebuilt_dir}/PurePTFoundationModels.swiftmodule"
  : >"${calls_log}"
  local reuse_out="${TEST_TMP_DIR}/reuse.log"
  PATH="${stub_bin}:${PATH}" \
    STUB_CONST_TAG="run12" \
    bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      APPINTENTS_PREBUILT_CORE_DIR="$2"
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$3" "$4" "$5/Sources/PurePT/AppA.swift"
    ' _ "${reuse_fx}/Scripts/bundle_app.sh" "${prebuilt_dir}" \
    "${protocols}" "${out_file}" "${reuse_fx}" >"${reuse_out}"
  assert_eq "2" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "prebuilt module reuse runs probe and typecheck only"
  if grep -Fq -- "-emit-module " "${calls_log}"; then
    err "FAIL: prebuilt module reuse unexpectedly ran -emit-module"
    return 1
  fi
  assert_contains "${calls_log}" "-I ${prebuilt_dir}" \
    "prebuilt module reuse passes -I prebuilt_dir"
  assert_contains "${reuse_out}" "Reused SwiftPM PurePTCore.swiftmodule" \
    "prebuilt module reuse logs message"
  assert_eq "const:run12" "$(cat "${out_file}")" "prebuilt module reuse output"

  # 12b. Prebuilt dir missing PurePTFoundationModels.swiftmodule emits fresh.
  local partial_fx="${TEST_TMP_DIR}/appintents-partial-fx"
  local partial_prebuilt="${partial_fx}/.build/arm64-apple-macosx/release"
  mkdir -p \
    "${partial_fx}/Scripts" \
    "${partial_fx}/Sources/PurePTCore" \
    "${partial_fx}/Sources/PurePTFoundationModels" \
    "${partial_fx}/Sources/PurePT" \
    "${partial_prebuilt}"
  cp "${BUNDLE_SCRIPT}" "${partial_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' \
    >"${partial_fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${partial_fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${partial_fx}/Sources/PurePT/AppA.swift"
  printf 'mod\n' >"${partial_prebuilt}/PurePTCore.swiftmodule"
  : >"${calls_log}"
  PATH="${stub_bin}:${PATH}" \
    STUB_CONST_TAG="run12b" \
    bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      APPINTENTS_PREBUILT_CORE_DIR="$2"
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$3" "$4" "$5/Sources/PurePT/AppA.swift"
    ' _ "${partial_fx}/Scripts/bundle_app.sh" "${partial_prebuilt}" \
    "${protocols}" "${out_file}" "${partial_fx}"
  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "missing prebuilt FoundationModels emits both modules fresh"
  assert_contains "${calls_log}" "-module-name PurePTFoundationModels" \
    "partial prebuilt fallback emits PurePTFoundationModels"
  assert_eq "const:run12b" "$(cat "${out_file}")" "run12b output"

  # 13. Incompatible prebuilt modules fall back to emit + typecheck.
  local fb_stub="${TEST_TMP_DIR}/appintents-fb-stub"
  local fb_fx="${TEST_TMP_DIR}/appintents-fb-fx"
  local fb_prebuilt="${fb_fx}/.build/out/Products/Release"
  mkdir -p \
    "${fb_stub}" \
    "${fb_fx}/Scripts" \
    "${fb_fx}/Sources/PurePTCore" \
    "${fb_fx}/Sources/PurePTFoundationModels" \
    "${fb_fx}/Sources/PurePT" \
    "${fb_prebuilt}/PurePTCore.swiftmodule" \
    "${fb_prebuilt}/PurePTFoundationModels.swiftmodule"
  cp "${BUNDLE_SCRIPT}" "${fb_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' >"${fb_fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${fb_fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${fb_fx}/Sources/PurePT/AppA.swift"
  cat <<EOF >"${fb_stub}/swiftc"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "Apple Swift version 6.1"
  exit 0
fi
printf '%s\n' "\$*" >>"${calls_log}"
out=""
mod=""
prev=""
use_bad=0
for arg in "\$@"; do
  if [[ "\${prev}" == "-I" && "\${arg}" == "${fb_prebuilt}" ]]; then
    use_bad=1
  fi
  if [[ "\${prev}" == "-emit-const-values-path" ]]; then
    out="\${arg}"
  fi
  if [[ "\${prev}" == "-emit-module-path" ]]; then
    mod="\${arg}"
  fi
  prev="\${arg}"
done
if [[ "\${use_bad}" -eq 1 ]]; then
  echo "incompatible module" >&2
  exit 1
fi
if [[ -n "\${mod}" ]]; then
  mkdir -p "\$(dirname "\${mod}")"
  printf 'mod\n' >"\${mod}"
fi
if [[ -n "\${out}" ]]; then
  printf 'const:run13\n' >"\${out}"
fi
EOF
  chmod 755 "${fb_stub}/swiftc"
  : >"${calls_log}"
  : >"${warn_log}"
  PATH="${fb_stub}:${PATH}" \
    bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      APPINTENTS_PREBUILT_CORE_DIR="$2"
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$3" "$4" "$5/Sources/PurePT/AppA.swift"
    ' _ "${fb_fx}/Scripts/bundle_app.sh" "${fb_prebuilt}" \
    "${protocols}" "${out_file}" "${fb_fx}" 2>"${warn_log}"
  assert_eq "4" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "incompatible prebuilt module falls back to emit + typecheck"
  if grep -F -- "-emit-const-values-path" "${calls_log}" \
    | grep -Fq -- "-I ${fb_prebuilt}"; then
    err "FAIL: full typecheck ran against incompatible prebuilt module"
    return 1
  fi
  assert_contains "${warn_log}" "prebuilt PurePTCore.swiftmodule incompatible" \
    "incompatible prebuilt module logs fallback notice"
  assert_eq "const:run13" "$(cat "${out_file}")" "fallback output"

  # 13b. Passing probe followed by failing full -typecheck falls back cleanly.
  local fb2_stub="${TEST_TMP_DIR}/appintents-fb2-stub"
  local fb2_fx="${TEST_TMP_DIR}/appintents-fb2-fx"
  local fb2_prebuilt="${fb2_fx}/.build/out/Products/Release"
  mkdir -p \
    "${fb2_stub}" \
    "${fb2_fx}/Scripts" \
    "${fb2_fx}/Sources/PurePTCore" \
    "${fb2_fx}/Sources/PurePTFoundationModels" \
    "${fb2_fx}/Sources/PurePT" \
    "${fb2_prebuilt}/PurePTCore.swiftmodule" \
    "${fb2_prebuilt}/PurePTFoundationModels.swiftmodule"
  cp "${BUNDLE_SCRIPT}" "${fb2_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreA {}\n' >"${fb2_fx}/Sources/PurePTCore/CoreA.swift"
  printf 'public struct FMA {}\n' \
    >"${fb2_fx}/Sources/PurePTFoundationModels/FM.swift"
  printf 'struct AppA {}\n' >"${fb2_fx}/Sources/PurePT/AppA.swift"
  cat <<EOF >"${fb2_stub}/swiftc"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "Apple Swift version 6.1"
  exit 0
fi
printf '%s\n' "\$*" >>"${calls_log}"
out=""
mod=""
prev=""
is_const=0
uses_prebuilt=0
for arg in "\$@"; do
  if [[ "\${prev}" == "-I" && "\${arg}" == "${fb2_prebuilt}" ]]; then
    uses_prebuilt=1
  fi
  if [[ "\${prev}" == "-emit-const-values-path" ]]; then
    is_const=1
    out="\${arg}"
  fi
  if [[ "\${prev}" == "-emit-module-path" ]]; then
    mod="\${arg}"
  fi
  prev="\${arg}"
done
if [[ "\${uses_prebuilt}" -eq 1 && "\${is_const}" -eq 1 ]]; then
  echo "full typecheck failed" >&2
  exit 1
fi
if [[ -n "\${mod}" ]]; then
  mkdir -p "\$(dirname "\${mod}")"
  printf 'mod\n' >"\${mod}"
fi
if [[ -n "\${out}" ]]; then
  printf 'const:run13b\n' >"\${out}"
fi
EOF
  chmod 755 "${fb2_stub}/swiftc"
  : >"${calls_log}"
  : >"${warn_log}"
  PATH="${fb2_stub}:${PATH}" \
    bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      APPINTENTS_PREBUILT_CORE_DIR="$2"
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$3" "$4" "$5/Sources/PurePT/AppA.swift"
    ' _ "${fb2_fx}/Scripts/bundle_app.sh" "${fb2_prebuilt}" \
    "${protocols}" "${out_file}" "${fb2_fx}" 2>"${warn_log}"
  assert_eq "5" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "failing full typecheck after probe falls back cleanly"
  assert_contains "${warn_log}" "prebuilt PurePTCore.swiftmodule incompatible" \
    "failing full typecheck logs fallback notice"
  assert_eq "const:run13b" "$(cat "${out_file}")" "run13b fallback output"

  # 14. resolve_prebuilt_core_module_dir validates path boundaries and layouts.
  local res_file_dir
  res_file_dir="$(
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir \
        "$2/.build/arm64-apple-macosx/release/PurePT" arm64 arm64
    ' _ "${reuse_fx}/Scripts/bundle_app.sh" "${reuse_fx}"
  )"
  local expected_file_dir
  expected_file_dir="$(cd "${prebuilt_dir}" && pwd -P)"
  assert_eq "${expected_file_dir}" "${res_file_dir}" \
    "resolve_prebuilt_core_module_dir finds Modules/ file"
  local res_dir_mod
  res_dir_mod="$(
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir \
        "$2/.build/out/Products/Release/PurePT" arm64 arm64
    ' _ "${fb_fx}/Scripts/bundle_app.sh" "${fb_fx}"
  )"
  local expected_dir_mod
  expected_dir_mod="$(cd "${fb_prebuilt}" && pwd -P)"
  assert_eq "${expected_dir_mod}" "${res_dir_mod}" \
    "resolve_prebuilt_core_module_dir finds directory swiftmodule"
  local res_univ_rel
  mkdir -p "${reuse_fx}/.build/apple/Products/Release"
  res_univ_rel="$(
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir \
        "$2/.build/apple/Products/Release/PurePT" universal arm64
    ' _ "${reuse_fx}/Scripts/bundle_app.sh" "${reuse_fx}"
  )"
  assert_eq "${expected_file_dir}" "${res_univ_rel}" \
    "resolve_prebuilt_core_module_dir universal finds arch release Modules/"
  local res_univ_bin
  res_univ_bin="$(
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir \
        "$2/.build/out/Products/Release/PurePT" universal arm64
    ' _ "${fb_fx}/Scripts/bundle_app.sh" "${fb_fx}"
  )"
  assert_eq "${expected_dir_mod}" "${res_univ_bin}" \
    "resolve_prebuilt_core_module_dir universal finds bin_dir swiftmodule"
  assert_fails "reject binary inside .build/bundle" \
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir "$2/.build/bundle/PurePT" arm64 arm64
    ' _ "${reuse_fx}/Scripts/bundle_app.sh" "${reuse_fx}"
  assert_fails "reject binary outside .build" \
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir "$2/PurePT" arm64 arm64
    ' _ "${reuse_fx}/Scripts/bundle_app.sh" "${reuse_fx}"

  # Incomplete rel_dir/Modules (Core only) must fall through to bin_dir.
  local fallthrough_fx="${TEST_TMP_DIR}/appintents-fallthrough-fx"
  local ft_rel="${fallthrough_fx}/.build/arm64-apple-macosx/release/Modules"
  local ft_bin="${fallthrough_fx}/.build/out/Products/Release"
  mkdir -p "${fallthrough_fx}/Scripts" "${ft_rel}" "${ft_bin}"
  cp "${BUNDLE_SCRIPT}" "${fallthrough_fx}/Scripts/bundle_app.sh"
  printf 'mod\n' >"${ft_rel}/PurePTCore.swiftmodule"
  printf 'mod\n' >"${ft_bin}/PurePTCore.swiftmodule"
  printf 'mod\n' >"${ft_bin}/PurePTFoundationModels.swiftmodule"
  local res_ft
  res_ft="$(
    bash -c '
      source "$1"
      resolve_prebuilt_core_module_dir \
        "$2/.build/out/Products/Release/PurePT" universal arm64
    ' _ "${fallthrough_fx}/Scripts/bundle_app.sh" "${fallthrough_fx}"
  )"
  local expected_ft
  expected_ft="$(cd "${ft_bin}" && pwd -P)"
  assert_eq "${expected_ft}" "${res_ft}" \
    "resolve_prebuilt_core_module_dir falls through incomplete Modules/"

  # 15. Verify -num-threads and isolated -O/-Onone widget compilation.
  local wopt_fx="${TEST_TMP_DIR}/widget-opt-fx"
  local wopt_stub="${TEST_TMP_DIR}/widget-opt-stub"
  local wopt_log="${TEST_TMP_DIR}/widget-opt-swiftc.log"
  mkdir -p \
    "${wopt_stub}" \
    "${wopt_fx}/Scripts" \
    "${wopt_fx}/Sources/PurePTCore" \
    "${wopt_fx}/Sources/PurePTWidget" \
    "${wopt_fx}/Extensions/Widget"
  cp "${BUNDLE_SCRIPT}" "${wopt_fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreW {}\n' >"${wopt_fx}/Sources/PurePTCore/CoreW.swift"
  printf 'public struct WidW {}\n' >"${wopt_fx}/Sources/PurePTWidget/WidW.swift"
  printf 'struct MainW {}\n' \
    >"${wopt_fx}/Extensions/Widget/PurePTWidgetExtensionMain.swift"
  cat <<EOF >"${wopt_stub}/swiftc"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "Apple Swift version \${STUB_SWIFT_VER:-6.1}"
  exit 0
fi
if [[ "\${STUB_FAIL_CORE:-0}" == "1" && "\$*" == *"PurePTCore"* ]]; then
  exit 1
fi
printf '%s\n' "\$*" >>"${wopt_log}"
prev=""
for arg in "\$@"; do
  if [[ "\${prev}" == "-o" || "\${prev}" == "-emit-module-path" ]]; then
    mkdir -p "\$(dirname "\${arg}")"
    printf 'stub\n' >"\${arg}"
  fi
  prev="\${arg}"
done
EOF
  chmod 755 "${wopt_stub}/swiftc"

  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "default widget build invokes swiftc 3 times"
  if grep -Fq -- "-Onone" "${wopt_log}"; then
    err "FAIL: default widget build unexpectedly used -Onone"
    return 1
  fi
  assert_eq "3" "$(grep -Fc -- "-num-threads " "${wopt_log}")" \
    "default widget build passes -num-threads to all swiftc calls"
  assert_contains "${wopt_log}" "purept-core-appex-arm64/" \
    "default widget build uses release appex core dir"
  assert_contains "${wopt_log}" "purept-widget-arm64/" \
    "default widget build uses release widget dir"
  assert_contains "${wopt_log}" "-Xlinker -e -Xlinker _NSExtensionMain" \
    "widget link sets _NSExtensionMain entry point"

  local wcore_dir="${wopt_fx}/.build/bundle/purept-core-appex-arm64"
  local wcore_fp="${wcore_dir}/.purept-core.fingerprint"
  [[ -s "${wcore_fp}" ]]

  # Warm widget build reuses fingerprinted PurePTCore cache (2 swiftc calls).
  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "2" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "warm widget build reuses cached PurePTCore"

  # PurePTCore source edit invalidates cache (3 swiftc calls).
  : >"${wopt_log}"
  printf 'public struct CoreW { public init() {} }\n' \
    >"${wopt_fx}/Sources/PurePTCore/CoreW.swift"
  PATH="${wopt_stub}:${PATH}" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "PurePTCore source edit invalidates widget core cache"

  # Adding and deleting a PurePTCore file both invalidate the cache.
  : >"${wopt_log}"
  printf 'public struct CoreW2 {}\n' \
    >"${wopt_fx}/Sources/PurePTCore/CoreW2.swift"
  PATH="${wopt_stub}:${PATH}" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "adding PurePTCore file invalidates widget core cache"

  : >"${wopt_log}"
  rm -f "${wopt_fx}/Sources/PurePTCore/CoreW2.swift"
  PATH="${wopt_stub}:${PATH}" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "removing PurePTCore file invalidates widget core cache"

  # Swift compiler version change invalidates cache.
  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "swiftc version change invalidates widget core cache"

  # SDK path change and SDKSettings.plist edit invalidate cache.
  local wsdk_dir="${TEST_TMP_DIR}/widget-fake-sdk"
  mkdir -p "${wsdk_dir}"
  printf '<plist version="1.0"><dict/></plist>\n' \
    >"${wsdk_dir}/SDKSettings.plist"
  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 "$2" "$3/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "SDK path change invalidates widget core cache"

  : >"${wopt_log}"
  printf '%s\n' \
    '<plist version="1.0"><dict><key>V</key><string>2</string></dict></plist>' \
    >"${wsdk_dir}/SDKSettings.plist"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 "$2" "$3/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "SDKSettings.plist edit invalidates widget core cache"

  # Missing fingerprint or empty libPurePTCore.a forces rebuild.
  : >"${wopt_log}"
  rm -f "${wcore_fp}"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 "$2" "$3/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "missing fingerprint forces widget core rebuild"

  : >"${wopt_log}"
  : >"${wcore_dir}/libPurePTCore.a"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 "$2" "$3/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "empty libPurePTCore.a forces widget core rebuild"

  # Failed core compile clears stale fingerprint so next build recompiles.
  assert_fails "failed widget core compile returns non-zero" \
    env PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" STUB_FAIL_CORE="1" \
    bash -c '
      source "$1"
      compile_swiftc_core_arch arm64 "$2" 1
    ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}"
  [[ ! -e "${wcore_fp}" ]]
  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" STUB_SWIFT_VER="6.2" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 "$2" "$3/out-opt"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wsdk_dir}" "${wopt_fx}"
  assert_eq "3" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "rebuild after failed core compile recompiles PurePTCore"

  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" PUREPT_WIDGET_SWIFT_OPT="-Onone" bash -c '
    source "$1"
    compile_swiftc_core_arch arm64 /fake/sdk 0
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-onone"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "1" "$(head -n 1 "${wopt_log}" | grep -Fc -- "-O ")" \
    "app_ext_mode=0 stays at -O even with PUREPT_WIDGET_SWIFT_OPT=-Onone"
  assert_eq "3" "$(tail -n 3 "${wopt_log}" | grep -Fc -- "-Onone")" \
    "widget build uses -Onone when PUREPT_WIDGET_SWIFT_OPT=-Onone"
  assert_contains "${wopt_log}" "purept-core-appex-onone-arm64/" \
    "-Onone widget build isolates appex core dir"
  assert_contains "${wopt_log}" "purept-widget-onone-arm64/" \
    "-Onone widget build isolates widget dir"
  : >"${wopt_log}"
  PATH="${wopt_stub}:${PATH}" PUREPT_WIDGET_SWIFT_OPT="-Onone" bash -c '
    source "$1"
    compile_swiftc_widget_arch arm64 /fake/sdk "$2/out-onone"
  ' _ "${wopt_fx}/Scripts/bundle_app.sh" "${wopt_fx}"
  assert_eq "2" "$(wc -l <"${wopt_log}" | tr -d ' ')" \
    "warm -Onone widget build reuses isolated appex core cache"
}

test_install_hooks_in_repo_and_worktree() {
  echo "==> Testing install_hooks.sh in standard repo and Git worktree..."
  local std_repo="${TEST_TMP_DIR}/hooks-std-repo"
  local wt_repo="${TEST_TMP_DIR}/hooks-worktree"
  local non_repo="${TEST_TMP_DIR}/hooks-non-repo"
  mkdir -p "${std_repo}/Scripts" "${non_repo}/Scripts"

  cp "${INSTALL_HOOKS_SCRIPT}" "${std_repo}/Scripts/install_hooks.sh"
  cp "${INSTALL_HOOKS_SCRIPT}" "${non_repo}/Scripts/install_hooks.sh"
  chmod 755 "${std_repo}/Scripts/install_hooks.sh" \
    "${non_repo}/Scripts/install_hooks.sh"

  git init "${std_repo}" >/dev/null
  git -C "${std_repo}" config user.name "Test"
  git -C "${std_repo}" config user.email "test@example.com"
  git -C "${std_repo}" add Scripts/install_hooks.sh
  git -C "${std_repo}" commit -m "init" >/dev/null

  "${std_repo}/Scripts/install_hooks.sh" >/dev/null
  if [[ ! -x "${std_repo}/.git/hooks/pre-push" ]]; then
    err "FAIL: pre-push hook missing in standard repo"
    return 1
  fi

  git -C "${std_repo}" worktree add -b wt-branch "${wt_repo}" >/dev/null 2>&1
  "${wt_repo}/Scripts/install_hooks.sh" >/dev/null
  local wt_hooks_dir
  wt_hooks_dir="$(git -C "${wt_repo}" rev-parse --git-path hooks)"
  if [[ "${wt_hooks_dir}" != /* ]]; then
    wt_hooks_dir="${wt_repo}/${wt_hooks_dir}"
  fi
  if [[ ! -x "${wt_hooks_dir}/pre-push" ]]; then
    err "FAIL: pre-push hook missing in worktree (${wt_hooks_dir})"
    return 1
  fi

  assert_fails "install_hooks.sh fails outside Git repo" \
    "${non_repo}/Scripts/install_hooks.sh"
  assert_fails "install_hooks.sh rejects unknown arg" \
    "${std_repo}/Scripts/install_hooks.sh" --bogus
}

test_widget_release_notes() (
  echo "==> Testing WidgetKit notices on existing releases..."
  local publish="${TEST_TMP_DIR}/publish.sh"
  ruby -ryaml -e '
    steps = YAML.safe_load(File.read(ARGV[0])).dig("jobs", "release", "steps")
    puts steps.find { |s| s["name"] == "Publish GitHub Release" }.fetch("run")
  ' "${PROJECT_DIR}/.github/workflows/release.yml" >"${publish}"

  # Simulate an existing release and capture only the replacement body.
  gh() {
    case "$2" in
      view)
        case "$*" in
          *"--json isDraft"*) echo false ;;
          *"--json body"*) printf '%s\n' "${body}" ;;
        esac ;;
      upload) return 0 ;;
      edit)
        [[ "$4" == "--notes" ]] || return 1
        printf '%s\n' "$5" ;;
      *) return 1 ;;
    esac
  }
  local VERSION=2.1.0 IS_PRERELEASE=false GITHUB_SHA=fixture
  local custom="> **WidgetKit limitation:** Keep this compatibility warning."
  local body="${custom}" WIDGET_EXTENSION_ENABLED=false
  local updated
  updated="$(source "${publish}")"
  if [[ "${updated}" != *'PurePTWidgetExtension.appex'* \
    || "${updated}" != *"${custom}" ]]; then
    err "FAIL: expected the generated notice and the custom warning"
    return 1
  fi
  body="${updated}"
  assert_eq "" "$(source "${publish}")" "avoid duplicate widget notices"
  WIDGET_EXTENSION_ENABLED=true
  assert_eq "${custom}" "$(source "${publish}")" "preserve custom warning"
)

test_workflow_yaml_and_hygiene() {
  echo "==> Testing workflow YAML, concurrency, and bundle_app defaults..."
  local ci_yml="${PROJECT_DIR}/.github/workflows/ci.yml"
  local ci_ios_yml="${PROJECT_DIR}/.github/workflows/ci-ios.yml"
  local release_yml="${PROJECT_DIR}/.github/workflows/release.yml"

  ruby -ryaml -e '
    ci = YAML.load_file(ARGV[0])
    rel_text = File.read(ARGV[1])
    rel = YAML.safe_load(rel_text)
    ci_ios = YAML.load_file(ARGV[2])
    ios_on = ci_ios["on"] || ci_ios[true]
    raise "ci-ios.yml missing on trigger block" unless ios_on.is_a?(Hash)
    ios_paths = Array(ios_on.dig("pull_request", "paths"))
    ios_idx = ios_paths.index("iOS/**")
    raise "ci-ios.yml pull_request.paths missing iOS/**" unless ios_idx
    %w[!iOS/README*.md !iOS/CHANGELOG*.md !iOS/docs/**].each do |neg|
      neg_idx = ios_paths.index(neg)
      unless neg_idx && neg_idx > ios_idx
        raise "ci-ios.yml must exclude #{neg} after iOS/**"
      end
    end
    raise "ci.yml missing concurrency" unless ci["concurrency"].is_a?(Hash)
    on_cfg = ci["on"] || ci[true]
    raise "ci.yml missing on trigger block" unless on_cfg.is_a?(Hash)
    if on_cfg.key?("push")
      raise "ci.yml must not trigger on push to avoid starving PR runners"
    end
    pr_types = on_cfg.dig("pull_request", "types")
    req_types = %w[opened synchronize reopened ready_for_review]
    missing = req_types - (pr_types.is_a?(Array) ? pr_types : [])
    unless missing.empty?
      raise "ci.yml pull_request.types missing #{missing.join(",")}"
    end
    %w[merge_group schedule workflow_dispatch].each do |evt|
      raise "ci.yml missing #{evt} trigger" unless on_cfg.key?(evt)
    end
    unless rel["concurrency"].is_a?(Hash)
      raise "release.yml missing concurrency"
    end
    if rel.dig("concurrency", "cancel-in-progress") != false
      raise "release.yml must set cancel-in-progress: false"
    end
    changes_job = ci.dig("jobs", "changes")
    raise "ci.yml missing changes job" unless changes_job.is_a?(Hash)
    if changes_job["runs-on"] != "ubuntu-latest"
      raise "ci.yml changes job must run on ubuntu-latest"
    end
    chg_if = changes_job["if"].to_s
    unless chg_if.include?("github.event.pull_request.draft == false") &&
        chg_if.include?("github.event_name != '\''pull_request'\''")
      raise "ci.yml changes job must skip draft PRs"
    end
    unless changes_job.dig("outputs", "docs_only")
      raise "ci.yml changes job must expose docs_only output"
    end
    mac_job = ci.dig("jobs", "build-and-test")
    raise "ci.yml missing build-and-test job" unless mac_job.is_a?(Hash)
    if mac_job["name"] != "Build & Test (macOS)"
      raise "ci.yml must preserve Build & Test (macOS) job name"
    end
    mac_needs = Array(mac_job["needs"])
    unless mac_needs.include?("changes")
      raise "ci.yml build-and-test must depend on changes job"
    end
    mac_if = mac_job["if"].to_s
    unless mac_if.include?("github.event.pull_request.draft == false") &&
        mac_if.include?("github.event_name != '\''pull_request'\''") &&
        mac_if.include?("needs.changes.outputs.docs_only != '\''true'\''")
      raise "ci.yml build-and-test must skip draft and docs-only PRs"
    end
    mac_steps = mac_job["steps"].map { |s| s["run"].to_s }.join("\n")
    unless mac_steps.include?("Extensions/Browser/scripts/test_extension.sh")
      raise "ci.yml build-and-test must run browser extension tests"
    end
    ray_job = ci.dig("jobs", "raycast-extension")
    raise "ci.yml missing raycast-extension job" unless ray_job.is_a?(Hash)
    if ray_job["runs-on"] != "ubuntu-latest"
      raise "ci.yml raycast-extension must run on ubuntu-latest"
    end
    ray_needs = Array(ray_job["needs"])
    unless ray_needs.include?("changes")
      raise "ci.yml raycast-extension must depend on changes job"
    end
    ray_if = ray_job["if"].to_s
    unless ray_if.include?("github.event.pull_request.draft == false") &&
        ray_if.include?("github.event_name != '\''pull_request'\''") &&
        ray_if.include?("needs.changes.outputs.docs_only != '\''true'\''")
      raise "ci.yml raycast-extension must skip draft and docs-only PRs"
    end
    chg_steps = changes_job["steps"].map { |s| s["run"].to_s }.join("\n")
    unless chg_steps.include?("Assets/readme/.*") &&
        !chg_steps.include?("|Assets/.*")
      raise "ci.yml docs allowlist must scope Assets/ to readme/screenshots"
    end
    ray_steps = ray_job["steps"].map { |s| s["run"].to_s }.join("\n")
    unless ray_steps.include?("test_raycast_extension.sh")
      raise "ci.yml raycast-extension must run test_raycast_extension.sh"
    end
    rel_text.each_line do |line|
      if line.include?("${existing_keychains[@]}") &&
          !line.include?("${existing_keychains[@]+")
        raise "release.yml contains unguarded existing_keychains[@]"
      end
    end
  ' "${ci_yml}" "${release_yml}" "${ci_ios_yml}"

  local docs_re docs_re_lines
  docs_re="$(sed -n "s/.*readonly docs_re='\(.*\)'.*/\1/p" "${ci_yml}")"
  docs_re_lines="$(printf '%s\n' "${docs_re}" | wc -l | tr -d ' ')"
  if [[ -z "${docs_re}" || "${docs_re_lines}" -ne 1 ]]; then
    err "FAIL: failed to extract unique docs_re from ci.yml"
    return 1
  fi
  local -a docs_positive=(
    "README.md"
    "README.zh-CN.md"
    "CHANGELOG.md"
    "CHANGELOG-iOS.md"
    "CONTRIBUTING.md"
    "SECURITY.md"
    "PRIVACY.md"
    "GEMINI.md"
    "LICENSE"
    "LICENSE.md"
    "docs/iOS-RELEASE.md"
    "iOS/README.md"
    "iOS/CHANGELOG.md"
    "iOS/docs/guide.md"
    "Extensions/Browser/README.md"
    "Extensions/Raycast/README.md"
    "Extensions/Raycast/CHANGELOG.md"
    "Extensions/Widget/README.md"
    "Assets/readme/showcase-demo.gif"
    "Assets/screenshots/purept-main-dark.png"
    ".github/ISSUE_TEMPLATE/bug_report.yml"
    ".github/PULL_REQUEST_TEMPLATE.md"
    ".github/FUNDING.yml"
  )
  local -a docs_negative=(
    "Assets/AppIcon.png"
    ".github/workflows/ci.yml"
    ".github/workflows/ci-ios.yml"
    ".agents/skills/purept-dev-workflow/SKILL.md"
    "Sources/PurePTCore/Models/Torrent.swift"
    "Sources/PurePTCore/README.md"
    "Tests/PurePTCoreTests/README.md"
    "Scripts/lint.sh"
    "Casks/purept.rb"
    "Package.swift"
    "Extensions/Browser/extension/manifest.json"
    "Extensions/Raycast/package.json"
    "Extensions/Raycast/src/status.tsx"
    "Extensions/Raycast/src/README.md"
    "Extensions/Widget/Info.plist"
    "iOS/PurePTMobile/App/PurePTMobileApp.swift"
    "iOS/PurePTMobile/README.md"
  )
  local doc_path
  for doc_path in ${docs_positive[@]+"${docs_positive[@]}"}; do
    if [[ ! "${doc_path}" =~ ${docs_re} ]]; then
      err "FAIL: ci.yml docs_re should match ${doc_path}"
      return 1
    fi
  done
  for doc_path in ${docs_negative[@]+"${docs_negative[@]}"}; do
    if [[ "${doc_path}" =~ ${docs_re} ]]; then
      err "FAIL: ci.yml docs_re must not match ${doc_path}"
      return 1
    fi
  done

  if grep -Fq 'mktemp' "${release_yml}" \
    && grep -Fq '.XXXXXX.p12' "${release_yml}"; then
    err "FAIL: release.yml contains BSD-incompatible mktemp .p12 suffix"
    return 1
  fi

  assert_contains "${ci_yml}" "--require-appintents" \
    "ci.yml enforces --require-appintents"
  assert_contains "${ci_yml}" "test_raycast_extension.sh" \
    "ci.yml calls test_raycast_extension.sh"
  assert_contains "${ci_yml}" "actions/checkout@v7" \
    "ci.yml uses actions/checkout@v7"
  assert_contains "${ci_yml}" "actions/cache@v6" \
    "ci.yml uses actions/cache@v6"
  assert_contains "${ci_yml}" "--no-audit --no-fund" \
    "ci.yml passes --no-audit --no-fund to npm ci"
  assert_contains "${ci_yml}" "install_qbittorrent.sh" \
    "ci.yml calls install_qbittorrent.sh"
  assert_contains "${ci_yml}" "PUREPT_QBITTORRENT_DAEMON" \
    "ci.yml configures qBittorrent 5.2 daemon for validation"
  assert_contains "${ci_yml}" "--require-qbittorrent-integration" \
    "ci.yml enforces --require-qbittorrent-integration"
  assert_contains "${ci_yml}" "--forbid-widget-extension" \
    "ci.yml enforces --forbid-widget-extension"
  assert_contains "${ci_yml}" "PUREPT_SKIP_FULL_LINT_IN_PKG_TEST" \
    "ci.yml skips duplicate full lint scan in test_packaging.sh"
  assert_contains "${ci_yml}" "raycast-npm-" \
    "ci.yml caches Raycast npm dependencies"
  assert_contains "${ci_yml}" "raycast-node-modules-" \
    "ci.yml caches Raycast node_modules"
  assert_contains "${ci_yml}" "--prefer-offline" \
    "ci.yml runs npm ci --prefer-offline"
  assert_contains "${ci_yml}" "swiftpm-" \
    "ci.yml caches SwiftPM build artifacts"
  if grep -Fq ".build/bundle" "${ci_yml}"; then
    err "FAIL: ci.yml must not cache .build/bundle"
    return 1
  fi
  if grep -Fq ".build/arm64-apple-macosx" "${ci_yml}"; then
    err "FAIL: ci.yml must not cache .build/arm64-apple-macosx"
    return 1
  fi
  assert_contains "${ci_yml}" "lint_tmp" \
    "ci.yml verifies lint.sh leaves no temp files in TMPDIR"
  assert_contains "${release_yml}" "lint_tmp" \
    "release.yml verifies lint.sh leaves no temp files in TMPDIR"
  assert_contains "${release_yml}" "PUREPT_SKIP_FULL_LINT_IN_PKG_TEST" \
    "release.yml skips duplicate full lint scan in test_packaging.sh"
  assert_contains "${release_yml}" "raycast-npm-" \
    "release.yml caches Raycast npm dependencies"
  assert_contains "${release_yml}" "--prefer-offline" \
    "release.yml runs npm ci --prefer-offline"
  assert_contains "${release_yml}" "--no-audit --no-fund" \
    "release.yml passes --no-audit --no-fund to npm ci"
  assert_contains "${release_yml}" "--require-appintents" \
    "release.yml enforces --require-appintents"
  assert_contains "${release_yml}" "test_raycast_extension.sh" \
    "release.yml calls test_raycast_extension.sh"
  assert_contains "${release_yml}" "generate_appcast.sh" \
    "release.yml calls generate_appcast.sh"
  assert_contains "${release_yml}" "--require-sparkle" \
    "release.yml enforces --require-sparkle"
  assert_contains "${release_yml}" "SPARKLE_SIGNING_CONFIGURED" \
    "release.yml tracks SPARKLE_SIGNING_CONFIGURED"
  assert_contains "${release_yml}" "package_extension.sh" \
    "release.yml calls package_extension.sh"
  assert_contains "${release_yml}" "purept-companion-chrome-mv3.zip" \
    "release.yml packages purept-companion-chrome-mv3.zip"
  assert_contains "${release_yml}" "actions/checkout@v7" \
    "release.yml uses actions/checkout@v7"
  assert_contains "${release_yml}" "actions/cache@v6" \
    "release.yml uses actions/cache@v6"
  assert_contains "${release_yml}" "actions/upload-artifact@v7" \
    "release.yml uses actions/upload-artifact@v7"
  assert_contains "${release_yml}" "install_qbittorrent.sh" \
    "release.yml calls install_qbittorrent.sh"
  assert_contains "${release_yml}" "PUREPT_QBITTORRENT_DAEMON" \
    "release.yml configures qBittorrent 5.2 daemon for validation"
  assert_contains "${release_yml}" "--require-qbittorrent-integration" \
    "release.yml enforces --require-qbittorrent-integration"
  local rel_marker
  for rel_marker in \
    "WIDGET_EXTENSION_ENABLED" \
    "APPLE_TEAM_ID" \
    "APPLE_HOST_PROVISION_PROFILE_BASE64" \
    "APPLE_WIDGET_PROVISION_PROFILE_BASE64" \
    "--embed-widget-extension" \
    "--host-provision-profile" \
    "--widget-provision-profile" \
    "--require-widget-extension" \
    "--require-widget-provisioning" \
    "--forbid-widget-extension" \
    "WidgetKit limitation:"; do
    assert_contains "${release_yml}" "${rel_marker}" \
      "release.yml contains ${rel_marker}"
  done

  local help_out="${TEST_TMP_DIR}/bundle-help.txt"
  "${BUNDLE_SCRIPT}" --help >"${help_out}"
  assert_contains "${help_out}" "(default: 2.6.0)" \
    "bundle_app.sh default version 2.6.0"
}

test_sparkle_signing_and_plist_validation() {
  echo "==> Testing Sparkle inside-out signing and Info.plist validation..."
  local fixture_app="${TEST_TMP_DIR}/SparkleFixture.app"
  local fw_dir="${fixture_app}/Contents/Frameworks/Sparkle.framework"
  local ver_dir="${fw_dir}/Versions/B"
  local xpc_dir="${ver_dir}/XPCServices"
  local dl_exec="${xpc_dir}/Downloader.xpc/Contents/MacOS/Downloader"
  local inst_exec="${xpc_dir}/Installer.xpc/Contents/MacOS/Installer"
  local upd_exec="${ver_dir}/Updater.app/Contents/MacOS/Updater"
  local auto_exec="${ver_dir}/Autoupdate"
  local fw_bin="${ver_dir}/Sparkle"
  local main_exec="${fixture_app}/Contents/MacOS/PurePT"

  mkdir -p \
    "$(dirname "${dl_exec}")" \
    "$(dirname "${inst_exec}")" \
    "$(dirname "${upd_exec}")" \
    "$(dirname "${main_exec}")"
  cp /usr/bin/true "${dl_exec}"
  cp /usr/bin/true "${inst_exec}"
  cp /usr/bin/true "${upd_exec}"
  cp /usr/bin/true "${auto_exec}"
  cp /usr/bin/true "${fw_bin}"
  cp /usr/bin/true "${main_exec}"
  chmod 755 \
    "${dl_exec}" "${inst_exec}" "${upd_exec}" \
    "${auto_exec}" "${fw_bin}" "${main_exec}"

  local stub_bin="${TEST_TMP_DIR}/stub-sparkle-codesign"
  local sign_log="${TEST_TMP_DIR}/sparkle-codesign.log"
  mkdir -p "${stub_bin}"
  : >"${sign_log}"
  cat <<EOF >"${stub_bin}/codesign"
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${sign_log}"
exit 0
EOF
  chmod 755 "${stub_bin}/codesign"

  PATH="${stub_bin}:${PATH}" \
    bash -c \
    'source "$1"; sign_app_bundle "$2" "Developer ID Application: Test"' \
    _ "${BUNDLE_SCRIPT}" "${fixture_app}"

  local dl_line=""
  dl_line="$(grep -F "${ver_dir}/XPCServices/Downloader.xpc" "${sign_log}" \
    | head -n 1 || true)"
  if [[ -z "${dl_line}" \
    || "${dl_line}" != *"--preserve-metadata=entitlements"* ]]; then
    err "FAIL: Downloader.xpc missing --preserve-metadata=entitlements"
    return 1
  fi

  local forbidden
  for forbidden in "${dl_exec}" "${inst_exec}" "${upd_exec}" "${fw_bin}"; do
    if grep -Fq " ${forbidden}" "${sign_log}"; then
      err "FAIL: nested bundle executable pre-signed directly: ${forbidden}"
      return 1
    fi
  done

  local -a targets=()
  local line
  while IFS= read -r line; do
    [[ "${line}" == --verify* ]] && continue
    targets+=("${line##* }")
  done <"${sign_log}"

  assert_eq "7" "${#targets[@]}" "Sparkle fixture sign target count"
  assert_eq "${fw_dir}" "${targets[4]}" "5th signed: Sparkle.framework"
  assert_eq "${main_exec}" "${targets[5]}" "6th signed: main executable"
  assert_eq "${fixture_app}" "${targets[6]}" "7th signed: outer app"

  local valid_pub_key
  valid_pub_key="$(openssl rand -base64 32)"
  local built_app="${TEST_TMP_DIR}/PurePT.app"
  if [[ -d "${built_app}" ]]; then
    local no_sparkle_app="${TEST_TMP_DIR}/NoSparkle.app"
    rm -rf "${no_sparkle_app}"
    ditto "${built_app}" "${no_sparkle_app}"
    rm -rf "${no_sparkle_app}/Contents/Frameworks/Sparkle.framework"
    assert_fails "smoke_test_app --require-sparkle fails without framework" \
      "${SMOKE_SCRIPT}" --skip-launch --require-sparkle "${no_sparkle_app}"

    if [[ -d "${built_app}/Contents/Frameworks/Sparkle.framework" ]]; then
      "${SMOKE_SCRIPT}" --skip-launch --require-sparkle "${built_app}"
    fi

    local plist_copy="${TEST_TMP_DIR}/SparkleTest.app"
    rm -rf "${plist_copy}"
    ditto "${built_app}" "${plist_copy}"
    local test_plist="${plist_copy}/Contents/Info.plist"
    local test_feed="https://github.com/meqiangxu/PurePT"
    test_feed="${test_feed}/releases/latest/download/appcast.xml"
    bash -c "
      source '${BUNDLE_SCRIPT}'
      write_info_plist '${test_plist}' '1.2.3' '9' \
        '${test_feed}' \
        '${valid_pub_key}'
    "
    /usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "${test_plist}" \
      >/dev/null
    bash -c "
      source '${SMOKE_SCRIPT}'
      validate_info_plist '${test_plist}'
    "

    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey invalid-key" "${test_plist}"
    assert_fails "smoke_test_app rejects malformed SUPublicEDKey" \
      bash -c "source '${SMOKE_SCRIPT}'; validate_info_plist '${test_plist}'"

    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey ${valid_pub_key}" \
      "${test_plist}"
    local bad_port_feed="https://github.com:8443/meqiangxu/PurePT/appcast.xml"
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL ${bad_port_feed}" \
      "${test_plist}"
    assert_fails "smoke_test_app rejects non-443 SUFeedURL port" \
      bash -c "source '${SMOKE_SCRIPT}'; validate_info_plist '${test_plist}'"

    assert_fails "bundle_app rejects http:// sparkle feed URL" \
      "${BUNDLE_SCRIPT}" --sparkle-feed-url "http://example.com/appcast.xml"
    assert_fails "bundle_app rejects non-443 sparkle feed URL port" \
      "${BUNDLE_SCRIPT}" --sparkle-feed-url "${bad_port_feed}"
    assert_fails "bundle_app rejects non-32-byte sparkle public key" \
      "${BUNDLE_SCRIPT}" --sparkle-public-ed-key "$(openssl rand -base64 16)"
  fi

  echo "==> Testing universal-binary LC_RPATH sanitization..."
  local rpath_c="${TEST_TMP_DIR}/rpath_main.c"
  local arm64_bin="${TEST_TMP_DIR}/rpath_arm64"
  local x86_bin="${TEST_TMP_DIR}/rpath_x86_64"
  local univ_bin="${TEST_TMP_DIR}/rpath_universal"
  printf 'int main(void) { return 0; }\n' >"${rpath_c}"
  clang -arch arm64 -Wl,-rpath,"/.build/arm64-apple-macosx/release" \
    "${rpath_c}" -o "${arm64_bin}"
  clang -arch x86_64 -Wl,-rpath,"/.build/x86_64-apple-macosx/release" \
    "${rpath_c}" -o "${x86_bin}"
  lipo -create "${arm64_bin}" "${x86_bin}" -output "${univ_bin}"

  bash -c "source '${BUNDLE_SCRIPT}'; sanitize_binary_rpaths '${univ_bin}' 1"

  local slice
  for slice in arm64 x86_64; do
    local slice_bin="${TEST_TMP_DIR}/check_${slice}"
    lipo "${univ_bin}" -thin "${slice}" -output "${slice_bin}"
    local slice_rpaths
    slice_rpaths="$(otool -l "${slice_bin}" | grep -A 2 "cmd LC_RPATH" || true)"
    if grep -Fq "/.build/" <<<"${slice_rpaths}"; then
      err "FAIL: ${slice} slice still contains /.build/ rpath"
      return 1
    fi
    if ! grep -Fq "@executable_path/../Frameworks" <<<"${slice_rpaths}"; then
      err "FAIL: ${slice} slice missing @executable_path/../Frameworks rpath"
      return 1
    fi
  done

  echo "==> Testing Sparkle otool -L linkage & pre-build discovery ordering..."
  local unlinked_app="${TEST_TMP_DIR}/UnlinkedSparkle.app"
  local unlinked_exec="${unlinked_app}/Contents/MacOS/PurePT"
  local unlinked_fw="${unlinked_app}/Contents/Frameworks/Sparkle.framework"
  mkdir -p "$(dirname "${unlinked_exec}")" "${unlinked_fw}"
  clang -arch arm64 -Wl,-rpath,"@executable_path/../Frameworks" \
    "${rpath_c}" -o "${unlinked_exec}"
  cp /usr/bin/true "${unlinked_fw}/Sparkle"
  chmod 755 "${unlinked_fw}/Sparkle"

  assert_fails "smoke_test_app --require-sparkle rejects unlinked binary" \
    bash -c "
      source '${SMOKE_SCRIPT}'
      validate_sparkle_framework '${unlinked_app}' 1
    "

  assert_fails "embed_sparkle_framework rejects unlinked binary when required" \
    bash -c "
      source '${BUNDLE_SCRIPT}'
      embed_sparkle_framework \
        '${unlinked_exec}' '${unlinked_app}/Contents/Frameworks' \
        '${unlinked_exec}' '' 1
    "

  local prebuild_line build_line
  prebuild_line="$(
    grep -n 'prebuild_fw=' "${BUNDLE_SCRIPT}" | head -n 1 | cut -d: -f1
  )"
  build_line="$(
    grep -n 'binary_path="$(build_release_binary' "${BUNDLE_SCRIPT}" \
      | head -n 1 | cut -d: -f1
  )"
  if [[ -z "${prebuild_line}" || -z "${build_line}" \
    || "${prebuild_line}" -ge "${build_line}" ]]; then
    err "FAIL: pre-build Sparkle discovery must precede build_release_binary"
    return 1
  fi
}

test_generate_appcast() {
  echo "==> Testing generate_appcast.sh EdDSA signing & XML validation..."
  local priv_key
  priv_key="$(openssl rand -base64 32)"
  local pub_key
  pub_key="$(
    SPARKLE_EDDSA_PRIVATE_KEY="${priv_key}" \
      "${APPCAST_SCRIPT}" --print-public-key
  )"

  local decoded_pub_len
  decoded_pub_len="$(
    printf '%s' "${pub_key}" | base64 --decode | wc -c | tr -d ' '
  )"
  assert_eq "32" "${decoded_pub_len}" "derived SUPublicEDKey length"

  local dummy_zip="${TEST_TMP_DIR}/PurePT-1.2.3-macOS.zip"
  printf 'dummy-release-archive-bytes\n' >"${dummy_zip}"
  local appcast_out="${TEST_TMP_DIR}/appcast.xml"

  local skip_msg
  skip_msg="$(
    env -u SPARKLE_EDDSA_PRIVATE_KEY \
      "${APPCAST_SCRIPT}" \
      --archive "${dummy_zip}" \
      --version "1.2.3" \
      --build "42" \
      --output "${appcast_out}"
  )"
  assert_contains <(printf '%s\n' "${skip_msg}") \
    "Sparkle EdDSA signing skipped" "skip without private key"

  assert_fails "generate_appcast --require-signing fails without key" \
    env -u SPARKLE_EDDSA_PRIVATE_KEY \
    "${APPCAST_SCRIPT}" \
    --archive "${dummy_zip}" \
    --version "1.2.3" \
    --build "42" \
    --output "${appcast_out}" \
    --require-signing

  local bad_16_key
  bad_16_key="$(openssl rand -base64 16 | tr -d '\n')"
  assert_fails "generate_appcast --print-public-key rejects 16-byte key" \
    env SPARKLE_EDDSA_PRIVATE_KEY="${bad_16_key}" \
    "${APPCAST_SCRIPT}" --print-public-key

  local legacy_96_key
  legacy_96_key="$(openssl rand -base64 96 | tr -d '\n')"
  assert_fails "cryptokit helper rejects 96-byte key without sign_update" \
    bash -c "
      source '${APPCAST_SCRIPT}'
      WORK_TMP_DIR='${TEST_TMP_DIR}'
      SPARKLE_EDDSA_PRIVATE_KEY='${legacy_96_key}' \
        run_cryptokit_helper --public-key
    "
  if bash -c "source '${APPCAST_SCRIPT}'; resolve_sign_update_bin ''" \
    >/dev/null 2>&1; then
    local legacy_pub
    legacy_pub="$(
      SPARKLE_EDDSA_PRIVATE_KEY="${legacy_96_key}" \
        "${APPCAST_SCRIPT}" --print-public-key
    )"
    if [[ -z "${legacy_pub}" ]]; then
      err "FAIL: expected 96-byte --print-public-key with sign_update"
      return 1
    fi
  else
    assert_fails "generate_appcast --print-public-key rejects 96-byte key" \
      env SPARKLE_EDDSA_PRIVATE_KEY="${legacy_96_key}" \
      "${APPCAST_SCRIPT}" --print-public-key
  fi

  local bad_dl_url="https://github.com:8443/meqiangxu/PurePT/PurePT.zip"
  assert_fails "generate_appcast rejects non-443 download URL port" \
    env SPARKLE_EDDSA_PRIVATE_KEY="${priv_key}" \
    "${APPCAST_SCRIPT}" \
    --archive "${dummy_zip}" \
    --version "1.2.3" \
    --build "42" \
    --download-url "${bad_dl_url}" \
    --output "${appcast_out}" \
    --require-signing

  local query_dl_url="https://github.com/meqiangxu/PurePT/releases/download"
  query_dl_url="${query_dl_url}/v1.2.3/PurePT-1.2.3-macOS.zip?a=1&b=2"
  SPARKLE_EDDSA_PRIVATE_KEY="${priv_key}" \
    "${APPCAST_SCRIPT}" \
    --archive "${dummy_zip}" \
    --version "1.2.3" \
    --build "42" \
    --download-url "${query_dl_url}" \
    --output "${appcast_out}" \
    --require-signing

  xmllint --noout "${appcast_out}"
  assert_contains "${appcast_out}" "<sparkle:version>42</sparkle:version>" \
    "appcast build number"
  assert_contains "${appcast_out}" \
    "<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>" \
    "appcast short version"
  assert_contains "${appcast_out}" "a=1&amp;b=2" \
    "XML-escaped query ampersand"

  local extracted_sig
  extracted_sig="$(
    sed -nE 's/.*sparkle:edSignature="([^"]+)".*/\1/p' "${appcast_out}" \
      | head -n 1
  )"
  if [[ -z "${extracted_sig}" ]]; then
    err "FAIL: missing sparkle:edSignature in ${appcast_out}"
    return 1
  fi

  local verify_swift="${TEST_TMP_DIR}/verify_eddsa.swift"
  cat <<'SWIFT' >"${verify_swift}"
import CryptoKit
import Foundation

let args = CommandLine.arguments
let pubData = Data(base64Encoded: args[1])!
let sigData = Data(base64Encoded: args[2])!
let archiveData = try Data(contentsOf: URL(fileURLWithPath: args[3]))
let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
guard pubKey.isValidSignature(sigData, for: archiveData) else {
  fputs("EdDSA signature verification failed\n", stderr)
  exit(1)
}
SWIFT
  swift "${verify_swift}" "${pub_key}" "${extracted_sig}" "${dummy_zip}"

  local stub_sign="${TEST_TMP_DIR}/stub-sign-update"
  local argv_log="${TEST_TMP_DIR}/sign-update-argv.log"
  local fake_sig
  fake_sig="$(openssl rand -base64 64 | tr -d '\n')"
  cat <<EOF >"${stub_sign}"
#!/usr/bin/env bash
printf '%s\n' "\$*" >"${argv_log}"
cat >/dev/null
printf '%s\n' "${fake_sig}"
EOF
  chmod 755 "${stub_sign}"

  local stub_appcast="${TEST_TMP_DIR}/stub-appcast.xml"
  SPARKLE_EDDSA_PRIVATE_KEY="${priv_key}" \
    "${APPCAST_SCRIPT}" \
    --archive "${dummy_zip}" \
    --version "1.2.4" \
    --build "43" \
    --sign-update-bin "${stub_sign}" \
    --output "${stub_appcast}" \
    --require-signing

  assert_contains "${argv_log}" "--ed-key-file -" \
    "sign_update reads key from stdin"
  if grep -Fq "${priv_key}" "${argv_log}"; then
    err "FAIL: SPARKLE_EDDSA_PRIVATE_KEY leaked into sign_update argv"
    return 1
  fi
  assert_contains "${stub_appcast}" "sparkle:edSignature=\"${fake_sig}\"" \
    "appcast uses sign_update signature"

  # Verify resolve_sign_update_bin excludes old_dsa_scripts, requires */bin/,
  # and sorts deterministically even if PROJECT_DIR contains old_dsa_scripts.
  local disc_fx="${TEST_TMP_DIR}/old_dsa_scripts/appcast-disc-fx"
  mkdir -p "${disc_fx}/Scripts"
  local disc_fx_real
  disc_fx_real="$(cd "${disc_fx}" && pwd)"
  local disc_art="${disc_fx_real}/.build/artifacts"
  local dsa_a="${disc_art}/aaa/old_dsa_scripts/bin/sign_update"
  local dsa_b="${disc_art}/sparkle/Sparkle/bin/old_dsa_scripts/sign_update"
  local non_bin="${disc_art}/000/not_bin/sign_update"
  local good_z="${disc_art}/sparkle/Sparkle/bin/sign_update"
  local good_a="${disc_art}/aaa/bin/sign_update"
  mkdir -p \
    "$(dirname "${dsa_a}")" \
    "$(dirname "${dsa_b}")" \
    "$(dirname "${non_bin}")" \
    "$(dirname "${good_z}")"
  cp "${APPCAST_SCRIPT}" "${disc_fx}/Scripts/generate_appcast.sh"
  printf '#!/usr/bin/env bash\nexit 1\n' >"${dsa_a}"
  printf '#!/usr/bin/env bash\nexit 1\n' >"${dsa_b}"
  printf '#!/usr/bin/env bash\nexit 1\n' >"${non_bin}"
  chmod 755 "${dsa_a}" "${dsa_b}" "${non_bin}"

  assert_fails "resolve_sign_update_bin ignores old_dsa_scripts and non-bin" \
    bash -c 'source "$1"; resolve_sign_update_bin ""' \
    _ "${disc_fx}/Scripts/generate_appcast.sh"

  printf '#!/usr/bin/env bash\nexit 0\n' >"${good_z}"
  chmod 755 "${good_z}"
  local resolved_sign
  resolved_sign="$(
    bash -c 'source "$1"; resolve_sign_update_bin ""' \
      _ "${disc_fx}/Scripts/generate_appcast.sh"
  )"
  assert_eq "${good_z}" "${resolved_sign}" \
    "resolve_sign_update_bin picks Sparkle bin/sign_update over old_dsa_scripts"

  mkdir -p "$(dirname "${good_a}")"
  printf '#!/usr/bin/env bash\nexit 0\n' >"${good_a}"
  chmod 755 "${good_a}"
  resolved_sign="$(
    bash -c 'source "$1"; resolve_sign_update_bin ""' \
      _ "${disc_fx}/Scripts/generate_appcast.sh"
  )"
  assert_eq "${good_a}" "${resolved_sign}" \
    "resolve_sign_update_bin sorts */bin/sign_update deterministically"
}

test_entitlements_and_widget_bundling() {
  echo "==> Testing Team ID extraction, entitlements, and widget signing..."
  local team_id
  team_id="$(
    bash -c 'source "$1"; extract_team_id_from_identity "$2"' \
      _ "${BUNDLE_SCRIPT}" "Developer ID Application: PurePT (ABC123DEF4)"
  )"
  assert_eq "ABC123DEF4" "${team_id}" "extract Team ID from identity"

  local empty_team
  empty_team="$(
    bash -c 'source "$1"; extract_team_id_from_identity "$2"' \
      _ "${BUNDLE_SCRIPT}" "ad-hoc"
  )"
  assert_eq "" "${empty_team}" "empty Team ID when missing"

  local host_tmpl="${PROJECT_DIR}/Extensions/Widget/PurePT.entitlements"
  local widget_tmpl
  widget_tmpl="${PROJECT_DIR}/Extensions/Widget/PurePTWidget.entitlements"
  local host_rendered="${TEST_TMP_DIR}/host.entitlements"
  local widget_rendered="${TEST_TMP_DIR}/widget.entitlements"

  bash -c 'source "$1"; render_entitlements_plist "$2" "$3" "$4" "$5"' \
    _ "${BUNDLE_SCRIPT}" "${host_tmpl}" "${host_rendered}" "ABC123DEF4" ""
  assert_contains "${host_rendered}" \
    "<string>ABC123DEF4.group.com.purept.shared</string>" \
    "rendered host App Group"

  bash -c 'source "$1"; render_entitlements_plist "$2" "$3" "$4" "$5"' \
    _ "${BUNDLE_SCRIPT}" "${widget_tmpl}" "${widget_rendered}" \
    "ABC123DEF4" "ABC123DEF4.group.com.purept.shared"
  assert_contains "${widget_rendered}" \
    "<string>ABC123DEF4.group.com.purept.shared</string>" \
    "rendered widget App Group"
  assert_contains "${widget_rendered}" \
    "<key>com.apple.security.app-sandbox</key>" \
    "rendered widget sandbox key"

  local unresolved_tmpl="${TEST_TMP_DIR}/unresolved.entitlements"
  printf '<string>$(UNKNOWN_VAR)foo</string>\n' >"${unresolved_tmpl}"
  assert_fails "reject unresolved Xcode variable in entitlements" \
    bash -c 'source "$1"; render_entitlements_plist "$2" "$3" "$4" "$5"' \
    _ "${BUNDLE_SCRIPT}" "${unresolved_tmpl}" \
    "${TEST_TMP_DIR}/bad.entitlements" "ABC123DEF4" ""

  local ent_app="${TEST_TMP_DIR}/EntitlementFixture.app"
  local appex_exec
  appex_exec="${ent_app}/Contents/PlugIns/PurePTWidgetExtension.appex"
  appex_exec+="/Contents/MacOS/PurePTWidgetExtension"
  local main_exec="${ent_app}/Contents/MacOS/PurePT"
  mkdir -p "$(dirname "${appex_exec}")" "$(dirname "${main_exec}")"
  : >"${appex_exec}"
  : >"${main_exec}"
  chmod 755 "${appex_exec}" "${main_exec}"

  local stub_bin="${TEST_TMP_DIR}/stub-ent-codesign"
  local sign_log="${TEST_TMP_DIR}/ent-codesign.log"
  mkdir -p "${stub_bin}"
  : >"${sign_log}"
  cat <<EOF >"${stub_bin}/codesign"
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${sign_log}"
exit 0
EOF
  chmod 755 "${stub_bin}/codesign"

  PATH="${stub_bin}:${PATH}" \
    bash -c 'source "$1"; sign_app_bundle "$2" "$3" "$4" "$5"' \
    _ "${BUNDLE_SCRIPT}" "${ent_app}" \
    "Developer ID Application: Test (ABC123DEF4)" \
    "${host_rendered}" "${widget_rendered}"

  local appex_dir="${ent_app}/Contents/PlugIns/PurePTWidgetExtension.appex"
  local appex_line
  appex_line="$(grep -F "${appex_dir}" "${sign_log}" | head -n 1 || true)"
  if [[ -z "${appex_line}" \
    || "${appex_line}" != *"--entitlements ${widget_rendered}"* ]]; then
    err "FAIL: widget appex missing --entitlements ${widget_rendered}"
    return 1
  fi

  local main_line
  main_line="$(grep -F " ${main_exec}" "${sign_log}" | head -n 1 || true)"
  if [[ -z "${main_line}" \
    || "${main_line}" != *"--entitlements ${host_rendered}"* ]]; then
    err "FAIL: main exec missing --entitlements ${host_rendered}"
    return 1
  fi

  if command -v swiftc >/dev/null 2>&1 \
    && [[ -x /usr/libexec/PlistBuddy ]]; then
    assert_widget_option_error() {
      local description="$1"
      shift
      local status=0
      "${BUNDLE_SCRIPT}" --output "${TEST_TMP_DIR}/Rejected.app" "$@" \
        >"${TEST_TMP_DIR}/option.log" 2>&1 || status=$?
      assert_eq "2" "${status}" "${description}"
    }
    assert_widget_option_error "reject widget profile without embed flag" \
      --widget-provision-profile "${host_rendered}"
    assert_widget_option_error "reject host-only profile when embedding" \
      --embed-widget-extension \
      --host-provision-profile "${host_rendered}"
    assert_widget_option_error "reject widget-only profile when embedding" \
      --embed-widget-extension \
      --widget-provision-profile "${widget_rendered}"
    assert_widget_option_error "reject signed widget without Team ID or group" \
      --embed-widget-extension \
      --sign-identity "Developer ID Application: Test"
    assert_contains "${TEST_TMP_DIR}/option.log" "requires a Team ID" \
      "missing team diagnostic"
    assert_widget_option_error "reject non-prefixed App Group when signed" \
      --embed-widget-extension \
      --sign-identity "Developer ID Application: Test (ABC123DEF4)" \
      --app-group "group.com.purept.shared"
    assert_widget_option_error "reject unprefixed App Group w/o Team ID" \
      --embed-widget-extension \
      --sign-identity "Developer ID Application: Test" \
      --app-group "group.com.purept.shared"
    assert_widget_option_error "reject mismatched --team-id and identity" \
      --embed-widget-extension \
      --sign-identity "Developer ID Application: Test (ABC123DEF4)" \
      --team-id "ZZZ999YYY8"

    local adhoc_grp
    adhoc_grp="$(
      bash -c 'source "$1"; resolve_widget_app_group "" "" "" 1' \
        _ "${BUNDLE_SCRIPT}"
    )"
    assert_eq "group.com.purept.shared" "${adhoc_grp}" \
      "ad-hoc embed widget defaults resolved_app_group"

    local prof_dir="${TEST_TMP_DIR}/profiles"
    local prof_bin="${TEST_TMP_DIR}/stub-security"
    mkdir -p "${prof_dir}" "${prof_bin}"
    cat <<'EOF' >"${prof_bin}/security"
#!/usr/bin/env bash
if [[ "$1" == "cms" && "$2" == "-D" && "$3" == "-i" ]]; then
  if [[ -f "$4" ]] && head -n 1 "$4" | grep -q '^<?xml'; then
    cat "$4"
    exit 0
  fi
  echo "invalid cms profile" >&2
  exit 1
fi
exec /usr/bin/security "$@"
EOF
    chmod 755 "${prof_bin}/security"

    local host_prof="${prof_dir}/host.provisionprofile"
    local widget_prof="${prof_dir}/widget.provisionprofile"
    local other_team_wprof="${prof_dir}/other-team-widget.provisionprofile"
    local bad_team_prof="${prof_dir}/bad-team.provisionprofile"
    local bad_id_prof="${prof_dir}/bad-id.provisionprofile"
    local foreign_prof="${prof_dir}/foreign.provisionprofile"
    local bad_grp_prof="${prof_dir}/bad-grp.provisionprofile"
    local expired_prof="${prof_dir}/expired.provisionprofile"
    local no_exp_prof="${prof_dir}/no-exp.provisionprofile"
    local dev_prof="${prof_dir}/dev.provisionprofile"
    local ambiguous_prof="${prof_dir}/ambiguous.provisionprofile"
    local corrupt_prof="${prof_dir}/corrupt.provisionprofile"
    printf 'not-a-plist\n' >"${corrupt_prof}"

    write_stub_profile() {
      local dest="$1"
      local tid="$2"
      local app_id="$3"
      local grp="$4"
      local exp_date="${5-2099-01-01T00:00:00Z}"
      local mode="${6-dist}"
      local extra_xml=""
      if [[ -n "${exp_date}" ]]; then
        extra_xml+="  <key>ExpirationDate</key>"$'\n'
        extra_xml+="  <date>${exp_date}</date>"$'\n'
      fi
      if [[ "${mode}" == "dist" ]]; then
        extra_xml+="  <key>ProvisionsAllDevices</key><true/>"$'\n'
      elif [[ "${mode}" == "dev" ]]; then
        extra_xml+="  <key>ProvisionedDevices</key>"$'\n'
        extra_xml+="  <array><string>00008103-TEST</string></array>"$'\n'
      fi
      cat <<EOF >"${dest}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>DeveloperCertificates</key>
  <array><data>b2xk</data><data>bGVhZg==</data></array>
  <key>TeamIdentifier</key>
  <array><string>${tid}</string></array>
${extra_xml}  <key>Entitlements</key>
  <dict>
    <key>com.apple.application-identifier</key>
    <string>${app_id}</string>
    <key>com.apple.security.application-groups</key>
    <array><string>${grp}</string></array>
  </dict>
</dict>
</plist>
EOF
    }
    write_stub_profile "${host_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app" "ABC123DEF4.group.com.purept.shared"
    write_stub_profile "${widget_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.*"
    write_stub_profile "${foreign_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ZZZ999YYY8.*"
    write_stub_profile "${other_team_wprof}" "ZZZ999YYY8" \
      "ZZZ999YYY8.com.purept.app.widget" "ABC123DEF4.group.com.purept.shared"
    write_stub_profile "${bad_team_prof}" "ZZZ999YYY8" \
      "ZZZ999YYY8.com.purept.app" "ABC123DEF4.group.com.purept.shared"
    write_stub_profile "${bad_id_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.other.app" "ABC123DEF4.group.com.purept.shared"
    write_stub_profile "${bad_grp_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.group.com.other"
    write_stub_profile "${expired_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.group.com.purept.shared" \
      "2020-01-01T00:00:00Z" "dist"
    write_stub_profile "${no_exp_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.group.com.purept.shared" \
      "" "dist"
    write_stub_profile "${dev_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.group.com.purept.shared" \
      "2099-01-01T00:00:00Z" "dev"
    write_stub_profile "${ambiguous_prof}" "ABC123DEF4" \
      "ABC123DEF4.com.purept.app.widget" "ABC123DEF4.group.com.purept.shared" \
      "2099-01-01T00:00:00Z" "none"

    assert_fails "bundle_app main rejects mismatched profile TeamIDs" \
      env PATH="${prof_bin}:${PATH}" "${BUNDLE_SCRIPT}" \
      --output "${TEST_TMP_DIR}/Rejected.app" \
      --embed-widget-extension \
      --host-provision-profile "${host_prof}" \
      --widget-provision-profile "${other_team_wprof}"
    assert_fails "bundle_app main rejects expired host profile" \
      env PATH="${prof_bin}:${PATH}" "${BUNDLE_SCRIPT}" \
      --output "${TEST_TMP_DIR}/Rejected.app" \
      --embed-widget-extension \
      --team-id "ABC123DEF4" \
      --host-provision-profile "${expired_prof}" \
      --widget-provision-profile "${widget_prof}"

    PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${host_prof}" "com.purept.app" \
      "ABC123DEF4" "${host_rendered}"
    PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${widget_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"
    PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${dev_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"
    PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile_pair "$2" "$3" "" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${host_prof}" "${widget_prof}" \
      "${host_rendered}" "${widget_rendered}"
    assert_fails "validate_provision_profile_pair rejects mismatched teams" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile_pair "$2" "$3" "" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${host_prof}" "${other_team_wprof}" \
      "${host_rendered}" "${widget_rendered}"
    assert_fails "validate_provision_profile rejects corrupt profile" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${corrupt_prof}" "com.purept.app" \
      "ABC123DEF4" "${host_rendered}"
    assert_fails "validate_provision_profile rejects expired profile" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${expired_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"
    assert_fails "validate_provision_profile fails in if-conditional" \
      env PATH="${prof_bin}:${PATH}" bash -c '
        source "$1"
        if validate_provision_profile "$2" "$3" "$4" "$5"; then
          exit 0
        fi
        exit 1
      ' _ "${BUNDLE_SCRIPT}" "${expired_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"
    assert_fails "validate_provision_profile_pair fails in if-conditional" \
      env PATH="${prof_bin}:${PATH}" bash -c '
        source "$1"
        if validate_provision_profile_pair "$2" "$3" "ABC123DEF4" "$4" "$5"
        then
          exit 0
        fi
        exit 1
      ' _ "${BUNDLE_SCRIPT}" "${expired_prof}" "${widget_prof}" \
      "${host_rendered}" "${widget_rendered}"
    assert_fails "validate_provision_profile rejects missing ExpirationDate" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${no_exp_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"
    assert_fails "validate_provision_profile rejects wrong TeamIdentifier" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${bad_team_prof}" "com.purept.app" \
      "ABC123DEF4" "${host_rendered}"
    assert_fails "validate_provision_profile rejects wrong app-id" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${bad_id_prof}" "com.purept.app" \
      "ABC123DEF4" "${host_rendered}"
    assert_fails "validate_provision_profile rejects missing App Group" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${bad_grp_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"

    assert_fails "reject wildcard from another team" \
      env PATH="${prof_bin}:${PATH}" bash -c \
      'source "$1"; validate_provision_profile "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${foreign_prof}" "com.purept.app.widget" \
      "ABC123DEF4" "${widget_rendered}"

    local opt_status=0
    env PUREPT_WIDGET_SWIFT_OPT="-Ounchecked" "${BUNDLE_SCRIPT}" \
      --output "${TEST_TMP_DIR}/Rejected.app" \
      >"${TEST_TMP_DIR}/option.log" 2>&1 || opt_status=$?
    assert_eq "2" "${opt_status}" "reject invalid PUREPT_WIDGET_SWIFT_OPT"
    assert_contains "${TEST_TMP_DIR}/option.log" \
      "Invalid PUREPT_WIDGET_SWIFT_OPT" "invalid widget opt diagnostic"
    local signed_opt_status=0
    env PUREPT_WIDGET_SWIFT_OPT="-Onone" "${BUNDLE_SCRIPT}" \
      --sign-identity "Developer ID Application: Test (ABC123DEF4)" \
      --output "${TEST_TMP_DIR}/Rejected.app" \
      >"${TEST_TMP_DIR}/option.log" 2>&1 || signed_opt_status=$?
    assert_eq "2" "${signed_opt_status}" \
      "reject PUREPT_WIDGET_SWIFT_OPT=-Onone with --sign-identity"
    assert_contains "${TEST_TMP_DIR}/option.log" \
      "disallowed with --sign-identity" "signed -Onone diagnostic"

    local widget_app="${TEST_TMP_DIR}/PurePTWithWidget.app"
    local main_host_prof="${widget_app}/Contents/embedded.provisionprofile"
    local main_widget_prof="${widget_app}/Contents/PlugIns/"
    main_widget_prof+="PurePTWidgetExtension.appex/Contents/"
    main_widget_prof+="embedded.provisionprofile"
    mkdir -p "$(dirname "${main_widget_prof}")"
    cp "${host_prof}" "${main_host_prof}"
    cp "${widget_prof}" "${main_widget_prof}"
    PATH="${prof_bin}:${PATH}" PUREPT_WIDGET_SWIFT_OPT="-Onone" \
      "${BUNDLE_SCRIPT}" \
      --output "${widget_app}" \
      --team-id "ABC123DEF4" \
      --embed-widget-extension \
      --host-provision-profile "${main_host_prof}" \
      --widget-provision-profile "${main_widget_prof}"
    cmp "${host_prof}" "${main_host_prof}"
    cmp "${widget_prof}" "${main_widget_prof}"

    assert_widget_error() {
      local expected="$1"
      shift
      local log="${TEST_TMP_DIR}/widget-error.log"
      if PATH="${prof_bin}:${PATH}" "$@" >"${log}" 2>&1; then
        err "FAIL: expected widget validation error: ${expected}"
        return 1
      fi
      assert_contains "${log}" "${expected}" "widget validation"
    }

    PATH="${prof_bin}:${PATH}" "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension "${widget_app}"
    assert_widget_error "Cannot combine" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension --forbid-widget-extension "${widget_app}"
    assert_widget_error "Cannot combine" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-provisioning --forbid-widget-extension "${widget_app}"
    assert_widget_error "must not be present" \
      "${SMOKE_SCRIPT}" --skip-launch --forbid-widget-extension "${widget_app}"
    assert_widget_error "requires non-ad-hoc signing" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-provisioning "${widget_app}"

    local no_widget_app="${TEST_TMP_DIR}/PurePT.app"
    if [[ -d "${no_widget_app}" ]]; then
      "${SMOKE_SCRIPT}" --skip-launch \
        --forbid-widget-extension "${no_widget_app}"
      assert_fails "smoke_test --require-widget-extension rejects bare app" \
        "${SMOKE_SCRIPT}" --skip-launch \
        --require-widget-extension "${no_widget_app}"
    fi

    local built_appex="${widget_app}/Contents/PlugIns/"
    built_appex+="PurePTWidgetExtension.appex"
    if [[ ! -x "${built_appex}/Contents/MacOS/PurePTWidgetExtension" ]]; then
      err "FAIL: missing compiled PurePTWidgetExtension binary"
      return 1
    fi
    local host_group
    host_group="$(
      /usr/libexec/PlistBuddy -c "Print :PurePTAppGroupIdentifier" \
        "${widget_app}/Contents/Info.plist"
    )"
    assert_eq "ABC123DEF4.group.com.purept.shared" "${host_group}" \
      "host Info.plist PurePTAppGroupIdentifier"
    local widget_group
    widget_group="$(
      /usr/libexec/PlistBuddy -c "Print :PurePTAppGroupIdentifier" \
        "${built_appex}/Contents/Info.plist"
    )"
    assert_eq "ABC123DEF4.group.com.purept.shared" "${widget_group}" \
      "widget Info.plist PurePTAppGroupIdentifier"
    local widget_exec_plist
    widget_exec_plist="$(
      /usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" \
        "${built_appex}/Contents/Info.plist"
    )"
    assert_eq "PurePTWidgetExtension" "${widget_exec_plist}" \
      "widget Info.plist CFBundleExecutable"
    local host_platform
    host_platform="$(
      /usr/libexec/PlistBuddy -c "Print :CFBundleSupportedPlatforms:0" \
        "${widget_app}/Contents/Info.plist"
    )"
    assert_eq "MacOSX" "${host_platform}" \
      "host Info.plist CFBundleSupportedPlatforms"
    local host_dt_platform
    host_dt_platform="$(
      /usr/libexec/PlistBuddy -c "Print :DTPlatformName" \
        "${widget_app}/Contents/Info.plist"
    )"
    assert_eq "macosx" "${host_dt_platform}" \
      "host Info.plist DTPlatformName"
    local widget_platform
    widget_platform="$(
      /usr/libexec/PlistBuddy -c "Print :CFBundleSupportedPlatforms:0" \
        "${built_appex}/Contents/Info.plist"
    )"
    assert_eq "MacOSX" "${widget_platform}" \
      "widget Info.plist CFBundleSupportedPlatforms"
    local widget_dt_platform
    widget_dt_platform="$(
      /usr/libexec/PlistBuddy -c "Print :DTPlatformName" \
        "${built_appex}/Contents/Info.plist"
    )"
    assert_eq "macosx" "${widget_dt_platform}" \
      "widget Info.plist DTPlatformName"
    local bad_entry_app="${TEST_TMP_DIR}/WidgetBadEntry.app"
    ditto "${widget_app}" "${bad_entry_app}"
    local be_appex="${bad_entry_app}/Contents/PlugIns/"
    be_appex+="PurePTWidgetExtension.appex"
    cp "${widget_app}/Contents/MacOS/PurePT" \
      "${be_appex}/Contents/MacOS/PurePTWidgetExtension"
    chmod 755 "${be_appex}/Contents/MacOS/PurePTWidgetExtension"
    codesign --force --entitlements "${widget_rendered}" --sign - \
      "${be_appex}"
    codesign --force --entitlements "${host_rendered}" --sign - \
      "${bad_entry_app}"
    assert_widget_error "_NSExtensionMain" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension "${bad_entry_app}"
    local es_lproj_dir="${built_appex}/Contents/Resources/es.lproj"
    if [[ ! -s "${es_lproj_dir}/Localizable.strings" ]]; then
      err "FAIL: widget appex missing es.lproj localization"
      return 1
    fi

    local broken_l10n="${TEST_TMP_DIR}/WidgetBadL10n.app"
    ditto "${widget_app}" "${broken_l10n}"
    local broken_strings="${broken_l10n}/Contents/PlugIns/"
    broken_strings+="PurePTWidgetExtension.appex/Contents/Resources/"
    broken_strings+="es.lproj/Localizable.strings"
    rm -f "${broken_strings}"
    assert_widget_error "Missing or empty widget localization file" \
      bash -c 'source "$1"; validate_widget_extension "$2" 1 0 0' \
      _ "${SMOKE_SCRIPT}" "${broken_l10n}"

    local broken_grp_plist="${TEST_TMP_DIR}/WidgetBadGroupPlist.app"
    ditto "${widget_app}" "${broken_grp_plist}"
    local b_appex="${broken_grp_plist}/Contents/PlugIns/"
    b_appex+="PurePTWidgetExtension.appex"
    /usr/libexec/PlistBuddy \
      -c "Set :PurePTAppGroupIdentifier OTHER.group.com.purept.shared" \
      "${b_appex}/Contents/Info.plist"
    assert_widget_error "PurePTAppGroupIdentifier mismatch" \
      bash -c 'source "$1"; validate_widget_extension "$2" 1 0 0' \
      _ "${SMOKE_SCRIPT}" "${broken_grp_plist}"

    /usr/libexec/PlistBuddy \
      -c 'Set :PurePTAppGroupIdentifier $(TeamIdentifierPrefix)group.x' \
      "${b_appex}/Contents/Info.plist"
    assert_widget_error \
      "Widget Info.plist missing valid PurePTAppGroupIdentifier" \
      bash -c 'source "$1"; validate_widget_extension "$2" 1 0 0' \
      _ "${SMOKE_SCRIPT}" "${broken_grp_plist}"

    local unsandboxed_app="${TEST_TMP_DIR}/WidgetUnsandboxed.app"
    ditto "${widget_app}" "${unsandboxed_app}"
    local u_appex="${unsandboxed_app}/Contents/PlugIns/"
    u_appex+="PurePTWidgetExtension.appex"
    codesign --force --entitlements "${host_rendered}" --sign - "${u_appex}"
    codesign --force --entitlements "${host_rendered}" --sign - \
      "${unsandboxed_app}"
    assert_widget_error "com.apple.security.app-sandbox = true" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension "${unsandboxed_app}"

    local mismatch_ent="${TEST_TMP_DIR}/mismatch-widget.entitlements"
    bash -c 'source "$1"; render_entitlements_plist "$2" "$3" "$4" "$5"' \
      _ "${BUNDLE_SCRIPT}" "${widget_tmpl}" "${mismatch_ent}" \
      "ZZZ999YYY8" "ZZZ999YYY8.group.com.purept.shared"
    local mismatch_app="${TEST_TMP_DIR}/WidgetMismatchEnt.app"
    ditto "${widget_app}" "${mismatch_app}"
    local m_appex="${mismatch_app}/Contents/PlugIns/"
    m_appex+="PurePTWidgetExtension.appex"
    codesign --force --entitlements "${mismatch_ent}" --sign - "${m_appex}"
    codesign --force --entitlements "${host_rendered}" --sign - \
      "${mismatch_app}"
    assert_widget_error "App Group entitlements mismatch" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension "${mismatch_app}"

    # Identical sets in different orders can select different containers.
    local ordered_app="${TEST_TMP_DIR}/WidgetGroupOrder.app"
    local ordered_appex="${ordered_app}/Contents/PlugIns/"
    ordered_appex+="PurePTWidgetExtension.appex"
    ditto "${widget_app}" "${ordered_app}"
    rm -f "${ordered_app}/Contents/embedded.provisionprofile" \
      "${ordered_appex}/Contents/embedded.provisionprofile"
    local ordered_host="${TEST_TMP_DIR}/ordered-host.entitlements"
    local ordered_widget="${TEST_TMP_DIR}/ordered-widget.entitlements"
    cp "${host_rendered}" "${ordered_host}"
    cp "${widget_rendered}" "${ordered_widget}"
    local groups_key=":com.apple.security.application-groups"
    local beta="ABC123DEF4.beta.group.com.purept.shared"
    /usr/libexec/PlistBuddy -c "Add ${groups_key}:1 string ${beta}" \
      "${ordered_host}"
    /usr/libexec/PlistBuddy -c "Add ${groups_key}:0 string ${beta}" \
      "${ordered_widget}"
    codesign --force --entitlements "${ordered_widget}" --sign - \
      "${ordered_appex}"
    codesign --force --entitlements "${ordered_host}" --sign - "${ordered_app}"
    assert_widget_error "Different snapshot App Groups" \
      "${SMOKE_SCRIPT}" --skip-launch \
      --require-widget-extension "${ordered_app}"
    /usr/libexec/PlistBuddy -c "Delete ${groups_key}:0" \
      -c "Add ${groups_key}:1 string ${beta}" "${ordered_widget}"
    codesign --force --entitlements "${ordered_widget}" --sign - \
      "${ordered_appex}"
    codesign --force --entitlements "${ordered_host}" --sign - "${ordered_app}"
    "${SMOKE_SCRIPT}" --skip-launch --require-widget-extension "${ordered_app}"

    local prov_app="${TEST_TMP_DIR}/WidgetProvisioned.app"
    ditto "${widget_app}" "${prov_app}"
    local p_appex="${prov_app}/Contents/PlugIns/PurePTWidgetExtension.appex"
    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${host_prof}" "${prov_app}/Contents"
    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${widget_prof}" "${p_appex}/Contents"
    local prof_mode
    prof_mode="$(
      stat -f '%Lp' "${prov_app}/Contents/embedded.provisionprofile"
    )"
    assert_eq "644" "${prof_mode}" "embedded.provisionprofile permissions"

    local prov_cs_bin="${TEST_TMP_DIR}/stub-prov-codesign"
    mkdir -p "${prov_cs_bin}"
    cat <<EOF >"${prov_cs_bin}/codesign"
#!/usr/bin/env bash
if [[ "\$1" == "-d" && "\$2" == --extract-certificates=* ]]; then
  prefix="\${2#*=}"
  if [[ "\$3" == *.appex ]]; then
    printf '%s' "\${STUB_WIDGET_CERT:-leaf}" >"\${prefix}0"
  else
    printf '%s' "\${STUB_HOST_CERT:-leaf}" >"\${prefix}0"
  fi
  exit 0
fi
if [[ "\$1" == "-dv" ]]; then
  echo "Signature=Developer ID Application"
  if [[ "\$2" == *.appex ]]; then
    echo "TeamIdentifier=\${STUB_WIDGET_TEAM_ID:-\${STUB_TEAM_ID:-ABC123DEF4}}"
  else
    echo "TeamIdentifier=\${STUB_TEAM_ID:-ABC123DEF4}"
  fi
  exit 0
fi
if [[ "\$1" == "-d" && "\$2" == "--entitlements" ]]; then
  target="\${@: -1}"
  if [[ "\${target}" == *.appex ]]; then
    cat "${widget_rendered}"
  else
    cat "${host_rendered}"
  fi
  exit 0
fi
exec /usr/bin/codesign "\$@"
EOF
    chmod 755 "${prov_cs_bin}/codesign"

    PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"
    local signer
    for signer in STUB_HOST_CERT STUB_WIDGET_CERT; do
      assert_fails "reject unauthorized signer (${signer})" \
        env "${signer}=rotated" PATH="${prof_bin}:${prov_cs_bin}:${PATH}" \
        bash -c 'source "$1"; validate_widget_extension "$2" 1 0 1' \
        _ "${SMOKE_SCRIPT}" "${prov_app}"
    done
    assert_fails "smoke_test rejects missing team prefix on signed App Group" \
      env STUB_TEAM_ID="ZZZ999YYY8" \
      PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"
    assert_fails "smoke_test rejects host/widget signing TeamID mismatch" \
      env STUB_WIDGET_TEAM_ID="ZZZ999YYY8" \
      PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    rm -f "${prov_app}/Contents/embedded.provisionprofile"
    assert_fails "smoke_test rejects missing host provisioning profile" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${host_prof}" "${prov_app}/Contents"
    rm -f "${p_appex}/Contents/embedded.provisionprofile"
    assert_fails "smoke_test rejects missing widget provisioning profile" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${foreign_prof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects foreign team wildcard" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${bad_grp_prof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects widget profile omitting App Group" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${other_team_wprof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects host/widget profile TeamID mismatch" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${expired_prof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects expired widget provisioning profile" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${dev_prof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects dev profile under require_provisioning" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${ambiguous_prof}" "${p_appex}/Contents"
    assert_fails "smoke_test rejects profile without ProvisionsAllDevices" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c \
      'source "$1"; validate_widget_extension "$2" 1 0 1' \
      _ "${SMOKE_SCRIPT}" "${prov_app}"

    bash -c 'source "$1"; embed_provision_profile "$2" "$3"' \
      _ "${BUNDLE_SCRIPT}" "${expired_prof}" "${p_appex}/Contents"
    assert_fails "validate_widget_extension fails in if-conditional" \
      env PATH="${prof_bin}:${prov_cs_bin}:${PATH}" bash -c '
        source "$1"
        if validate_widget_extension "$2" 1 0 1; then
          exit 0
        fi
        exit 1
      ' _ "${SMOKE_SCRIPT}" "${prov_app}"
    local expired_dir="${TEST_TMP_DIR}/expired"
    mkdir -p "${expired_dir}"
    cp "${widget_rendered}" "${expired_dir}/widget.entitlements"
    assert_widget_error "Provisioning profile expired" bash -c '
      source "$1"
      if validate_profile_matches_signed_target \
        "$2" "com.purept.app.widget" "ABC123DEF4" "$3" "widget" 1 "$4"
      then
        exit 0
      fi
      exit 1
    ' _ "${SMOKE_SCRIPT}" "${expired_prof}" \
      "${expired_dir}/widget.entitlements" "${p_appex}"
  fi
}

test_qbittorrent_daemon_discovery_and_installer() {
  echo "==> Testing qBittorrent discovery and installer safeguards..."
  local fake_home="${TEST_TMP_DIR}/qbt-home"
  local user_qbt="${fake_home}/Applications/qbittorrent.app"
  user_qbt+="/Contents/MacOS/qbittorrent"
  local custom_qbt="${TEST_TMP_DIR}/custom-qbt"
  mkdir -p "$(dirname "${user_qbt}")"
  cp /usr/bin/true "${user_qbt}"
  cp /usr/bin/true "${custom_qbt}"
  chmod 755 "${user_qbt}" "${custom_qbt}"

  local found_override
  found_override="$(
    PUREPT_QBITTORRENT_DAEMON="${custom_qbt}" HOME="${fake_home}" \
      bash -c 'source "$1"; find_qbittorrent_daemon' _ "${RUN_TESTS_SCRIPT}"
  )"
  assert_eq "${custom_qbt}" "${found_override}" \
    "PUREPT_QBITTORRENT_DAEMON override"

  if [[ ! -x "/opt/homebrew/bin/qbittorrent-nox" ]] \
    && [[ ! -x "/usr/local/bin/qbittorrent-nox" ]] \
    && [[ ! -x "/opt/local/bin/qbittorrent-nox" ]] \
    && [[ ! -x "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent" ]] \
    && [[ ! -x "/Applications/qBittorrent.app/Contents/MacOS/qbittorrent" ]]
  then
    local found_user_app
    found_user_app="$(
      PUREPT_QBITTORRENT_DAEMON="" HOME="${fake_home}" PATH="/usr/bin:/bin" \
        bash -c 'source "$1"; find_qbittorrent_daemon' _ "${RUN_TESTS_SCRIPT}"
    )"
    assert_eq "${user_qbt}" "${found_user_app}" \
      "auto-detect ~/Applications/qbittorrent.app"
  fi

  local help_out="${TEST_TMP_DIR}/install-qbt-help.txt"
  "${INSTALL_QBT_SCRIPT}" --help >"${help_out}"
  assert_contains "${help_out}" "--cache-dmg" \
    "install_qbittorrent.sh help documents --cache-dmg"

  local err_out="${TEST_TMP_DIR}/install-qbt-err.txt"
  if "${INSTALL_QBT_SCRIPT}" --version 9.9.9 >"${err_out}" 2>&1; then
    err "FAIL: install_qbittorrent.sh accepted --version without --sha256"
    return 1
  fi
  assert_contains "${err_out}" "--sha256 is required" \
    "install_qbittorrent.sh requires --sha256 for custom --version"
}

test_qbittorrent_replacement() {
  local root="${TEST_TMP_DIR}/qbt replacement"
  local app="${root}/qbittorrent.app"
  local cache="${root}/cache.dmg"
  local stubs="${root}/bin"
  mkdir -p "${stubs}" "${app}"
  echo previous >"${app}/marker"
  echo cached >"${cache}"

  cat >"${stubs}/curl" <<'EOF'
#!/bin/bash
exit 1
EOF
  cat >"${stubs}/hdiutil" <<'EOF'
#!/bin/bash
set -eu
[[ "$1" == attach ]] || exit 0
bin="${6}/qbittorrent.app/Contents/MacOS"
mkdir -p "${bin}"
if [[ "${QBT_STUB_MODE}" != invalid ]]; then
  cp /usr/bin/true "${bin}/qbittorrent"
fi
EOF
  cat >"${stubs}/mv" <<'EOF'
#!/bin/bash
if [[ "${QBT_STUB_MODE}" == fail && "$1" == */new.app ]]; then
  exit 1
fi
exec /bin/mv "$@"
EOF
  cat >"${stubs}/rm" <<'EOF'
#!/bin/bash
if [[ "${QBT_STUB_MODE}" == retain && "$2" == */previous.app ]]; then
  exit 1
fi
exec /bin/rm "$@"
EOF
  chmod +x "${stubs}/"*
  local -a install=(
    "${INSTALL_QBT_SCRIPT}" --dest-dir "${root}" --cache-dmg "${cache}"
  )
  local PATH="${stubs}:${PATH}"
  assert_fails "failed DMG download" "${install[@]}"
  assert_contains "${cache}" cached "previous cache survives download failure"

  local sha
  sha="$(shasum -a 256 "${cache}" | awk '{print $1}')"
  install+=(--sha256 "${sha}")
  local mode
  for mode in invalid fail; do
    assert_fails "reject ${mode} replacement" \
      env QBT_STUB_MODE="${mode}" "${install[@]}"
    assert_contains "${app}/marker" previous "preserve app on ${mode}"
  done

  local installed
  installed="$(QBT_STUB_MODE=ok "${install[@]}")"
  local expected
  expected="$(cd "${app}" && pwd -P)/Contents/MacOS/qbittorrent"
  assert_eq "${expected}" "${installed}" "new binary"
  [[ -x "${installed}" && ! -e "${app}/marker" ]]

  local warning="${root}/warning"
  installed="$(
    cd "${root}"
    QBT_STUB_MODE=retain "${INSTALL_QBT_SCRIPT}" --dest-dir . \
      --cache-dmg "${cache}" --sha256 "${sha}" 2>"${warning}"
  )"
  assert_eq "${expected}" "${installed}" "absolute path after replacement"
  assert_contains "${warning}" "previous.app" "report retained backup"
  [[ -x "${installed}" ]]
}

test_helper_build_failures() {
  echo "==> Checking that failed helper builds cannot reuse stale binaries..."
  local fixture="${TEST_TMP_DIR}/helper-failures"
  mkdir -p "${fixture}/Scripts"
  cp "${BUNDLE_SCRIPT}" "${fixture}/Scripts/"
  local failure
  for failure in none plist arm64 x86_64 lipo; do
    if bash -c '
      source "$1/Scripts/bundle_app.sh"
      failure="$2"
      mkdir -p "$BUILD_DIR/helpers"
      cp /usr/bin/true "$BUILD_DIR/helpers/purept"
      ensure_compatible_sdk() { :; }
      plutil() { [[ "$failure" != plist ]] && command plutil "$@"; }
      compile_swiftc_helper_arch() {
        [[ "$failure" != "$3" ]] || return 1
        cp /usr/bin/true "$5"
      }
      lipo() { [[ "$failure" != lipo ]] && cp /usr/bin/true "$5"; }
      arch=universal
      if [[ "$failure" == arm64 ]]; then arch=arm64; fi
      version="2.1.0-rc$(printf "%0250d" 1)"
      result="$(resolve_or_build_helper_binary purept purept-cli PurePTCLI \
        "$1" "$arch" "$BUILD_DIR/PurePT" "$version" 42 com.purept.app.cli)"
    ' _ "${fixture}" "${failure}"; then
      if [[ "${failure}" != none ]]; then
        err "FAIL: helper build ignored failed ${failure}"
        return 1
      fi
    elif [[ "${failure}" == none ]]; then
      err "FAIL: helper build failed without a simulated error"
      return 1
    fi
  done
}

test_version_alignment_and_prereleases() {
  echo "==> Testing helper version alignment, prereleases & SwiftPM path..."
  local ver
  for ver in 2.1.0 2.1.0-rc.1 2.1.0-beta.0 0.0.0-dev \
    9223372036854775807.1.0 1.0.0-9223372036854775808; do
    bash -c "source '${BUNDLE_SCRIPT}'; validate_version '${ver}'"
  done
  for ver in 02.1.0 2.01.0 2.1.00 2.1.0- 2.1.0-alpha..1 2.1.0-rc.01 v2.1.0 \
    9223372036854775808.1.0 1.9223372036854775808.0 1.0.10000000000000000000-rc
  do
    assert_fails "validate_version rejects ${ver}" \
      bash -c "source '${BUNDLE_SCRIPT}'; validate_version '${ver}'"
  done

  local pre_app="${TEST_TMP_DIR}/PurePT-prerelease.app"
  local other_app="${TEST_TMP_DIR}/PurePT-concurrent.app"
  "${BUNDLE_SCRIPT}" --version 2.2.0 --output "${other_app}" &
  local other_pid=$! status=0
  "${BUNDLE_SCRIPT}" \
    --version "2.1.0-rc.1" \
    --build "42" \
    --output "${pre_app}" || status=$?
  wait "${other_pid}" || status=$?
  [[ "${status}" -eq 0 ]] || return "${status}"
  "${SMOKE_SCRIPT}" --skip-launch "${other_app}"
  assert_eq "purept 2.2.0" \
    "$("${other_app}/Contents/Helpers/purept" --version)" \
    "concurrent build keeps its own version"

  local pre_ver pre_build
  pre_ver="$(
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
      "${pre_app}/Contents/Info.plist"
  )"
  pre_build="$(
    /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
      "${pre_app}/Contents/Info.plist"
  )"
  assert_eq "2.1.0-rc.1" "${pre_ver}" "prerelease CFBundleShortVersionString"
  assert_eq "42" "${pre_build}" "prerelease CFBundleVersion"

  "${SMOKE_SCRIPT}" --skip-launch "${pre_app}"

  local standalone_dir="${TEST_TMP_DIR}/standalone-helpers"
  mkdir -p "${standalone_dir}"
  cp "${pre_app}/Contents/Helpers/purept" "${standalone_dir}/purept"
  cp "${pre_app}/Contents/Helpers/purept-mcp" "${standalone_dir}/purept-mcp"
  assert_eq "purept 2.1.0-rc.1" "$("${standalone_dir}/purept" --version)" \
    "standalone copied purept version"
  assert_eq "purept-mcp 2.1.0-rc.1" \
    "$("${standalone_dir}/purept-mcp" --version)" \
    "standalone copied purept-mcp version"

  local mcp_help_file="${TEST_TMP_DIR}/purept-mcp-help.txt"
  "${standalone_dir}/purept-mcp" --help >"${mcp_help_file}"
  assert_contains "${mcp_help_file}" "does NOT authorize" \
    "purept-mcp --help explains separate ACLs"
  assert_contains "${mcp_help_file}" "and provisioning" \
    "purept-mcp --help mentions provisioning requirement"
  if grep -Fq -- 'run `purept status`' "${mcp_help_file}"; then
    err "FAIL: purept-mcp --help tells users to run purept status"
    return 1
  fi

  local iso_suite="com.purept.tests.pkg.$$.${RANDOM}"
  local verify_rc=0
  python3 - "${PROJECT_DIR}" "${mcp_help_file}" "${standalone_dir}" \
    "${iso_suite}" <<'PY' || verify_rc="$?"
import json
import os
import re
import socket
import subprocess
import sys
import uuid
from pathlib import Path

repo_root, help_path, helper_dir, iso_suite = sys.argv[1:5]
help_text = Path(help_path).read_text(encoding="utf-8")
m = re.search(r"printf '%s\\n' '([^']+)'", help_text)
if not m:
    raise SystemExit("Missing printf JSON-RPC recovery request in --help")
auth_req = m.group(1)
parsed_req = json.loads(auth_req)
if (
    parsed_req.get("jsonrpc") != "2.0"
    or parsed_req.get("method") != "tools/call"
    or parsed_req.get("params", {}).get("name") != "purept_list_torrents"
    or parsed_req.get("params", {}).get("arguments") != {"limit": 1}
):
    raise SystemExit(f"Unexpected recovery request payload: {parsed_req!r}")

snippet = f"printf '%s\\n' '{auth_req}'"
for readme_name in ("README.md", "README.zh-CN.md"):
    readme_text = (Path(repo_root) / readme_name).read_text(encoding="utf-8")
    if snippet not in readme_text:
        raise SystemExit(f"{readme_name} recovery snippet diverges from --help")

env = dict(os.environ)
env["PUREPT_DEFAULTS_SUITE"] = iso_suite
mcp_bin = str(Path(helper_dir) / "purept-mcp")
cli_bin = str(Path(helper_dir) / "purept")

def run_mcp(line):
    proc = subprocess.run(
        [mcp_bin],
        input=line + "\n",
        capture_output=True,
        text=True,
        env=env,
        timeout=15,
    )
    if proc.returncode != 0:
        raise SystemExit(f"purept-mcp exited {proc.returncode}: {proc.stderr}")
    lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
    if len(lines) != 1:
        raise SystemExit(f"Expected 1 JSON-RPC line, got {len(lines)}")
    return json.loads(lines[0])

# 1. Run purept servers --json while iso_suite is empty (no Keychain/network)
srv_proc = subprocess.run(
    [cli_bin, "servers", "--json"],
    capture_output=True,
    text=True,
    env=env,
    timeout=15,
)
if srv_proc.returncode != 0:
    raise SystemExit(f"purept servers --json failed: {srv_proc.stderr}")
servers = json.loads(srv_proc.stdout)
if not isinstance(servers, list) or len(servers) != 1:
    raise SystemExit(f"Expected 1 default server, got {servers!r}")
if servers[0].get("id") != "00000000-0000-0000-0000-000000000001":
    raise SystemExit(f"Unexpected default server: {servers[0]!r}")

# 2. Verify tools/list returns exact 7 tools & server argument contract
list_resp = run_mcp('{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
if "error" in list_resp:
    raise SystemExit(f"tools/list failed: {list_resp!r}")
tools = list_resp["result"]["tools"]
expected_tools = {
    "purept_list_servers",
    "purept_list_torrents",
    "purept_diagnose_errors",
    "purept_find_reclaimable_seeds",
    "purept_reannounce",
    "purept_toggle_turtle_mode",
    "purept_pause_torrents",
}
actual_tools = {t["name"]: t for t in tools}
if set(actual_tools) != expected_tools:
    raise SystemExit(f"Tool catalog mismatch: {sorted(actual_tools)}")
servers_schema = actual_tools["purept_list_servers"]["inputSchema"]
if servers_schema.get("properties") != {} or servers_schema.get(
    "additionalProperties"
) is not False:
    raise SystemExit(f"Unexpected purept_list_servers schema: {servers_schema}")
for name in expected_tools - {"purept_list_servers"}:
    schema = actual_tools[name]["inputSchema"]
    props = schema.get("properties", {})
    req = set(schema.get("required", []))
    if "server" not in props or "server" in req:
        raise SystemExit(f"Tool {name} must accept optional 'server'")

# 3. Seed iso_suite with random UUID & unused loopback port to isolate
#    both Keychain lookup and network before executing auth_req
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
    sock.bind(("127.0.0.1", 0))
    unused_port = sock.getsockname()[1]

iso_profile_id = str(uuid.uuid4()).upper()
seeded_profiles = json.dumps(
    [
        {
            "id": iso_profile_id,
            "name": "Isolated Packaging Test",
            "host": "127.0.0.1",
            "port": unused_port,
            "rpcPath": "/transmission/rpc",
            "useHTTPS": False,
            "username": "",
            "downloadDirPresets": [],
            "remotePathMappings": [],
            "fleetMonitoringEnabled": False,
            "engine": "transmission",
        }
    ]
).encode("utf-8")
seed_proc = subprocess.run(
    [
        "defaults",
        "write",
        iso_suite,
        "PurePT.serverProfiles",
        "-data",
        seeded_profiles.hex(),
    ],
    capture_output=True,
    text=True,
    timeout=10,
)
if seed_proc.returncode != 0:
    raise SystemExit(f"Failed to seed isolated suite: {seed_proc.stderr}")

# Confirm purept reads the seeded isolated profile
seeded_srv = subprocess.run(
    [cli_bin, "servers", "--json"],
    capture_output=True,
    text=True,
    env=env,
    timeout=15,
)
if seeded_srv.returncode != 0:
    raise SystemExit(f"Seeded servers --json failed: {seeded_srv.stderr}")
seeded_list = json.loads(seeded_srv.stdout)
if len(seeded_list) != 1 or seeded_list[0].get("id") != iso_profile_id:
    raise SystemExit(f"Seeded profile not loaded: {seeded_list!r}")

# 4. Execute exact recovery JSON-RPC request against staged purept-mcp
auth_resp = run_mcp(auth_req)
if auth_resp.get("jsonrpc") != "2.0" or auth_resp.get("id") != 1:
    raise SystemExit(f"Bad JSON-RPC envelope: {auth_resp!r}")
if "error" in auth_resp or not isinstance(auth_resp.get("result"), dict):
    raise SystemExit(f"Recovery request returned RPC error: {auth_resp!r}")
content = auth_resp["result"].get("content") or []
text = content[0].get("text", "") if content else ""
for bad in (
    "Unknown or disallowed",
    "Unexpected argument",
    "Invalid params",
    "Keychain error",
):
    if bad in text:
        raise SystemExit(f"Recovery request rejected: {text!r}")
PY
  defaults delete "${iso_suite}" >/dev/null 2>&1 || true
  rm -f "${HOME}/Library/Preferences/${iso_suite}.plist"
  if [[ "${verify_rc}" -ne 0 ]]; then
    err "FAIL: staged helper example verification failed (rc=${verify_rc})"
    return 1
  fi

  local servers_flag_rc=0
  PUREPT_DEFAULTS_SUITE="${iso_suite}" \
    "${standalone_dir}/purept" servers --server Local >/dev/null 2>&1 \
    || servers_flag_rc="$?"
  defaults delete "${iso_suite}" >/dev/null 2>&1 || true
  rm -f "${HOME}/Library/Preferences/${iso_suite}.plist"
  assert_eq "2" "${servers_flag_rc}" \
    "staged purept servers rejects --server with exit 2"

  local mismatch_err="${TEST_TMP_DIR}/mismatch.err"
  local bad_plist_app="${TEST_TMP_DIR}/MismatchPlist.app"
  ditto "${pre_app}" "${bad_plist_app}"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 9.9.9" \
    "${bad_plist_app}/Contents/Info.plist"
  if bash -c "
    source '${SMOKE_SCRIPT}'
    validate_helper_binaries '${bad_plist_app}'
  " >/dev/null 2>"${mismatch_err}"; then
    err "FAIL: validate_helper_binaries accepted Info.plist version mismatch"
    return 1
  fi
  assert_contains "${mismatch_err}" "purept --version mismatch" \
    "Info.plist mismatch diagnostic"

  local bad_cli_app="${TEST_TMP_DIR}/MismatchCLI.app"
  ditto "${pre_app}" "${bad_cli_app}"
  cat <<'EOF' >"${bad_cli_app}/Contents/Helpers/purept"
#!/usr/bin/env bash
echo "purept 0.0.1"
EOF
  chmod 755 "${bad_cli_app}/Contents/Helpers/purept"
  if bash -c "
    source '${SMOKE_SCRIPT}'
    validate_helper_binaries '${bad_cli_app}'
  " >/dev/null 2>"${mismatch_err}"; then
    err "FAIL: validate_helper_binaries accepted purept --version mismatch"
    return 1
  fi
  assert_contains "${mismatch_err}" "purept --version mismatch" \
    "purept --version mismatch diagnostic"

  local bad_mcp_app="${TEST_TMP_DIR}/MismatchMCP.app"
  ditto "${pre_app}" "${bad_mcp_app}"
  local bad_mcp_json='{"jsonrpc":"2.0","id":1,"result":{"serverInfo":'
  bad_mcp_json+='{"name":"purept-mcp","version":"0.0.1"}}}'
  cat <<EOF >"${bad_mcp_app}/Contents/Helpers/purept-mcp"
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then
  echo "purept-mcp 2.1.0-rc.1"
  exit 0
fi
printf '%s\n' '${bad_mcp_json}'
EOF
  chmod 755 "${bad_mcp_app}/Contents/Helpers/purept-mcp"
  if bash -c "
    source '${SMOKE_SCRIPT}'
    validate_helper_binaries '${bad_mcp_app}'
  " >/dev/null 2>"${mismatch_err}"; then
    err "FAIL: validate_helper_binaries accepted MCP initialize mismatch"
    return 1
  fi
  assert_contains "${mismatch_err}" "serverInfo mismatch" \
    "MCP initialize serverInfo mismatch diagnostic"

  # Sourced functions bypass main's lock. Keep linker inputs and build logs
  # separate from any real package being built in this checkout.
  local spm_project="${TEST_TMP_DIR}/spm-project"
  mkdir -p "${spm_project}/Scripts"
  spm_project="$(cd "${spm_project}" && pwd)"
  local spm_script="${spm_project}/Scripts/bundle_app.sh"
  cp "${BUNDLE_SCRIPT}" "${spm_script}"
  local spm_stub_dir="${TEST_TMP_DIR}/spm-stub-bin"
  local spm_out_dir="${TEST_TMP_DIR}/spm-products"
  local spm_log="${TEST_TMP_DIR}/spm-calls.log"
  local spm_helpers="${TEST_TMP_DIR}/spm-dest-helpers"
  mkdir -p "${spm_stub_dir}" "${spm_out_dir}"
  : >"${spm_log}"
  printf 'stale\n' >"${spm_out_dir}/purept-cli"
  printf 'stale\n' >"${spm_out_dir}/purept-mcp"
  chmod 755 "${spm_out_dir}/purept-cli" "${spm_out_dir}/purept-mcp"
  cp /usr/bin/true "${spm_out_dir}/PurePT"
  chmod 755 "${spm_out_dir}/PurePT"

  cat <<EOF >"${spm_stub_dir}/swift"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >>"${spm_log}"
if [[ "\$*" == *"--show-bin-path"* ]]; then
  printf '%s\n' "${spm_out_dir}"
  exit 0
fi
product=""
while [[ "\$#" -gt 0 ]]; do
  case "\$1" in
    --product)
      product="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [[ -n "\${product}" && "\${product}" != "PurePT" ]]; then
  if [[ -e "${spm_out_dir}/\${product}" ]]; then
    echo "stale binary was not removed: \${product}" >&2
    exit 1
  fi
  cp /usr/bin/true "${spm_out_dir}/\${product}"
  chmod 755 "${spm_out_dir}/\${product}"
fi
EOF
  chmod 755 "${spm_stub_dir}/swift"

  local spm_main
  spm_main="$(
    PATH="${spm_stub_dir}:${PATH}" bash -c \
      'source "$1"; build_release_binary universal' _ "${spm_script}"
  )"
  assert_eq "${spm_out_dir}/PurePT" "${spm_main}" "SwiftPM main path"
  assert_contains "${spm_log}" "--product PurePT" \
    "SwiftPM builds PurePT product"

  : >"${spm_log}"
  local spm_call
  spm_call='source "$1"; '
  spm_call+='bundle_helper_binaries "$2" universal "$3" "2.1.0-rc.1" "42"'
  PATH="${spm_stub_dir}:${PATH}" bash -c "${spm_call}" \
    _ "${spm_script}" "${spm_helpers}" "${spm_main}"

  local prod id dest
  local sect_flags="-Xlinker -sectcreate -Xlinker __TEXT"
  sect_flags+=" -Xlinker __info_plist"
  local prod_line="${TEST_TMP_DIR}/spm-product-line.log"
  for entry in \
    "purept:purept-cli:com.purept.app.cli" \
    "purept-mcp:purept-mcp:com.purept.app.mcp"; do
    dest="${entry%%:*}"
    local rest="${entry#*:}"
    prod="${rest%%:*}"
    id="${rest#*:}"
    local plist_dir="${spm_project}/.build/bundle/helpers"
    local expected_plist
    expected_plist="$(find "${plist_dir}" -name "${dest}-Info.plist.*")"
    [[ -n "${expected_plist}" && -f "${expected_plist}" ]]
    grep -F -- "--product ${prod} " "${spm_log}" >"${prod_line}"
    assert_eq "1" "$(wc -l <"${prod_line}" | tr -d ' ')" \
      "single SwiftPM invocation for ${prod}"
    assert_contains "${prod_line}" "--arch arm64 --arch x86_64" \
      "SwiftPM passes universal arch flags for ${prod}"
    assert_contains "${prod_line}" "${sect_flags} -Xlinker ${expected_plist}" \
      "SwiftPM embeds the generated __TEXT,__info_plist for ${prod}"
    plutil -lint "${expected_plist}" >/dev/null
    assert_eq "${id}" \
      "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
        "${expected_plist}")" \
      "${dest} embedded bundle id"
    assert_eq "2.1.0-rc.1" \
      "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
        "${expected_plist}")" \
      "${dest} embedded short version"
    assert_eq "42" \
      "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \
        "${expected_plist}")" \
      "${dest} embedded build number"
  done
}

test_helper_and_host_entitlement_guardrails() {
  echo "==> Testing smoke_test_app.sh entitlement guardrails..."
  local fixture_bin="${TEST_TMP_DIR}/entitled-helper"
  cp /bin/echo "${fixture_bin}"
  local bad_kc_plist="${TEST_TMP_DIR}/bad-kc.entitlements"
  cat <<'EOF' >"${bad_kc_plist}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>keychain-access-groups</key>
  <array>
    <string>TEAMID1234.com.purept.shared</string>
  </array>
</dict>
</plist>
EOF
  codesign --force --sign - --entitlements "${bad_kc_plist}" \
    "${fixture_bin}" >/dev/null 2>&1

  assert_fails "reject unexpected keychain-access-groups" \
    bash -c 'source "$1"; validate_binary_entitlements "fixture" "$2" 1' \
    _ "${SMOKE_SCRIPT}" "${fixture_bin}"

  assert_fails "report failed entitlement inspection" \
    bash -c 'source "$1"; validate_binary_entitlements "missing" "$2" 1' \
    _ "${SMOKE_SCRIPT}" "${TEST_TMP_DIR}/missing-helper"

  local host="${TEST_TMP_DIR}/ordinary-host"
  mkdir -p "${host}/Contents/Helpers"
  cp /bin/echo "${host}/Contents/Helpers/purept"
  cp /bin/echo "${host}/Contents/Helpers/purept-mcp"
  local group="TEAMID1234.group.com.purept.shared"
  local check_host='
    source "$1"
    codesign() {
      if [[ "$5" == */ordinary-host ]]; then
        cat "$fixture"
      fi
    }
    fixture="$3"
    validate_helper_entitlements "$2"
  '
  local host_ent="${TEST_TMP_DIR}/ordinary-host.entitlements"
  sed 's/keychain-access-groups/com.apple.security.application-groups/;
    s/TEAMID1234.com.purept.shared/TEAMID1234.group.com.purept.shared/' \
    "${bad_kc_plist}" >"${host_ent}"
  assert_fails "reject unconfigured host App Group" \
    bash -c "${check_host}" _ "${SMOKE_SCRIPT}" "${host}" "${host_ent}"
  /usr/libexec/PlistBuddy -c "Add :PurePTAppGroupIdentifier string ${group}" \
    "${host}/Contents/Info.plist"
  bash -c "${check_host}" _ "${SMOKE_SCRIPT}" "${host}" "${host_ent}"
  /usr/libexec/PlistBuddy -c "Set :PurePTAppGroupIdentifier unrelated" \
    "${host}/Contents/Info.plist"
  assert_fails "reject mismatched host App Group" \
    bash -c "${check_host}" _ "${SMOKE_SCRIPT}" "${host}" "${host_ent}"

  local clean_bin="${TEST_TMP_DIR}/clean-helper"
  cp /bin/echo "${clean_bin}"
  codesign --force --sign - "${clean_bin}" >/dev/null 2>&1
  bash -c 'source "$1"; validate_binary_entitlements "clean" "$2" 1' \
    _ "${SMOKE_SCRIPT}" "${clean_bin}"
}

test_ios_rc_promotion_verification() {
  echo "==> Testing iOS RC promotion record verification..."
  local rc_dir="${TEST_TMP_DIR}/ios-rc"
  local sha_a="0123456789abcdef0123456789abcdef01234567"
  local sha_b="fedcba9876543210fedcba9876543210fedcba98"
  local rec_ok="${rc_dir}/ok.json"
  mkdir -p "${rc_dir}"

  write_rc_record() {
    local dest="$1"
    local mutate_py="$2"
    python3 -c '
import json, sys
dest, sha, mut = sys.argv[1:4]
rec = {
    "schema_version": 1,
    "rc_tag": "ios-v1.0.0-rc.1",
    "marketing_version": "1.0.0",
    "build_number": 42,
    "commit_sha": sha,
    "upload": {
        "status": "succeeded",
        "uploaded_at": "2026-12-31T08:00:00Z",
        "workflow_run_id": "123456789",
    },
    "acceptance": {
        "status": "accepted",
        "accepted_at": "2026-12-31T09:00:00Z",
        "accepted_by": "maintainer",
    },
}
if mut:
    exec(mut, {"rec": rec})
with open(dest, "w", encoding="utf-8") as fh:
    json.dump(rec, fh)
' "${dest}" "${sha_a}" "${mutate_py}"
  }

  write_rc_record "${rec_ok}" ""

  # Valid unchanged promotion via --record file.
  local ok_out="${rc_dir}/ok.out"
  "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" \
    --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" \
    --build-number "42" \
    --record "${rec_ok}" >"${ok_out}"
  assert_contains "${ok_out}" "rc_record_verified=true" \
    "valid RC record verified"
  assert_contains "${ok_out}" "build_number=42" \
    "valid RC record build number"

  # Missing file and symlink file.
  assert_fails "missing RC record file" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" \
    --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" \
    --build-number "42" \
    --record "${rc_dir}/missing.json"

  local rec_link="${rc_dir}/link.json"
  ln -s "${rec_ok}" "${rec_link}"
  assert_fails "symlink RC record file rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" \
    --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" \
    --build-number "42" \
    --record "${rec_link}"

  # Malformed JSON, duplicate key, extra key, missing key, wrong schema.
  local rec_bad="${rc_dir}/bad.json"
  printf '{not-json\n' >"${rec_bad}"
  assert_fails "corrupt JSON rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "42" --record "${rec_bad}"

  printf '{"schema_version":1,"schema_version":1}\n' >"${rec_bad}"
  assert_fails "duplicate JSON key rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "42" --record "${rec_bad}"

  # NaN constant rejected.
  printf '{"schema_version":NaN}\n' >"${rec_bad}"
  assert_fails "NaN JSON constant rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "42" --record "${rec_bad}"

  local -a mutations=(
    'rec["extra"] = 1'
    'del rec["acceptance"]'
    'rec["schema_version"] = 2'
    'rec["schema_version"] = True'
    'rec["rc_tag"] = "ios-v1.0.0-rc.2"'
    'rec["marketing_version"] = "1.0.1"'
    'rec["build_number"] = 43'
    'rec["build_number"] = "42"'
    'rec["build_number"] = True'
    'rec["commit_sha"] = "f" * 40'
    'rec["commit_sha"] = rec["commit_sha"].upper()'
    'rec["upload"]["status"] = "failed"'
    'rec["upload"]["status"] = "pending"'
    'rec["upload"]["workflow_run_id"] = "0"'
    'rec["upload"]["workflow_run_id"] = 12345'
    'rec["upload"]["uploaded_at"] = "2026-12-31T08:00:00"'
    'rec["acceptance"]["status"] = "pending"'
    'rec["acceptance"]["status"] = "rejected"'
    'rec["acceptance"]["accepted_at"] = "2026-12-31T07:59:59Z"'
    'rec["acceptance"]["accepted_by"] = "  "'
    'rec["acceptance"]["accepted_by"] = "ok\nline"'
    'rec["acceptance"]["extra"] = True'
  )
  local mut
  for mut in ${mutations[@]+"${mutations[@]}"}; do
    write_rc_record "${rec_bad}" "${mut}"
    assert_fails "reject mutation: ${mut}" \
      "${IOS_RC_VERIFY_SCRIPT}" \
      --rc-tag "ios-v1.0.0-rc.1" \
      --target-tag "ios-v1.0.0" \
      --commit "${sha_a}" \
      --build-number "42" \
      --record "${rec_bad}"
  done

  # Mismatched CLI inputs.
  assert_fails "mismatched build_number rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "9999" --record "${rec_ok}"
  assert_fails "zero build_number rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "0" --record "${rec_ok}"
  assert_fails "negative build_number rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "-5" --record "${rec_ok}"
  assert_fails "mismatched commit rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_b}" --build-number "42" --record "${rec_ok}"
  assert_fails "non-RC rc_tag rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-beta.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "42" --record "${rec_ok}"
  assert_fails "non-stable target_tag rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0-rc.2" \
    --commit "${sha_a}" --build-number "42" --record "${rec_ok}"
  assert_fails "mismatched marketing version target rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.1" \
    --commit "${sha_a}" --build-number "42" --record "${rec_ok}"
  assert_fails "mutually exclusive record flags rejected" \
    "${IOS_RC_VERIFY_SCRIPT}" \
    --rc-tag "ios-v1.0.0-rc.1" --target-tag "ios-v1.0.0" \
    --commit "${sha_a}" --build-number "42" \
    --record "${rec_ok}" --record-ref "HEAD"

  # Test actual release-ios.yml metadata step with fixture git repos.
  local rel_ios_yml="${PROJECT_DIR}/.github/workflows/release-ios.yml"
  local meta_step="${rc_dir}/meta-step.sh"
  ruby -ryaml -e '
    wf = YAML.safe_load(File.read(ARGV[0]))
    steps = wf.dig("jobs", "release-ios", "steps")
    meta = steps.find { |s| s["id"] == "meta" }
    raise "missing meta step" unless meta
    File.write(ARGV[1], meta["run"])
    job_env = wf.dig("jobs", "release-ios", "env") || {}
    raise "release-ios must pin Xcode 26.3 via DEVELOPER_DIR" unless
      job_env["DEVELOPER_DIR"] ==
        "/Applications/Xcode_26.3.app/Contents/Developer" &&
        job_env["PUREPT_IOS_RELEASE_XCODE_VERSION"] == "26.3" &&
        job_env["PUREPT_IOS_MIN_SDK_MAJOR"] == "26"
    tc_idx = steps.index { |s| s["id"] == "toolchain" }
    sec_idx = steps.index { |s| s["id"] == "secrets" }
    raise "toolchain check must run before signing secrets" unless
      tc_idx && sec_idx && tc_idx < sec_idx
    tc_run = steps[tc_idx]["run"]
    raise "toolchain step must check Xcode and iPhoneOS SDK" unless
      tc_run.include?("xcodebuild -version") &&
        tc_run.include?("--sdk iphoneos --show-sdk-version")
    upload = steps.find { |s| s["id"] == "upload" }
    raise "upload step missing archive/export/upload commands" unless
      upload &&
        upload["run"].include?("xcodebuild") &&
        upload["run"].include?("archive") &&
        upload["run"].include?("-exportArchive") &&
        upload["run"].include?("codesign -d --entitlements") &&
        upload["run"].include?("xcrun altool") &&
        upload["run"].include?("trap cleanup EXIT")
    raise "upload step must bind per-target provisioning profiles" unless
      !upload["run"].include?("PROVISIONING_PROFILE_SPECIFIER=\"\"") &&
        upload["run"].include?(
          "PUREPT_IOS_HOST_PROVISIONING_PROFILE_SPECIFIER="
        ) &&
        upload["run"].include?(
          "PUREPT_IOS_SHARE_EXT_PROVISIONING_PROFILE_SPECIFIER="
        )
    raise "upload step must verify altool exit status and output" unless
      upload["run"].include?("./Scripts/verify_altool_upload.sh") &&
        upload["run"].include?("PIPESTATUS[0]")
    pub = steps.find { |s| s["name"].to_s.include?("Publish GitHub Release") }
    raise "publish step missing --latest=false" unless
      pub && pub["run"].include?("--latest=false")
    verified_expr = "steps.meta.outputs.rc_record_verified == '\''true'\''"
    raise "publish step missing rc_record_verified gate" unless
      pub["if"].include?(verified_expr)
    raise "meta step missing verify_ios_rc_record.sh" unless
      meta["run"].include?("./Scripts/verify_ios_rc_record.sh")
    raise "meta step missing refs/remotes/origin/main" unless
      meta["run"].include?("refs/remotes/origin/main")
    raise "upload step missing rc_record_verified gate" unless
      upload["if"].include?(verified_expr)
  ' "${rel_ios_yml}" "${meta_step}"

  local repo="${rc_dir}/fixture-repo"
  mkdir -p "${repo}/Scripts"
  cp "${SCRIPT_DIR}/validate_ios_release_tag.sh" "${repo}/Scripts/"
  cp "${SCRIPT_DIR}/verify_ios_rc_record.sh" "${repo}/Scripts/"
  git -C "${repo}" init -b main >/dev/null 2>&1
  git -C "${repo}" config user.name "Test"
  git -C "${repo}" config user.email "test@example.com"
  printf 'init\n' >"${repo}/README.md"
  git -C "${repo}" add .
  git -C "${repo}" commit -m "rc commit" >/dev/null
  local rc_sha
  rc_sha="$(git -C "${repo}" rev-parse HEAD)"
  git -C "${repo}" tag "ios-v1.0.0-rc.1" "${rc_sha}"
  git -C "${repo}" tag "ios-v1.0.0" "${rc_sha}"
  git -C "${repo}" update-ref "refs/remotes/origin/main" "${rc_sha}"

  run_meta_step() {
    local out_file="$1"
    local sha="$2"
    local build="$3"
    local target="${4:-ios-v1.0.0}"
    local rc_tag="${5:-ios-v1.0.0-rc.1}"
    local dry_run="${6:-true}"
    : >"${out_file}"
    (
      cd "${repo}"
      GITHUB_EVENT_NAME="workflow_dispatch" \
      GITHUB_REF_NAME="${target}" \
      GITHUB_SHA="${sha}" \
      GITHUB_RUN_NUMBER="7" \
      GITHUB_OUTPUT="${out_file}" \
      INPUT_TAG="${target}" \
      INPUT_DRY_RUN="${dry_run}" \
      INPUT_PROMOTE_RC="true" \
      INPUT_RC_TAG="${rc_tag}" \
      INPUT_RC_BUILD_NUMBER="${build}" \
      INPUT_APP_STORE_URL="" \
      INPUT_PUBLISH_RELEASE="false" \
      bash "${meta_step}"
    )
  }

  # Missing record must fail for any build number (reproduces #585).
  assert_fails "meta step rejects missing record (build 42)" \
    run_meta_step "${rc_dir}/out1" "${rc_sha}" "42"
  assert_fails "meta step rejects missing record (build 9999)" \
    run_meta_step "${rc_dir}/out2" "${rc_sha}" "9999"

  # Add symlink record on origin/main and verify it fails closed.
  mkdir -p "${repo}/iOS/release-records"
  ln -s "../../README.md" "${repo}/iOS/release-records/ios-v1.0.0-rc.1.json"
  git -C "${repo}" add "iOS/release-records/ios-v1.0.0-rc.1.json"
  git -C "${repo}" commit -m "bad symlink record" >/dev/null
  git -C "${repo}" update-ref "refs/remotes/origin/main" HEAD
  assert_fails "meta step rejects symlink record on origin/main" \
    run_meta_step "${rc_dir}/out-sym" "${rc_sha}" "42"

  # Replace with unaccepted record on origin/main.
  rm -f "${repo}/iOS/release-records/ios-v1.0.0-rc.1.json"
  python3 -c '
import json, sys
dest, sha = sys.argv[1:3]
rec = {
    "schema_version": 1,
    "rc_tag": "ios-v1.0.0-rc.1",
    "marketing_version": "1.0.0",
    "build_number": 42,
    "commit_sha": sha,
    "upload": {
        "status": "succeeded",
        "uploaded_at": "2026-12-31T08:00:00Z",
        "workflow_run_id": "123456789",
    },
    "acceptance": {
        "status": "pending",
        "accepted_at": "2026-12-31T09:00:00Z",
        "accepted_by": "maintainer",
    },
}
with open(dest, "w", encoding="utf-8") as fh:
    json.dump(rec, fh)
' "${repo}/iOS/release-records/ios-v1.0.0-rc.1.json" "${rc_sha}"
  git -C "${repo}" add "iOS/release-records/ios-v1.0.0-rc.1.json"
  git -C "${repo}" commit -m "pending record" >/dev/null
  git -C "${repo}" update-ref "refs/remotes/origin/main" HEAD
  assert_fails "meta step rejects unaccepted record" \
    run_meta_step "${rc_dir}/out-pend" "${rc_sha}" "42"

  # Commit valid accepted record on main (ahead of the RC tag commit).
  python3 -c '
import json, sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as fh:
    rec = json.load(fh)
rec["acceptance"]["status"] = "accepted"
with open(p, "w", encoding="utf-8") as fh:
    json.dump(rec, fh)
' "${repo}/iOS/release-records/ios-v1.0.0-rc.1.json"
  git -C "${repo}" add "iOS/release-records/ios-v1.0.0-rc.1.json"
  git -C "${repo}" commit -m "accepted record" >/dev/null
  local main_sha
  main_sha="$(git -C "${repo}" rev-parse HEAD)"
  git -C "${repo}" update-ref "refs/remotes/origin/main" "${main_sha}"

  # Mismatched build and mismatched commit must still fail.
  assert_fails "meta step rejects mismatched build 9999" \
    run_meta_step "${rc_dir}/out-mb" "${rc_sha}" "9999"
  assert_fails "meta step rejects mismatched commit" \
    run_meta_step "${rc_dir}/out-mc" "${main_sha}" "42"

  # One valid unchanged promotion at the RC commit succeeds.
  local valid_out="${rc_dir}/out-valid"
  run_meta_step "${valid_out}" "${rc_sha}" "42"
  assert_contains "${valid_out}" "promote_rc=true" \
    "valid promotion sets promote_rc=true"
  assert_contains "${valid_out}" "rc_record_verified=true" \
    "valid promotion sets rc_record_verified=true"
  assert_contains "${valid_out}" "build_number=42" \
    "valid promotion keeps recorded build number"
  assert_contains "${valid_out}" "rc_tag=ios-v1.0.0-rc.1" \
    "valid promotion records rc_tag"
  assert_contains "${valid_out}" "latest=false" \
    "valid promotion keeps latest=false"

  # Verify --record-ref works when invoked from a subdirectory (not repo root).
  local subdir_out="${rc_dir}/out-subdir"
  (
    cd "${repo}/Scripts"
    ./verify_ios_rc_record.sh \
      --rc-tag "ios-v1.0.0-rc.1" \
      --target-tag "ios-v1.0.0" \
      --commit "${rc_sha}" \
      --build-number "42" \
      --record-ref "refs/remotes/origin/main" >"${subdir_out}"
  )
  assert_contains "${subdir_out}" "rc_record_verified=true" \
    "subdirectory invocation verifies RC record from repo root"

  # Verify workflow fails visibly when origin fetch fails and ref is absent.
  local fetch_repo="${rc_dir}/fetch-fail-repo"
  mkdir -p "${fetch_repo}/Scripts"
  cp "${SCRIPT_DIR}/validate_ios_release_tag.sh" "${fetch_repo}/Scripts/"
  cp "${SCRIPT_DIR}/verify_ios_rc_record.sh" "${fetch_repo}/Scripts/"
  git -C "${fetch_repo}" init -b main >/dev/null 2>&1
  git -C "${fetch_repo}" config user.name "Test"
  git -C "${fetch_repo}" config user.email "test@example.com"
  printf 'init\n' >"${fetch_repo}/README.md"
  git -C "${fetch_repo}" add .
  git -C "${fetch_repo}" commit -m "init" >/dev/null
  local f_sha
  f_sha="$(git -C "${fetch_repo}" rev-parse HEAD)"
  git -C "${fetch_repo}" tag "ios-v1.0.0-rc.1" "${f_sha}"
  git -C "${fetch_repo}" tag "ios-v1.0.0" "${f_sha}"
  git -C "${fetch_repo}" remote add origin "${rc_dir}/nonexistent-remote.git"
  local fetch_err="${rc_dir}/fetch-fail.err"
  local fetch_status=0
  (
    cd "${fetch_repo}"
    GITHUB_EVENT_NAME="workflow_dispatch" \
    GITHUB_REF_NAME="ios-v1.0.0" \
    GITHUB_SHA="${f_sha}" \
    GITHUB_RUN_NUMBER="1" \
    GITHUB_OUTPUT="${rc_dir}/fetch-fail.out" \
    INPUT_TAG="ios-v1.0.0" \
    INPUT_DRY_RUN="true" \
    INPUT_PROMOTE_RC="true" \
    INPUT_RC_TAG="ios-v1.0.0-rc.1" \
    INPUT_RC_BUILD_NUMBER="42" \
    INPUT_APP_STORE_URL="" \
    INPUT_PUBLISH_RELEASE="false" \
    bash "${meta_step}"
  ) >"${rc_dir}/fetch-fail.stdout" 2>"${fetch_err}" || fetch_status=$?
  if [[ "${fetch_status}" -eq 0 ]]; then
    err "FAIL: expected meta step to fail when origin fetch fails"
    return 1
  fi
  if ! grep -Eiq "does not appear to be a git repository|not found" \
    "${fetch_err}"; then
    err "FAIL: expected visible git fetch error in stderr"
    cat "${fetch_err}" >&2
    return 1
  fi

  # Verify altool upload verification catches silent exit-0 errors.
  local altool_bin="${SCRIPT_DIR}/verify_altool_upload.sh"
  local log_silent_err="${rc_dir}/altool-silent-err.log"
  local log_empty="${rc_dir}/altool-empty.log"
  local log_ok_uuid="${rc_dir}/altool-ok-uuid.log"
  local log_mixed="${rc_dir}/altool-mixed.log"
  local log_no_uuid="${rc_dir}/altool-no-uuid.log"
  local log_legacy="${rc_dir}/altool-legacy.log"

  printf '%s %s\n' \
    "2027-01-02 03:28:36.822 ERROR: [altool.600002D8C4C0]" \
    "Cannot determine the Apple ID from Bundle ID 'com.purept.ios'." \
    >"${log_silent_err}"
  : >"${log_empty}"
  cat >"${log_ok_uuid}" <<'EOF'
UPLOAD SUCCEEDED with no errors, 1 warning
Delivery UUID: 13a59ea9-6da5-496d-bedf-a872ebee5b3a
2027-01-02 03:50:14.251  WARN: [altool.600000EF04C0] SDK version issue.
EOF
  cat >"${log_mixed}" <<'EOF'
UPLOAD SUCCEEDED with no errors
Delivery UUID: 13a59ea9-6da5-496d-bedf-a872ebee5b3a
2027-01-02 03:50:14.251 ERROR: [altool.600000EF04C0] upload failed.
EOF
  cat >"${log_no_uuid}" <<'EOF'
UPLOAD SUCCEEDED with no errors
EOF
  cat >"${log_legacy}" <<'EOF'
No errors uploading '/tmp/app.ipa'.
EOF

  assert_fails "altool verifier rejects exit 0 silent ERROR" \
    "${altool_bin}" --exit-code 0 --log "${log_silent_err}"
  assert_fails "altool verifier rejects empty log" \
    "${altool_bin}" --exit-code 0 --log "${log_empty}"
  assert_fails "altool verifier rejects non-zero exit code" \
    "${altool_bin}" --exit-code 1 --log "${log_ok_uuid}"
  assert_fails "altool verifier rejects mixed success and ERROR" \
    "${altool_bin}" --exit-code 0 --log "${log_mixed}"
  assert_fails "altool verifier rejects UPLOAD SUCCEEDED without UUID" \
    "${altool_bin}" --exit-code 0 --log "${log_no_uuid}"
  "${altool_bin}" --exit-code 0 --log "${log_ok_uuid}"
  "${altool_bin}" --exit-code 0 --log "${log_legacy}"
}

test_direct_swiftc_foundation_models() {
  echo "==> Testing compile_swiftc_arch builds PurePTFoundationModels..."
  local fx="${TEST_TMP_DIR}/direct-fm-fx"
  local stub_bin="${TEST_TMP_DIR}/direct-fm-stub"
  local calls_log="${TEST_TMP_DIR}/direct-fm-calls.log"
  local out_bin="${TEST_TMP_DIR}/direct-fm-app"
  mkdir -p \
    "${fx}/Scripts" \
    "${fx}/Sources/PurePTCore" \
    "${fx}/Sources/PurePTFoundationModels" \
    "${fx}/Sources/PurePT" \
    "${stub_bin}"
  cp "${BUNDLE_SCRIPT}" "${fx}/Scripts/bundle_app.sh"
  printf 'public struct CoreD {}\n' >"${fx}/Sources/PurePTCore/CoreD.swift"
  printf 'public struct FMD {}\n' \
    >"${fx}/Sources/PurePTFoundationModels/FMD.swift"
  printf 'struct AppD {}\n' >"${fx}/Sources/PurePT/AppD.swift"
  : >"${calls_log}"

  cat <<EOF >"${stub_bin}/swiftc"
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "--version" ]]; then
  echo "Apple Swift version 6.1"
  exit 0
fi
printf '%s\n' "\$*" >>"${calls_log}"
out=""
mod=""
while [[ "\$#" -gt 0 ]]; do
  case "\$1" in
    -o)
      out="\$2"
      shift 2
      ;;
    -emit-module-path)
      mod="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [[ -n "\${mod}" ]]; then
  mkdir -p "\$(dirname "\${mod}")"
  printf 'mod\n' >"\${mod}"
fi
if [[ -n "\${out}" ]]; then
  mkdir -p "\$(dirname "\${out}")"
  printf 'bin\n' >"\${out}"
fi
EOF
  chmod 755 "${stub_bin}/swiftc"

  PATH="${stub_bin}:${PATH}" bash -c '
    source "$1"
    SPARKLE_FRAMEWORK_SEARCH_DIR=""
    compile_swiftc_arch arm64 "/fake/sdk" "$2" "$3/Sources/PurePT/AppD.swift"
  ' _ "${fx}/Scripts/bundle_app.sh" "${out_bin}" "${fx}"

  assert_eq "3" "$(wc -l <"${calls_log}" | tr -d ' ')" \
    "compile_swiftc_arch invokes swiftc for Core, FM, and app"
  local line1 line2 line3
  line1="$(sed -n '1p' "${calls_log}")"
  line2="$(sed -n '2p' "${calls_log}")"
  line3="$(sed -n '3p' "${calls_log}")"
  local core_dir="${fx}/.build/bundle/purept-core-arm64"
  local fm_dir="${fx}/.build/bundle/purept-foundation-models-arm64"
  [[ "${line1}" == *"-module-name PurePTCore"* ]]
  [[ "${line2}" == *"-module-name PurePTFoundationModels"* ]]
  [[ "${line2}" == *"-I ${core_dir}"* ]]
  [[ "${line3}" == *"-I ${core_dir}"* ]]
  [[ "${line3}" == *"-I ${fm_dir}"* ]]
  local expected_link="${fm_dir}/libPurePTFoundationModels.a"
  expected_link="${expected_link} ${core_dir}/libPurePTCore.a"
  [[ "${line3}" == *"${expected_link}"* ]]

  # Empty PurePTFoundationModels fails closed in both paths.
  rm -f "${fx}/Sources/PurePTFoundationModels/FMD.swift"
  assert_fails "compile_swiftc_arch fails closed without FM sources" \
    env PATH="${stub_bin}:${PATH}" bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      compile_swiftc_arch arm64 "/fake/sdk" "$2" "$3/Sources/PurePT/AppD.swift"
    ' _ "${fx}/Scripts/bundle_app.sh" "${out_bin}" "${fx}"
  assert_fails "emit_appintents fails closed without FM sources" \
    env PATH="${stub_bin}:${PATH}" bash -c '
      source "$1"
      SPARKLE_FRAMEWORK_SEARCH_DIR=""
      emit_appintents_const_values \
        arm64 "/fake/sdk" "$2" "$3" "$4/Sources/PurePT/AppD.swift"
    ' _ "${fx}/Scripts/bundle_app.sh" \
    "${TEST_TMP_DIR}/direct-fm-protocols.json" \
    "${TEST_TMP_DIR}/direct-fm.swiftconstvalues" "${fx}"
}

test_direct_swiftc_fallback_real() {
  if [[ "${PUREPT_TEST_DIRECT_FALLBACK:-0}" != "1" ]]; then
    return 0
  fi
  echo "==> Testing real direct swiftc & AppIntents fallback paths..."
  local fx="${TEST_TMP_DIR}/direct-fallback-real-fx"
  mkdir -p "${fx}/Scripts"
  cp "${BUNDLE_SCRIPT}" "${fx}/Scripts/bundle_app.sh"
  ln -s "${PROJECT_DIR}/Sources" "${fx}/Sources"

  bash -c '
    set -euo pipefail
    source "$1"
    SPARKLE_FRAMEWORK_SEARCH_DIR=""
    APPINTENTS_PREBUILT_CORE_DIR=""
    if [[ -n "${PUREPT_TEST_DIRECT_FALLBACK_SDK:-}" ]]; then
      sdk_path="${PUREPT_TEST_DIRECT_FALLBACK_SDK}"
    else
      ensure_compatible_sdk
      sdk_path="${RESOLVED_SDK_PATH}"
    fi
    host_arch="$(uname -m)"
    sources=()
    while IFS= read -r f; do
      sources+=("${f}")
    done < <(find "${PROJECT_DIR}/Sources/PurePT" -name "*.swift" | sort)
    compile_swiftc_arch \
      "${host_arch}" "${sdk_path}" "${BUILD_DIR}/PurePT" "${sources[@]}"
    [[ -s "${BUILD_DIR}/PurePT" ]]
    emit_appintents_const_values \
      "${host_arch}" \
      "${sdk_path}" \
      "${BUILD_DIR}/protocols.json" \
      "${BUILD_DIR}/PurePT.swiftconstvalues" \
      "${sources[@]}"
    [[ -s "${BUILD_DIR}/PurePT.swiftconstvalues" ]]
  ' _ "${fx}/Scripts/bundle_app.sh"
  echo "    Real direct swiftc & AppIntents fallback paths passed."
}

main() {
  trap cleanup EXIT
  TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-pkg-test.XXXXXX")"

  # Never use a developer's signing configuration for packaging fixtures.
  unset APPLE_TEAM_ID PUREPT_TEAM_ID PUREPT_APP_GROUP DEVELOPER_ID_APPLICATION
  unset PUREPT_HOST_PROVISION_PROFILE PUREPT_WIDGET_PROVISION_PROFILE
  unset PUREPT_ENTITLEMENTS PUREPT_WIDGET_ENTITLEMENTS
  unset PUREPT_EMBED_WIDGET_EXTENSION PUREPT_WIDGET_SWIFT_OPT

  test_bundle_output_validation
  test_resolve_compatible_sdk_with_failing_xcrun
  test_run_tests_toolchain_classifier
  test_inside_out_signing_order
  test_helper_build_failures
  test_bundle_appintents_and_trailing_slash
  test_version_alignment_and_prereleases
  test_notarize_app_safeguards
  test_package_release_safeguards
  test_appintents_const_values_cache
  test_direct_swiftc_foundation_models
  test_direct_swiftc_fallback_real
  test_lint_script_hygiene
  test_install_hooks_in_repo_and_worktree
  test_workflow_yaml_and_hygiene
  test_ios_rc_promotion_verification
  test_widget_release_notes
  test_qbittorrent_daemon_discovery_and_installer
  test_qbittorrent_replacement
  test_sparkle_signing_and_plist_validation
  test_generate_appcast
  test_entitlements_and_widget_bundling
  test_helper_and_host_entitlement_guardrails

  echo "✅ All packaging, signing, and notarization tests passed."
}

main "$@"
