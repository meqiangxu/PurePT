#!/usr/bin/env bash
#
# Packages a built PurePT.app bundle into PurePT-<version>-macOS.zip,
# PurePT-<version>.dmg, and SHA256SUMS.txt, with optional Developer ID
# DMG signing and Apple notarization.
#
# Usage:
#   ./Scripts/package_release.sh --app <path> --version <semver> [options]

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

STAGING_DIR=""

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
Usage: $0 --app <path> --version <semver> [options]

Options:
  --app <path>              Path to built PurePT.app bundle (required)
  --version <semver>        Release SemVer string (required)
  --output-dir <dir>        Output directory (default: ./dist)
  --sign-identity <id>      Developer ID identity for DMG signing
  --notarize                Invoke notarize_app.sh on .app and .dmg
  -h, --help                Show this help message
EOF
}

cleanup() {
  if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
    rm -rf "${STAGING_DIR}"
  fi
}

validate_version() {
  local version="$1"
  local pattern='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
  if [[ ! "${version}" =~ ${pattern} ]]; then
    err "Invalid --version '${version}'. Expected SemVer (e.g. 1.0.0)."
    return 1
  fi
}

create_zip_archive() {
  local app_path="$1"
  local zip_path="$2"

  echo "==> Creating ${zip_path}..."
  rm -f "${zip_path}"
  ditto -c -k --sequesterRsrc --keepParent "${app_path}" "${zip_path}"
}

create_dmg_image() {
  local app_path="$1"
  local version="$2"
  local dmg_path="$3"

  STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-dmg.XXXXXX")"
  local app_name
  app_name="$(basename "${app_path}")"

  ditto "${app_path}" "${STAGING_DIR}/${app_name}"
  ln -s /Applications "${STAGING_DIR}/Applications"

  echo "==> Creating ${dmg_path}..."
  rm -f "${dmg_path}"

  local retry_sleep="${PUREPT_HDIUTIL_RETRY_SLEEP_SECONDS:-2}"
  if [[ ! "${retry_sleep}" =~ ^[0-9]+$ ]]; then
    retry_sleep=2
  fi

  local attempt=1
  local max_attempts=3
  local hdiutil_out=""
  local status=0
  while true; do
    status=0
    hdiutil_out="$(
      hdiutil create \
        -volname "PurePT ${version}" \
        -srcfolder "${STAGING_DIR}" \
        -ov \
        -format UDZO \
        "${dmg_path}" 2>&1
    )" || status=$?
    if [[ "${status}" -eq 0 ]]; then
      break
    fi
    if [[ "${attempt}" -lt "${max_attempts}" ]] \
      && [[ "${hdiutil_out}" == *"Resource busy"* ]]; then
      err "hdiutil create hit 'Resource busy' (attempt" \
        "${attempt}/${max_attempts}); retrying..."
      rm -f "${dmg_path}"
      if [[ "${retry_sleep}" -gt 0 ]]; then
        sleep $((attempt * retry_sleep))
      fi
      attempt=$((attempt + 1))
      continue
    fi
    if [[ -n "${hdiutil_out}" ]]; then
      printf '%s\n' "${hdiutil_out}" >&2
    fi
    return "${status}"
  done
}

sign_dmg_if_configured() {
  local dmg_path="$1"
  local sign_identity="$2"

  if [[ -n "${sign_identity}" ]]; then
    echo "==> Signing ${dmg_path}..."
    codesign --force --timestamp --sign "${sign_identity}" "${dmg_path}"
    codesign --verify --verbose=2 "${dmg_path}"
  fi
}

write_checksums() {
  local output_dir="$1"
  local dmg_name="$2"
  local zip_name="$3"

  echo "==> Generating SHA256SUMS.txt..."
  (
    cd "${output_dir}"
    shasum -a 256 "${dmg_name}" "${zip_name}" >SHA256SUMS.txt
  )
}

main() {
  trap cleanup EXIT

  local app_path=""
  local version=""
  local output_dir="${PROJECT_DIR}/dist"
  local sign_identity="${DEVELOPER_ID_APPLICATION:-}"
  local notarize=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --app)
        [[ "$#" -ge 2 ]] || { err "--app requires a value."; exit 2; }
        app_path="$2"
        shift 2
        ;;
      --version)
        [[ "$#" -ge 2 ]] || { err "--version requires a value."; exit 2; }
        version="$2"
        shift 2
        ;;
      --output-dir)
        [[ "$#" -ge 2 ]] || { err "--output-dir requires a value."; exit 2; }
        output_dir="$2"
        shift 2
        ;;
      --sign-identity)
        [[ "$#" -ge 2 ]] || { err "--sign-identity requires a value."; exit 2; }
        sign_identity="$2"
        shift 2
        ;;
      --notarize)
        notarize=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown option: $1"
        usage >&2
        exit 2
        ;;
    esac
  done

  if [[ -z "${app_path}" || -z "${version}" ]]; then
    err "Both --app and --version are required."
    usage >&2
    exit 2
  fi

  app_path="$(strip_trailing_slashes "${app_path}")"

  if [[ ! -d "${app_path}" || "${app_path}" != *.app ]]; then
    err "App bundle not found: ${app_path}"
    exit 1
  fi

  validate_version "${version}"
  mkdir -p "${output_dir}"

  if [[ "${notarize}" -eq 1 ]]; then
    "${SCRIPT_DIR}/notarize_app.sh" --require "${app_path}"
  fi

  local zip_name="PurePT-${version}-macOS.zip"
  local dmg_name="PurePT-${version}.dmg"
  local zip_path="${output_dir}/${zip_name}"
  local dmg_path="${output_dir}/${dmg_name}"

  create_zip_archive "${app_path}" "${zip_path}"
  create_dmg_image "${app_path}" "${version}" "${dmg_path}"
  sign_dmg_if_configured "${dmg_path}" "${sign_identity}"

  if [[ "${notarize}" -eq 1 ]]; then
    "${SCRIPT_DIR}/notarize_app.sh" --require "${dmg_path}"
  fi

  write_checksums "${output_dir}" "${dmg_name}" "${zip_name}"

  echo "✅ Release artifacts created in ${output_dir}:"
  echo "   - ${dmg_name}"
  echo "   - ${zip_name}"
  echo "   - SHA256SUMS.txt"
}

main "$@"
