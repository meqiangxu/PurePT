#!/usr/bin/env bash
#
# Downloads, SHA-256 verifies, and extracts macOS qbittorrent.app for live
# qBittorrent integration tests. Prints the resolved binary path to stdout.
#
# Usage:
#   ./Scripts/install_qbittorrent.sh [options]
#
# Options:
#   --dest-dir <dir>    Directory to install qbittorrent.app
#                       (default: /Applications)
#   --cache-dmg <path>  Optional path to reuse/store the verified DMG
#   --version <ver>     qBittorrent release version (default: 5.2.2)
#   --sha256 <hex>      Expected DMG SHA-256 checksum
#   -h, --help          Show this help message

set -euo pipefail

readonly DEFAULT_QBT_VERSION="5.2.2"
readonly DEFAULT_QBT_SHA256=\
"4d6eec9ffd932cd64d35d3fa3df85932bf397457461a69cebcde6d5b737ae5e4"
readonly QBT_RELEASE_BASE="https://github.com/qbittorrent/qBittorrent/releases"

MOUNT_POINT=""
TEMP_WORK_DIR=""
STAGING_DIR=""
TARGET_APP=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [options]

Downloads, SHA-256 verifies, and installs macOS qbittorrent.app, then prints
the path to Contents/MacOS/qbittorrent on stdout.

Options:
  --dest-dir <dir>    Directory to install qbittorrent.app
                      (default: /Applications)
  --cache-dmg <path>  Optional path to reuse/store the verified DMG
  --version <ver>     qBittorrent version (default: ${DEFAULT_QBT_VERSION})
  --sha256 <hex>      Expected DMG SHA-256 checksum (required if --version
                      is overridden)
  -h, --help          Show this help message
EOF
}

cleanup() {
  if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
    local previous="${STAGING_DIR}/previous.app"
    if [[ -e "${previous}" || -L "${previous}" ]]; then
      if [[ ! -e "${TARGET_APP}" && ! -L "${TARGET_APP}" ]]; then
        mv "${previous}" "${TARGET_APP}" || err "Backup left at ${previous}"
      fi
    fi
    if [[ ! -e "${previous}" && ! -L "${previous}" ]]; then
      rm -rf "${STAGING_DIR}"
    fi
  fi
  if [[ -n "${MOUNT_POINT}" && -d "${MOUNT_POINT}" ]]; then
    hdiutil detach "${MOUNT_POINT}" -force >/dev/null 2>&1 || true
  fi
  if [[ -n "${TEMP_WORK_DIR}" && -d "${TEMP_WORK_DIR}" ]]; then
    rm -rf "${TEMP_WORK_DIR}"
  fi
}

verify_sha256() {
  local file_path="$1"
  local expected_sha="$2"
  printf '%s  %s\n' "${expected_sha}" "${file_path}" \
    | shasum -a 256 -c - >/dev/null 2>&1
}

download_verified_dmg() {
  local dmg_url="$1"
  local expected_sha="$2"
  local target_dmg="$3"

  local target_dir
  target_dir="$(dirname "${target_dmg}")"
  mkdir -p "${target_dir}"

  if [[ -f "${target_dmg}" ]]; then
    if verify_sha256 "${target_dmg}" "${expected_sha}"; then
      echo "==> Reusing verified cached DMG: ${target_dmg}" >&2
      return 0
    fi
    err "Cached DMG failed SHA-256 check; re-downloading: ${target_dmg}"
  fi

  local partial_dmg="${target_dmg}.download.$$"
  echo "==> Downloading ${dmg_url}..." >&2
  if ! curl -fsSL --retry 3 --retry-delay 2 "${dmg_url}" -o "${partial_dmg}"
  then
    rm -f "${partial_dmg}"
    err "Failed to download qBittorrent DMG from ${dmg_url}."
    return 1
  fi

  if ! verify_sha256 "${partial_dmg}" "${expected_sha}"; then
    rm -f "${partial_dmg}"
    err "Downloaded DMG failed SHA-256 verification (expected ${expected_sha})."
    return 1
  fi

  mv -f "${partial_dmg}" "${target_dmg}"
}

main() {
  local dest_dir="/Applications"
  local cache_dmg=""
  local version="${DEFAULT_QBT_VERSION}"
  local sha256=""
  local version_overridden=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --dest-dir)
        [[ "$#" -ge 2 ]] || { err "--dest-dir requires a value."; exit 2; }
        dest_dir="$2"
        shift 2
        ;;
      --cache-dmg)
        [[ "$#" -ge 2 ]] || { err "--cache-dmg requires a value."; exit 2; }
        cache_dmg="$2"
        shift 2
        ;;
      --version)
        [[ "$#" -ge 2 ]] || { err "--version requires a value."; exit 2; }
        version="$2"
        version_overridden=1
        shift 2
        ;;
      --sha256)
        [[ "$#" -ge 2 ]] || { err "--sha256 requires a value."; exit 2; }
        sha256="$2"
        shift 2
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

  if [[ -z "${sha256}" ]]; then
    if [[ "${version_overridden}" -eq 1 \
      && "${version}" != "${DEFAULT_QBT_VERSION}" ]]; then
      err "--sha256 is required when overriding --version."
      exit 2
    fi
    sha256="${DEFAULT_QBT_SHA256}"
  fi

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  TEMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-qbt-install.XXXXXX")"
  MOUNT_POINT="${TEMP_WORK_DIR}/mnt"
  mkdir -p "${MOUNT_POINT}" "${dest_dir}"
  dest_dir="$(CDPATH= cd -- "${dest_dir}" && pwd -P)"

  local dmg_path="${cache_dmg}"
  if [[ -z "${dmg_path}" ]]; then
    dmg_path="${TEMP_WORK_DIR}/qbittorrent-${version}.dmg"
  fi

  local dmg_url
  dmg_url="${QBT_RELEASE_BASE}/download/release-${version}/"
  dmg_url+="qbittorrent-${version}.dmg"
  download_verified_dmg "${dmg_url}" "${sha256}" "${dmg_path}"

  hdiutil attach "${dmg_path}" -nobrowse -readonly \
    -mountpoint "${MOUNT_POINT}" >/dev/null

  local source_app="${MOUNT_POINT}/qbittorrent.app"
  if [[ ! -d "${source_app}" ]]; then
    err "Expected qbittorrent.app not found in mounted DMG."
    return 1
  fi

  STAGING_DIR="$(mktemp -d "${dest_dir}/.purept-qbt.XXXXXX")"
  TARGET_APP="${dest_dir}/qbittorrent.app"
  local staging_app="${STAGING_DIR}/new.app"
  local binary="Contents/MacOS/qbittorrent"
  cp -R "${source_app}" "${staging_app}"
  if [[ ! -f "${staging_app}/${binary}" || ! -x "${staging_app}/${binary}" ]]
  then
    err "Staged qBittorrent binary is missing or not executable."
    return 1
  fi
  xattr -dr com.apple.quarantine "${staging_app}" 2>/dev/null || true

  # Keep the previous bundle on the same volume for rollback on failure.
  if [[ -e "${TARGET_APP}" || -L "${TARGET_APP}" ]]; then
    mv "${TARGET_APP}" "${STAGING_DIR}/previous.app"
  fi
  mv "${staging_app}" "${TARGET_APP}"
  if ! rm -rf "${STAGING_DIR}/previous.app"; then
    err "Could not remove backup at ${STAGING_DIR}/previous.app"
  fi
  local qbt_bin="${TARGET_APP}/${binary}"
  printf '%s\n' "${qbt_bin}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
