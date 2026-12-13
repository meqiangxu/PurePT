#!/usr/bin/env bash
#
# Submits a signed macOS .app bundle or .dmg to Apple's notarization service,
# staples the ticket, and validates Gatekeeper assessment.
#
# Usage:
#   ./Scripts/notarize_app.sh [--require] <path-to-app-or-dmg>

set -euo pipefail

TEMP_WORK_DIR=""
TEMP_KEY_FILE=""
NOTARY_KEY_FILE=""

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

validate_notary_env() {
  if [[ -n "${APPLE_NOTARY_KEY_PATH:-}" \
    && ! -f "${APPLE_NOTARY_KEY_PATH}" ]]; then
    err "APPLE_NOTARY_KEY_PATH does not exist: ${APPLE_NOTARY_KEY_PATH}"
    return 1
  fi
}

usage() {
  cat <<EOF
Usage: $0 [--require] <path-to-app-or-dmg>

Options:
  --require    Fail with exit code 1 if notarization credentials are absent
  -h, --help   Show this help message
EOF
}

cleanup() {
  if [[ -n "${TEMP_KEY_FILE}" && -f "${TEMP_KEY_FILE}" ]]; then
    rm -f "${TEMP_KEY_FILE}"
  fi
  if [[ -n "${TEMP_WORK_DIR}" && -d "${TEMP_WORK_DIR}" ]]; then
    rm -rf "${TEMP_WORK_DIR}"
  fi
}

has_api_key_credentials() {
  [[ -n "${APPLE_NOTARY_KEY_ID:-}" && -n "${APPLE_NOTARY_ISSUER_ID:-}" ]] || \
    return 1
  if [[ -n "${APPLE_NOTARY_KEY_PATH:-}" \
    && -f "${APPLE_NOTARY_KEY_PATH}" ]]; then
    return 0
  fi
  [[ -n "${APPLE_NOTARY_KEY_BASE64:-}" ]]
}

has_apple_id_credentials() {
  [[ -n "${APPLE_ID:-}" \
    && -n "${APPLE_TEAM_ID:-}" \
    && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]
}

has_keychain_profile() {
  [[ -n "${APPLE_NOTARY_KEYCHAIN_PROFILE:-}" ]]
}

decode_api_key_if_needed() {
  if [[ -n "${APPLE_NOTARY_KEY_PATH:-}" \
    && -f "${APPLE_NOTARY_KEY_PATH}" ]]; then
    NOTARY_KEY_FILE="${APPLE_NOTARY_KEY_PATH}"
    return 0
  fi

  local old_umask
  old_umask="$(umask)"
  umask 077
  TEMP_KEY_FILE="$(mktemp "${TMPDIR:-/tmp}/purept-notary-key.XXXXXX")"
  printf '%s' "${APPLE_NOTARY_KEY_BASE64}" | base64 --decode >"${TEMP_KEY_FILE}"
  chmod 600 "${TEMP_KEY_FILE}"
  umask "${old_umask}"
  NOTARY_KEY_FILE="${TEMP_KEY_FILE}"
}

submit_and_wait() {
  local artifact_path="$1"

  if has_api_key_credentials; then
    decode_api_key_if_needed
    xcrun notarytool submit "${artifact_path}" \
      --key "${NOTARY_KEY_FILE}" \
      --key-id "${APPLE_NOTARY_KEY_ID}" \
      --issuer "${APPLE_NOTARY_ISSUER_ID}" \
      --wait
    return 0
  fi

  if has_apple_id_credentials; then
    xcrun notarytool submit "${artifact_path}" \
      --apple-id "${APPLE_ID}" \
      --team-id "${APPLE_TEAM_ID}" \
      --password "${APPLE_APP_SPECIFIC_PASSWORD}" \
      --wait
    return 0
  fi

  if has_keychain_profile; then
    xcrun notarytool submit "${artifact_path}" \
      --keychain-profile "${APPLE_NOTARY_KEYCHAIN_PROFILE}" \
      --wait
    return 0
  fi

  return 1
}

notarize_app_bundle() {
  local app_path="$1"
  TEMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-notary.XXXXXX")"
  local submit_zip="${TEMP_WORK_DIR}/PurePT-notary.zip"

  echo "==> Archiving ${app_path} for notarization..."
  ditto -c -k --sequesterRsrc --keepParent "${app_path}" "${submit_zip}"

  echo "==> Submitting app bundle to Apple notary service..."
  submit_and_wait "${submit_zip}"

  echo "==> Stapling and validating ${app_path}..."
  xcrun stapler staple "${app_path}"
  xcrun stapler validate "${app_path}"
  spctl --assess --type execute --verbose=2 "${app_path}"
}

notarize_dmg_image() {
  local dmg_path="$1"

  echo "==> Submitting DMG to Apple notary service..."
  submit_and_wait "${dmg_path}"

  echo "==> Stapling and validating ${dmg_path}..."
  xcrun stapler staple "${dmg_path}"
  xcrun stapler validate "${dmg_path}"
}

main() {
  trap cleanup EXIT

  local require_creds=0
  local target_path=""

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --require)
        require_creds=1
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
        if [[ -n "${target_path}" ]]; then
          err "Unexpected extra argument: $1"
          usage >&2
          exit 2
        fi
        target_path="$1"
        shift
        ;;
    esac
  done

  if [[ -z "${target_path}" ]]; then
    err "Missing target .app or .dmg path."
    usage >&2
    exit 2
  fi

  target_path="$(strip_trailing_slashes "${target_path}")"

  if [[ ! -e "${target_path}" ]]; then
    err "Target does not exist: ${target_path}"
    exit 1
  fi

  validate_notary_env

  if ! has_api_key_credentials \
    && ! has_apple_id_credentials \
    && ! has_keychain_profile; then
    if [[ "${require_creds}" -eq 1 ]]; then
      err "Notarization credentials not configured and --require was set."
      exit 1
    fi
    echo "==> Notarization skipped (no Apple notary credentials configured)."
    exit 0
  fi

  if [[ "${target_path}" == *.app && -d "${target_path}" ]]; then
    notarize_app_bundle "${target_path}"
  elif [[ "${target_path}" == *.dmg && -f "${target_path}" ]]; then
    notarize_dmg_image "${target_path}"
  else
    err "Unsupported target (expected .app or .dmg): ${target_path}"
    exit 1
  fi

  echo "✅ Notarization complete: ${target_path}"
}

main "$@"
