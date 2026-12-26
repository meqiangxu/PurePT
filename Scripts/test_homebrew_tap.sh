#!/usr/bin/env bash
#
# Runs offline automated tests for Casks/purept.rb, render_homebrew_cask.sh,
# and sync_homebrew_tap.sh (including end-to-end local bare Git repo sync).
#
# Usage:
#   ./Scripts/test_homebrew_tap.sh

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly RENDER_SCRIPT="${SCRIPT_DIR}/render_homebrew_cask.sh"
readonly SYNC_SCRIPT="${SCRIPT_DIR}/sync_homebrew_tap.sh"
readonly CANONICAL_CASK="${PROJECT_DIR}/Casks/purept.rb"

readonly V200_SHA_A="6be5b7a2facd8897bcb098c42b441e52"
readonly V200_SHA_B="bd0967db31af29229909cba35789635d"
readonly V200_SHA="${V200_SHA_A}${V200_SHA_B}"

readonly V210_SHA_A="9a1fd323e03257d4e99b7925267a76a3"
readonly V210_SHA_B="618afa3af15dc20afad4c42fe06fc31d"
readonly V210_SHA="${V210_SHA_A}${V210_SHA_B}"

readonly TEST_SHA1_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly TEST_SHA1_B="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly TEST_SHA1="${TEST_SHA1_A}${TEST_SHA1_B}"

readonly TEST_SHA2_A="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
readonly TEST_SHA2_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
readonly TEST_SHA2="${TEST_SHA2_A}${TEST_SHA2_B}"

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

readonly HELPER_PREFIX='#{appdir}/PurePT.app/Contents/Helpers'
readonly PUREPT_BIN_STANZA="binary \"${HELPER_PREFIX}/purept\""
readonly MCP_BIN_STANZA="binary \"${HELPER_PREFIX}/purept-mcp\""

assert_not_contains() {
  local haystack_file="$1"
  local needle="$2"
  local message="$3"
  if grep -Fq -- "${needle}" "${haystack_file}"; then
    err "FAIL (${message}): unexpected '${needle}' in ${haystack_file}"
    return 1
  fi
}

create_fake_app() {
  local app_dir="$1"
  shift
  mkdir -p "${app_dir}/Contents/MacOS"
  local helper
  for helper in "$@"; do
    mkdir -p "${app_dir}/Contents/Helpers"
    printf '#!/bin/sh\nexit 0\n' >"${app_dir}/Contents/Helpers/${helper}"
    chmod 755 "${app_dir}/Contents/Helpers/${helper}"
  done
}

assert_fails() {
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    err "FAIL (${description}): expected non-zero exit status"
    return 1
  fi
}

test_canonical_cask() {
  echo "==> Checking canonical Casks/purept.rb..."
  ruby -c "${CANONICAL_CASK}" >/dev/null

  if grep -Fq ":no_check" "${CANONICAL_CASK}"; then
    err "FAIL: Casks/purept.rb still contains :no_check"
    return 1
  fi

  assert_contains "${CANONICAL_CASK}" 'depends_on macos: ">= :sonoma"' \
    "macos dependency"
  assert_contains "${CANONICAL_CASK}" "depends_on arch: :arm64" \
    "arm64 arch dependency"
  assert_contains "${CANONICAL_CASK}" 'depends_on formula: "transmission-cli"' \
    "transmission-cli dependency"
  assert_contains "${CANONICAL_CASK}" 'version "2.1.0"' "v2.1.0 version"
  assert_contains "${CANONICAL_CASK}" "${PUREPT_BIN_STANZA}" \
    "v2.1.0 cask includes purept binary stanza"
  assert_contains "${CANONICAL_CASK}" "${MCP_BIN_STANZA}" \
    "v2.1.0 cask includes purept-mcp binary stanza"
  assert_contains "${CANONICAL_CASK}" "livecheck do" "livecheck block"
  assert_contains "${CANONICAL_CASK}" "zap trash:" "zap stanza"
  assert_contains "${CANONICAL_CASK}" \
    '"~/Library/Group Containers/*group.com.purept.shared",' \
    "Group Containers zap path"
  assert_contains "${CANONICAL_CASK}" \
    '"~/Library/HTTPStorages/com.purept.app",' "HTTPStorages zap path"
  assert_contains "${CANONICAL_CASK}" "${V210_SHA}" "v2.1.0 sha256"
}

test_render_cask() {
  echo "==> Testing render_homebrew_cask.sh..."
  local sums_file="${TEST_TMP_DIR}/SHA256SUMS.txt"
  local rendered="${TEST_TMP_DIR}/rendered-v2.1.0.rb"

  cat <<EOF >"${sums_file}"
${V210_SHA}  PurePT-2.1.0.dmg
${TEST_SHA1}  PurePT-2.1.0-macOS.zip
EOF

  "${RENDER_SCRIPT}" \
    --version "2.1.0" \
    --checksums "${sums_file}" \
    --output "${rendered}"

  if ! diff -u "${CANONICAL_CASK}" "${rendered}"; then
    err "FAIL: rendered v2.1.0 Cask diverges from Casks/purept.rb"
    return 1
  fi
  assert_contains "${rendered}" "${PUREPT_BIN_STANZA}" \
    "rendered v2.1.0 includes purept binary stanza"
  assert_contains "${rendered}" "${MCP_BIN_STANZA}" \
    "rendered v2.1.0 includes purept-mcp binary stanza"

  local legacy_sums_file="${TEST_TMP_DIR}/SHA256SUMS-v2.0.0.txt"
  local rendered_v200="${TEST_TMP_DIR}/rendered-v2.0.0.rb"
  cat <<EOF >"${legacy_sums_file}"
${V200_SHA}  PurePT-2.0.0.dmg
${TEST_SHA1}  PurePT-2.0.0-macOS.zip
EOF

  "${RENDER_SCRIPT}" \
    --version "2.0.0" \
    --checksums "${legacy_sums_file}" \
    --output "${rendered_v200}"

  ruby -c "${rendered_v200}" >/dev/null
  assert_contains "${rendered_v200}" "${V200_SHA}" "legacy v2.0.0 sha256"
  assert_not_contains "${rendered_v200}" "${PUREPT_BIN_STANZA}" \
    "rendered v2.0.0 omits purept binary stanza"
  assert_not_contains "${rendered_v200}" "${MCP_BIN_STANZA}" \
    "rendered v2.0.0 omits purept-mcp binary stanza"

  local upper_sha
  upper_sha="$(printf '%s' "${TEST_SHA1}" | tr '[:lower:]' '[:upper:]')"
  local rendered_upper="${TEST_TMP_DIR}/rendered-upper.rb"
  "${RENDER_SCRIPT}" \
    --version "1.2.3-rc.1" \
    --sha256 "${upper_sha}" \
    --output "${rendered_upper}"

  ruby -c "${rendered_upper}" >/dev/null
  assert_contains "${rendered_upper}" "sha256 \"${TEST_SHA1}\"" \
    "uppercase sha256 normalized to lowercase"
  assert_contains "${rendered_upper}" 'version "1.2.3-rc.1"' \
    "prerelease version rendered"
  assert_not_contains "${rendered_upper}" "${PUREPT_BIN_STANZA}" \
    "legacy prerelease omits purept binary stanza"
  assert_not_contains "${rendered_upper}" "${MCP_BIN_STANZA}" \
    "legacy prerelease omits purept-mcp binary stanza"

  local legacy_app="${TEST_TMP_DIR}/Legacy.app"
  local helper_app="${TEST_TMP_DIR}/PurePT-staged.app"
  local missing_mcp_app="${TEST_TMP_DIR}/MissingMCP.app"
  local missing_cli_app="${TEST_TMP_DIR}/MissingCLI.app"
  local nonexec_app="${TEST_TMP_DIR}/NonExec.app"
  local dir_helper_app="${TEST_TMP_DIR}/DirHelper.app"
  create_fake_app "${legacy_app}"
  create_fake_app "${helper_app}" "purept" "purept-mcp"
  create_fake_app "${missing_mcp_app}" "purept"
  create_fake_app "${missing_cli_app}" "purept-mcp"
  create_fake_app "${nonexec_app}" "purept" "purept-mcp"
  chmod 644 "${nonexec_app}/Contents/Helpers/purept"
  create_fake_app "${dir_helper_app}" "purept-mcp"
  mkdir -p "${dir_helper_app}/Contents/Helpers/purept"

  local ver
  for ver in "2.1.0" "2.1.0-rc.1" "2.10.0" "3.0.0" "02.01.0"; do
    local helper_cask="${TEST_TMP_DIR}/rendered-${ver}.rb"
    "${RENDER_SCRIPT}" \
      --version "${ver}" \
      --sha256 "${TEST_SHA1}" \
      --app "${helper_app}/" \
      --output "${helper_cask}"
    ruby -c "${helper_cask}" >/dev/null
    assert_contains "${helper_cask}" "${PUREPT_BIN_STANZA}" \
      "${ver} includes purept binary stanza"
    assert_contains "${helper_cask}" "${MCP_BIN_STANZA}" \
      "${ver} includes purept-mcp binary stanza"
  done

  local leading_zero_legacy="${TEST_TMP_DIR}/rendered-02.00.0.rb"
  "${RENDER_SCRIPT}" \
    --version "02.00.0" \
    --sha256 "${TEST_SHA1}" \
    --app "${legacy_app}" \
    --output "${leading_zero_legacy}"
  ruby -c "${leading_zero_legacy}" >/dev/null
  assert_not_contains "${leading_zero_legacy}" "${PUREPT_BIN_STANZA}" \
    "02.00.0 omits purept binary stanza"
  assert_not_contains "${leading_zero_legacy}" "${MCP_BIN_STANZA}" \
    "02.00.0 omits purept-mcp binary stanza"

  local blocked_out="${TEST_TMP_DIR}/should-not-exist.rb"
  assert_fails "missing purept-mcp helper" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${missing_mcp_app}" --output "${blocked_out}"
  if [[ -e "${blocked_out}" ]]; then
    err "FAIL: output file was written despite missing helper"
    return 1
  fi
  assert_fails "missing purept helper" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${missing_cli_app}"
  assert_fails "non-executable purept helper" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${nonexec_app}"
  assert_fails "directory at helper path" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${dir_helper_app}"
  local linked_bin_app="${TEST_TMP_DIR}/LinkedBinary.app"
  local linked_dir_app="${TEST_TMP_DIR}/LinkedDirectory.app"
  create_fake_app "${linked_bin_app}" "purept"
  ln -s "${helper_app}/Contents/Helpers/purept-mcp" \
    "${linked_bin_app}/Contents/Helpers/purept-mcp"
  create_fake_app "${linked_dir_app}"
  ln -s "${helper_app}/Contents/Helpers" "${linked_dir_app}/Contents/Helpers"
  assert_fails "helper linked outside the app" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${linked_bin_app}"
  assert_fails "Helpers directory linked outside the app" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${linked_dir_app}"
  assert_fails "missing staged app dir" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${TEST_TMP_DIR}/DoesNotExist.app"
  assert_fails "non-.app staged dir" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app "${TEST_TMP_DIR}"
  assert_fails "empty --app value" \
    "${RENDER_SCRIPT}" --version "2.1.0" --sha256 "${TEST_SHA1}" \
    --app ""

  local bad_sums="${TEST_TMP_DIR}/SHA256SUMS-bad.txt"
  printf '%s  PurePT-1.0.0-macOS.zip\n' "${TEST_SHA1}" >"${bad_sums}"

  local dup_sums="${TEST_TMP_DIR}/SHA256SUMS-dup.txt"
  cat <<EOF >"${dup_sums}"
${TEST_SHA1}  PurePT-1.0.0.dmg
${TEST_SHA2}  ./PurePT-1.0.0.dmg
EOF

  assert_fails "invalid semver" \
    "${RENDER_SCRIPT}" --version "v1.0.0" --sha256 "${TEST_SHA1}"
  assert_fails "short sha256" \
    "${RENDER_SCRIPT}" --version "1.0.0" --sha256 "abcd"
  assert_fails ":no_check sha256" \
    "${RENDER_SCRIPT}" --version "1.0.0" --sha256 ":no_check"
  assert_fails "missing dmg in checksums" \
    "${RENDER_SCRIPT}" --version "1.0.0" --checksums "${bad_sums}"
  assert_fails "ambiguous dmg checksums" \
    "${RENDER_SCRIPT}" --version "1.0.0" --checksums "${dup_sums}"
  assert_fails "conflicting sha256 and checksums" \
    "${RENDER_SCRIPT}" --version "1.0.0" --sha256 "${TEST_SHA1}" \
    --checksums "${sums_file}"
  assert_fails "missing required flags" \
    "${RENDER_SCRIPT}" --version "1.0.0"
}

test_sync_guards() {
  echo "==> Testing sync_homebrew_tap.sh token and prerelease guards..."
  local skip_out
  skip_out="$(
    HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "1.2.0" \
      --sha256 "${TEST_SHA1}"
  )"
  assert_eq \
    "==> Skipping Homebrew Tap sync (HOMEBREW_TAP_TOKEN not configured)." \
    "${skip_out}" \
    "graceful skip without token"

  assert_fails "require-token without token" \
    env HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "1.2.0" --sha256 "${TEST_SHA1}" --require-token

  assert_fails "prerelease rejected by default" \
    env HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "1.2.0-rc.1" --sha256 "${TEST_SHA1}"

  local dry_out="${TEST_TMP_DIR}/dry-run-no-token.out"
  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "1.2.0" \
    --sha256 "${TEST_SHA1}" \
    --dry-run >"${dry_out}"
  assert_contains "${dry_out}" 'version "1.2.0"' "dry-run rendered version"
  assert_not_contains "${dry_out}" "${PUREPT_BIN_STANZA}" \
    "dry-run legacy omits purept binary stanza"

  local dry_v210="${TEST_TMP_DIR}/dry-run-2.1.0.out"
  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "2.1.0" \
    --sha256 "${TEST_SHA1}" \
    --dry-run >"${dry_v210}"
  assert_contains "${dry_v210}" "${PUREPT_BIN_STANZA}" \
    "dry-run 2.1.0 includes purept binary stanza"
  assert_contains "${dry_v210}" "${MCP_BIN_STANZA}" \
    "dry-run 2.1.0 includes purept-mcp binary stanza"

  local bad_app="${TEST_TMP_DIR}/GuardMissing.app"
  create_fake_app "${bad_app}" "purept"
  assert_fails "dry-run rejects staged app missing purept-mcp" \
    env HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "2.1.0" --sha256 "${TEST_SHA1}" \
      --app "${bad_app}" --dry-run
}

test_sync_end_to_end() {
  echo "==> Testing sync_homebrew_tap.sh against local bare Git tap..."
  local bare_repo="${TEST_TMP_DIR}/homebrew-tap.git"
  local seed_work="${TEST_TMP_DIR}/seed-work"
  local tap_url="file://${bare_repo}"

  git init --bare "${bare_repo}" >/dev/null
  git -C "${bare_repo}" symbolic-ref HEAD refs/heads/main

  git clone "${tap_url}" "${seed_work}" >/dev/null 2>&1
  git -C "${seed_work}" config user.name "Test Seed"
  git -C "${seed_work}" config user.email "seed@example.com"
  printf '# homebrew-tap\n' >"${seed_work}/README.md"
  git -C "${seed_work}" add README.md
  git -C "${seed_work}" commit -m "chore: init tap" >/dev/null
  git -C "${seed_work}" push origin HEAD:refs/heads/main >/dev/null 2>&1

  local legacy_app="${TEST_TMP_DIR}/SyncLegacy.app"
  local helper_app="${TEST_TMP_DIR}/SyncHelper.app"
  local broken_app="${TEST_TMP_DIR}/SyncBroken.app"
  create_fake_app "${legacy_app}"
  create_fake_app "${helper_app}" "purept" "purept-mcp"
  create_fake_app "${broken_app}" "purept"

  local sums_v120="${TEST_TMP_DIR}/SHA256SUMS-1.2.0.txt"
  printf '%s  PurePT-1.2.0.dmg\n' "${TEST_SHA1}" >"${sums_v120}"

  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "1.2.0" \
    --checksums "${sums_v120}" \
    --app "${legacy_app}" \
    --tap-url "${tap_url}" \
    --branch "main"

  local count_after_v120
  count_after_v120="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "2" "${count_after_v120}" "commit count after initial v1.2.0 sync"

  local committed_cask="${TEST_TMP_DIR}/committed-1.2.0.rb"
  git -C "${bare_repo}" show main:Casks/purept.rb >"${committed_cask}"
  ruby -c "${committed_cask}" >/dev/null
  assert_contains "${committed_cask}" 'version "1.2.0"' "committed v1.2.0"
  assert_contains "${committed_cask}" "sha256 \"${TEST_SHA1}\"" \
    "committed sha256"
  assert_not_contains "${committed_cask}" "${PUREPT_BIN_STANZA}" \
    "committed v1.2.0 omits purept binary stanza"
  assert_not_contains "${committed_cask}" "${MCP_BIN_STANZA}" \
    "committed v1.2.0 omits purept-mcp binary stanza"

  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "1.2.0" \
    --checksums "${sums_v120}" \
    --tap-url "${tap_url}" \
    --branch "main"

  local count_after_noop
  count_after_noop="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "2" "${count_after_noop}" "idempotent repeat sync"

  local dry_diff="${TEST_TMP_DIR}/dry-diff.txt"
  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "1.2.1" \
    --sha256 "${TEST_SHA2}" \
    --tap-url "${tap_url}" \
    --branch "main" \
    --dry-run >"${dry_diff}"

  assert_contains "${dry_diff}" '+  version "1.2.1"' "dry-run diff version"
  local count_after_dry
  count_after_dry="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "2" "${count_after_dry}" "dry-run does not modify bare repo"

  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "1.2.1" \
    --sha256 "${TEST_SHA2}" \
    --tap-url "${tap_url}" \
    --branch "main"

  local count_after_v121
  count_after_v121="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "3" "${count_after_v121}" "commit count after v1.2.1 update"

  local committed_v121="${TEST_TMP_DIR}/committed-1.2.1.rb"
  git -C "${bare_repo}" show main:Casks/purept.rb >"${committed_v121}"
  ruby -c "${committed_v121}" >/dev/null
  assert_contains "${committed_v121}" 'version "1.2.1"' "updated v1.2.1"
  assert_contains "${committed_v121}" "sha256 \"${TEST_SHA2}\"" \
    "updated sha256"
  assert_not_contains "${committed_v121}" "${PUREPT_BIN_STANZA}" \
    "updated v1.2.1 omits purept binary stanza"

  assert_fails "publishing helper stanzas requires --app" \
    env HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "2.1.0" --sha256 "${TEST_SHA1}" --tap-url "${tap_url}"
  assert_fails "sync 2.1.0 blocked when staged app misses purept-mcp" \
    env HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
      --version "2.1.0" \
      --sha256 "${TEST_SHA1}" \
      --app "${broken_app}" \
      --tap-url "${tap_url}" \
      --branch "main"
  local count_after_blocked
  count_after_blocked="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "3" "${count_after_blocked}" \
    "blocked 2.1.0 sync does not modify bare repo"

  HOMEBREW_TAP_TOKEN="" "${SYNC_SCRIPT}" \
    --version "2.1.0" \
    --sha256 "${TEST_SHA1}" \
    --app "${helper_app}" \
    --tap-url "${tap_url}" \
    --branch "main"

  local count_after_v210
  count_after_v210="$(git -C "${bare_repo}" rev-list --count main)"
  assert_eq "4" "${count_after_v210}" "commit count after v2.1.0 sync"

  local committed_v210="${TEST_TMP_DIR}/committed-2.1.0.rb"
  git -C "${bare_repo}" show main:Casks/purept.rb >"${committed_v210}"
  ruby -c "${committed_v210}" >/dev/null
  assert_contains "${committed_v210}" 'version "2.1.0"' "updated v2.1.0"
  assert_contains "${committed_v210}" "${PUREPT_BIN_STANZA}" \
    "committed v2.1.0 includes purept binary stanza"
  assert_contains "${committed_v210}" "${MCP_BIN_STANZA}" \
    "committed v2.1.0 includes purept-mcp binary stanza"
}

test_sync_pr_mode() {
  echo "==> Testing sync_homebrew_tap.sh --mode pr with stub gh..."
  local bare_repo="${TEST_TMP_DIR}/homebrew-tap-pr.git"
  local seed_work="${TEST_TMP_DIR}/seed-pr-work"
  local tap_url="file://${bare_repo}"

  git init --bare "${bare_repo}" >/dev/null
  git -C "${bare_repo}" symbolic-ref HEAD refs/heads/main

  git clone "${tap_url}" "${seed_work}" >/dev/null 2>&1
  git -C "${seed_work}" config user.name "Test Seed"
  git -C "${seed_work}" config user.email "seed@example.com"
  printf '# homebrew-tap\n' >"${seed_work}/README.md"
  git -C "${seed_work}" add README.md
  git -C "${seed_work}" commit -m "chore: init tap" >/dev/null
  git -C "${seed_work}" push origin HEAD:refs/heads/main >/dev/null 2>&1

  local stub_bin="${TEST_TMP_DIR}/stub-bin"
  local gh_log="${TEST_TMP_DIR}/gh-calls.log"
  local gh_open_count_file="${TEST_TMP_DIR}/gh-open-count"
  mkdir -p "${stub_bin}"
  printf '0\n' >"${gh_open_count_file}"

  cat <<EOF >"${stub_bin}/gh"
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${gh_log}"
if [[ "\${1:-}" == "pr" && "\${2:-}" == "list" ]]; then
  cat "${gh_open_count_file}"
  exit 0
fi
if [[ "\${1:-}" == "pr" && "\${2:-}" == "create" ]]; then
  exit 0
fi
exit 1
EOF
  chmod 755 "${stub_bin}/gh"

  PATH="${stub_bin}:${PATH}" HOMEBREW_TAP_TOKEN="test-token" \
    "${SYNC_SCRIPT}" \
      --version "1.3.0" \
      --sha256 "${TEST_SHA1}" \
      --tap-url "${tap_url}" \
      --branch "main" \
      --mode "pr"

  local pr_cask="${TEST_TMP_DIR}/pr-1.3.0.rb"
  git -C "${bare_repo}" show bump/purept-1.3.0:Casks/purept.rb >"${pr_cask}"
  ruby -c "${pr_cask}" >/dev/null
  assert_contains "${pr_cask}" 'version "1.3.0"' "pr branch v1.3.0"
  assert_contains "${pr_cask}" "sha256 \"${TEST_SHA1}\"" "pr branch sha1"
  assert_not_contains "${pr_cask}" "${PUREPT_BIN_STANZA}" \
    "pr branch v1.3.0 omits purept binary stanza"
  assert_not_contains "${pr_cask}" "${MCP_BIN_STANZA}" \
    "pr branch v1.3.0 omits purept-mcp binary stanza"
  assert_contains "${gh_log}" "pr list " "gh pr list called on create"
  assert_contains "${gh_log}" "pr create " "gh pr create called"

  : >"${gh_log}"
  printf '1\n' >"${gh_open_count_file}"

  PATH="${stub_bin}:${PATH}" HOMEBREW_TAP_TOKEN="test-token" \
    "${SYNC_SCRIPT}" \
      --version "1.3.0" \
      --sha256 "${TEST_SHA2}" \
      --tap-url "${tap_url}" \
      --branch "main" \
      --mode "pr"

  local pr_cask_updated="${TEST_TMP_DIR}/pr-1.3.0-updated.rb"
  git -C "${bare_repo}" show bump/purept-1.3.0:Casks/purept.rb \
    >"${pr_cask_updated}"
  ruby -c "${pr_cask_updated}" >/dev/null
  assert_contains "${pr_cask_updated}" "sha256 \"${TEST_SHA2}\"" \
    "updated pr branch sha2"
  assert_contains "${gh_log}" "pr list " "gh pr list called on update"
  if grep -Fq "pr create " "${gh_log}"; then
    err "FAIL: gh pr create should not run when open PR exists"
    return 1
  fi

  : >"${gh_log}"
  assert_fails "pr mode requires --app for helper stanzas" \
    env PATH="${stub_bin}:${PATH}" HOMEBREW_TAP_TOKEN="test-token" \
      "${SYNC_SCRIPT}" --mode pr --tap-url "${tap_url}" \
        --version "2.1.0" --sha256 "${TEST_SHA1}"
  local bad_pr_app="${TEST_TMP_DIR}/PrMissing.app"
  create_fake_app "${bad_pr_app}" "purept"
  assert_fails "pr mode rejects 2.1.0 staged app missing purept-mcp" \
    env PATH="${stub_bin}:${PATH}" HOMEBREW_TAP_TOKEN="test-token" \
      "${SYNC_SCRIPT}" \
        --version "2.1.0" \
        --sha256 "${TEST_SHA1}" \
        --app "${bad_pr_app}" \
        --tap-url "${tap_url}" \
        --branch "main" \
        --mode "pr"
  assert_fails "blocked pr branch not pushed" \
    git -C "${bare_repo}" rev-parse --verify refs/heads/bump/purept-2.1.0
  if [[ -s "${gh_log}" ]]; then
    err "FAIL: gh should not be called when staged app validation fails"
    return 1
  fi
}

main() {
  trap cleanup EXIT
  TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-tap-test.XXXXXX")"

  test_canonical_cask
  test_render_cask
  test_sync_guards
  test_sync_end_to_end
  test_sync_pr_mode

  echo "✅ All Homebrew Tap tests passed."
}

main "$@"
