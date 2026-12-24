#!/usr/bin/env bash
#
# Renders and syntax-validates a Homebrew Cask definition (Casks/purept.rb)
# from a SemVer release version and either a SHA-256 hex digest or a
# SHA256SUMS.txt manifest.
#
# Usage:
#   ./Scripts/render_homebrew_cask.sh --version <semver> \
#     (--sha256 <64-hex> | --checksums <SHA256SUMS.txt>) \
#     [--repo <owner/name>] [--app <path>] [--output <path>]

set -euo pipefail

readonly DEFAULT_REPO="meqiangxu/PurePT"
readonly MIN_HELPER_MAJOR=2
readonly MIN_HELPER_MINOR=1
TEMP_FILE=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 --version <semver> (--sha256 <hex> | --checksums <file>) [options]

Options:
  --version <semver>    Release SemVer without leading v (required)
  --sha256 <64-hex>     SHA-256 hex digest for PurePT-<version>.dmg
  --checksums <file>    Path to SHA256SUMS.txt containing the DMG digest
  --repo <owner/name>   GitHub repository (default: ${DEFAULT_REPO})
  --app <path>          Validate referenced binary stanzas against staged .app
  --output <path>       Write rendered Cask to file (default: stdout)
  -h, --help            Show this help message
EOF
}

cleanup() {
  if [[ -n "${TEMP_FILE}" && -f "${TEMP_FILE}" ]]; then
    rm -f "${TEMP_FILE}"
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

validate_repo() {
  local repo="$1"
  local pattern='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  if [[ ! "${repo}" =~ ${pattern} ]]; then
    err "Invalid --repo '${repo}'. Expected <owner>/<name>."
    return 1
  fi
}

normalize_and_validate_sha256() {
  local raw_sha="$1"
  local normalized
  normalized="$(printf '%s' "${raw_sha}" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "${normalized}" =~ ^[0-9a-f]{64}$ ]]; then
    err "Invalid SHA-256 '${raw_sha}'. Expected 64 hexadecimal characters."
    return 1
  fi
  printf '%s\n' "${normalized}"
}

extract_dmg_sha256() {
  local checksums_file="$1"
  local version="$2"
  local target_dmg="PurePT-${version}.dmg"

  if [[ ! -f "${checksums_file}" ]]; then
    err "Checksums file not found: ${checksums_file}"
    return 1
  fi

  local found_sha=""
  local line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -n "${line}" ]] || continue

    local digest=""
    local file_part=""
    if [[ "${line}" =~ ^([0-9A-Fa-f]+)[[:space:]]+[*]?(.+)$ ]]; then
      digest="${BASH_REMATCH[1]}"
      file_part="${BASH_REMATCH[2]}"
    else
      continue
    fi

    file_part="${file_part#./}"
    if [[ "${file_part}" == "${target_dmg}" ]]; then
      local normalized_digest
      normalized_digest="$(normalize_and_validate_sha256 "${digest}")" || \
        return 1
      if [[ -n "${found_sha}" ]] \
        && [[ "${found_sha}" != "${normalized_digest}" ]]; then
        err "Ambiguous SHA-256 entries for ${target_dmg} in ${checksums_file}."
        return 1
      fi
      found_sha="${normalized_digest}"
    fi
  done <"${checksums_file}"

  if [[ -z "${found_sha}" ]]; then
    err "No checksum entry for ${target_dmg} in ${checksums_file}."
    return 1
  fi

  printf '%s\n' "${found_sha}"
}

strip_trailing_slashes() {
  local path="$1"
  while [[ "${path}" != "/" && "${path}" == */ ]]; do
    path="${path%/}"
  done
  printf '%s\n' "${path}"
}

normalize_uint() {
  local value="$1"
  value="${value#"${value%%[!0]*}"}"
  printf '%s\n' "${value:-0}"
}

uint_ge() {
  local LC_ALL=C
  local a
  local b
  a="$(normalize_uint "$1")"
  b="$(normalize_uint "$2")"
  if (( ${#a} != ${#b} )); then
    (( ${#a} > ${#b} ))
    return
  fi
  [[ "${a}" > "${b}" || "${a}" == "${b}" ]]
}

version_ships_helpers() {
  local version="$1"
  local major
  local minor
  if [[ ! "${version}" =~ ^([0-9]+)\.([0-9]+)\.[0-9]+ ]]; then
    return 1
  fi
  major="$(normalize_uint "${BASH_REMATCH[1]}")"
  minor="$(normalize_uint "${BASH_REMATCH[2]}")"
  if [[ "${major}" == "${MIN_HELPER_MAJOR}" ]]; then
    uint_ge "${minor}" "${MIN_HELPER_MINOR}"
    return
  fi
  uint_ge "${major}" "${MIN_HELPER_MAJOR}"
}

validate_app_binaries() {
  local cask_file="$1"
  local raw_app_path="$2"
  local app_path
  app_path="$(strip_trailing_slashes "${raw_app_path}")"

  if [[ ! -d "${app_path}" || "${app_path}" != *.app ]]; then
    err "Staged app bundle not found: ${app_path}"
    return 1
  fi

  local prefix='#{appdir}/PurePT.app/'
  local re='^[[:space:]]*binary[[:space:]]+"([^"]+)"'
  local line
  local bin_expr
  local rel_path
  local bin_path
  local component

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ${re} ]] || continue
    bin_expr="${BASH_REMATCH[1]}"
    if [[ "${bin_expr}" != "${prefix}"* ]]; then
      err "Unsupported binary stanza path: ${bin_expr}"
      return 1
    fi
    rel_path="${bin_expr#"${prefix}"}"
    if [[ -z "${rel_path}" || "${rel_path}" == /* ]] \
      || [[ "${rel_path}" == ".." || "${rel_path}" == "../"* ]] \
      || [[ "${rel_path}" == *"/.." || "${rel_path}" == *"/../"* ]]; then
      err "Invalid binary stanza relative path: ${rel_path}"
      return 1
    fi
    bin_path="${app_path}/${rel_path}"
    # Packaging preserves links, but their targets may stay on the build Mac.
    component="${bin_path}"
    while [[ "${component}" != "${app_path}" ]]; do
      if [[ -L "${component}" ]]; then
        err "Symlink in staged binary path: ${component}"
        return 1
      fi
      component="${component%/*}"
    done
    if [[ ! -f "${bin_path}" || ! -x "${bin_path}" ]]; then
      err "Referenced binary missing or not executable: ${bin_path}"
      return 1
    fi
  done <"${cask_file}"
}

render_cask_content() {
  local version="$1"
  local sha256="$2"
  local repo="$3"
  local output_path="$4"
  local app_path="$5"

  if ! command -v ruby >/dev/null 2>&1; then
    err "'ruby' is required to syntax-check the rendered Cask."
    return 1
  fi

  local dl_prefix="https://github.com/${repo}/releases/download"
  local url_val="${dl_prefix}/v#{version}/PurePT-#{version}.dmg"
  local desc_val="Native macOS Private Tracker client"
  desc_val="${desc_val} for Transmission and qBittorrent"
  local group_path="~/Library/Group Containers/*group.com.purept.shared"
  local state_path="~/Library/Saved Application State"
  state_path="${state_path}/com.purept.app.savedState"
  local helper_prefix='#{appdir}/PurePT.app/Contents/Helpers'

  TEMP_FILE="$(mktemp "${TMPDIR:-/tmp}/purept-cask.XXXXXX")"
  cat <<EOF >"${TEMP_FILE}"
cask "purept" do
  version "${version}"
  sha256 "${sha256}"

  url "${url_val}"
  name "PurePT"
  desc "${desc_val}"
  homepage "https://github.com/${repo}"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64
  depends_on formula: "transmission-cli"

  app "PurePT.app"
EOF

  if version_ships_helpers "${version}"; then
    cat <<EOF >>"${TEMP_FILE}"
  binary "${helper_prefix}/purept"
  binary "${helper_prefix}/purept-mcp"
EOF
  fi

  cat <<EOF >>"${TEMP_FILE}"

  zap trash: [
    "~/Library/Application Support/PurePT",
    "~/Library/Caches/com.purept.app",
    "${group_path}",
    "~/Library/HTTPStorages/com.purept.app",
    "~/Library/Preferences/com.purept.app.plist",
    "${state_path}",
  ]

  caveats <<~EOS
    PurePT connects to Transmission (JSON-RPC) and qBittorrent (WebUI API v2).
    To start a local transmission-daemon on this Mac, run:
      brew services start transmission-cli
  EOS
end
EOF

  if ! ruby -c "${TEMP_FILE}" >/dev/null; then
    err "Rendered Cask failed Ruby syntax validation."
    return 1
  fi

  if [[ -n "${app_path}" ]]; then
    validate_app_binaries "${TEMP_FILE}" "${app_path}"
  fi

  chmod 644 "${TEMP_FILE}"
  if [[ -n "${output_path}" ]]; then
    mkdir -p "$(dirname "${output_path}")"
    mv "${TEMP_FILE}" "${output_path}"
    TEMP_FILE=""
  else
    cat "${TEMP_FILE}"
  fi
}

main() {
  trap cleanup EXIT

  local version=""
  local raw_sha256=""
  local checksums_file=""
  local repo="${DEFAULT_REPO}"
  local app_path=""
  local output_path=""

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --version)
        [[ "$#" -ge 2 ]] || { err "--version requires a value."; exit 2; }
        version="$2"
        shift 2
        ;;
      --sha256)
        [[ "$#" -ge 2 ]] || { err "--sha256 requires a value."; exit 2; }
        raw_sha256="$2"
        shift 2
        ;;
      --checksums)
        [[ "$#" -ge 2 ]] || { err "--checksums requires a value."; exit 2; }
        checksums_file="$2"
        shift 2
        ;;
      --repo)
        [[ "$#" -ge 2 ]] || { err "--repo requires a value."; exit 2; }
        repo="$2"
        shift 2
        ;;
      --app)
        if [[ "$#" -lt 2 || -z "$2" ]]; then
          err "--app requires a non-empty value."
          exit 2
        fi
        app_path="$2"
        shift 2
        ;;
      --output)
        [[ "$#" -ge 2 ]] || { err "--output requires a value."; exit 2; }
        output_path="$2"
        shift 2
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

  if [[ -z "${version}" ]]; then
    err "--version is required."
    usage >&2
    exit 2
  fi

  if [[ -n "${raw_sha256}" && -n "${checksums_file}" ]]; then
    err "Pass only one of --sha256 or --checksums, not both."
    usage >&2
    exit 2
  fi

  if [[ -z "${raw_sha256}" && -z "${checksums_file}" ]]; then
    err "One of --sha256 or --checksums is required."
    usage >&2
    exit 2
  fi

  validate_version "${version}"
  validate_repo "${repo}"

  local resolved_sha256
  if [[ -n "${raw_sha256}" ]]; then
    resolved_sha256="$(normalize_and_validate_sha256 "${raw_sha256}")"
  else
    resolved_sha256="$(extract_dmg_sha256 "${checksums_file}" "${version}")"
  fi

  render_cask_content "${version}" "${resolved_sha256}" "${repo}" \
    "${output_path}" "${app_path}"
}

main "$@"
