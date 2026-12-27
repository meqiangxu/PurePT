#!/usr/bin/env bash
#
# Signs a macOS release archive with Sparkle 2 EdDSA and generates appcast.xml,
# or derives the 32-byte base64 SUPublicEDKey from SPARKLE_EDDSA_PRIVATE_KEY.
#
# Usage:
#   ./Scripts/generate_appcast.sh --print-public-key
#   ./Scripts/generate_appcast.sh --archive <zip> --version <ver> \
#     --build <num> [options]

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly DEFAULT_REPO="meqiangxu/PurePT"
readonly DEFAULT_MIN_MACOS="14.0"

WORK_TMP_DIR=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

cleanup() {
  if [[ -n "${WORK_TMP_DIR}" && -d "${WORK_TMP_DIR}" ]]; then
    rm -rf "${WORK_TMP_DIR}"
  fi
}

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --archive <path>            Release archive (.zip or .dmg) to sign
  --version <semver>          Short version string (CFBundleShortVersionString)
  --build <num>               Numeric build version (CFBundleVersion)
  --repo <owner/name>         GitHub repo (default: ${DEFAULT_REPO})
  --download-url <https>      Override enclosure HTTPS download URL
  --release-notes-url <https> Override sparkle:releaseNotesLink HTTPS URL
  --min-macos <ver>           Min macOS version (default: ${DEFAULT_MIN_MACOS})
  --output <path>             Output appcast.xml path
  --sign-update-bin <path>    Path to Sparkle sign_update binary
  --ed-signature <base64>     Pre-computed 64-byte base64 EdDSA signature
  --print-public-key          Print 32-byte base64 SUPublicEDKey from stdin/env
  --require-signing           Fail if SPARKLE_EDDSA_PRIVATE_KEY is unset
  -h, --help                  Show this help message
EOF
}

validate_version() {
  local version="$1"
  local pattern='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
  if [[ ! "${version}" =~ ${pattern} ]]; then
    err "Invalid --version '${version}'. Expected SemVer (e.g. 1.2.0)."
    return 1
  fi
}

validate_build_number() {
  local build_number="$1"
  local pattern='^[0-9]+(\.[0-9]+)*$'
  if [[ ! "${build_number}" =~ ${pattern} ]]; then
    err "Invalid --build '${build_number}'. Expected numeric build version."
    return 1
  fi
}

validate_repo() {
  local repo="$1"
  local pattern='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  if [[ ! "${repo}" =~ ${pattern} ]]; then
    err "Invalid --repo '${repo}'. Expected owner/name."
    return 1
  fi
}

validate_https_url() {
  local label="$1"
  local url="$2"
  local pattern='^https://[^/:@[:space:]?#]+(:443)?(/.*)?$'
  if [[ -z "${url}" ]] || printf '%s' "${url}" | LC_ALL=C grep -q '[[:cntrl:]]'
  then
    err "Invalid ${label}: contains control characters or is empty."
    return 1
  fi
  if [[ ! "${url}" =~ ${pattern} ]]; then
    err "Invalid ${label} '${url}'. Must be a valid https:// URL."
    return 1
  fi
}

validate_base64_length() {
  local label="$1"
  local encoded="$2"
  local expected_bytes="$3"
  local pattern='^[A-Za-z0-9+/]+=*$'
  if [[ ! "${encoded}" =~ ${pattern} ]]; then
    err "Invalid ${label}: malformed base64."
    return 1
  fi
  local decoded_bytes
  if ! decoded_bytes="$(
    printf '%s' "${encoded}" | base64 --decode 2>/dev/null | wc -c | tr -d ' '
  )"; then
    err "Invalid ${label}: failed to decode base64."
    return 1
  fi
  if [[ "${decoded_bytes}" -ne "${expected_bytes}" ]]; then
    err "Invalid ${label}: expected ${expected_bytes} bytes, got" \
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

resolve_sign_update_bin() {
  local explicit_bin="$1"
  if [[ -n "${explicit_bin}" ]]; then
    if [[ ! -x "${explicit_bin}" ]]; then
      err "Specified --sign-update-bin is not executable: ${explicit_bin}"
      return 1
    fi
    printf '%s\n' "${explicit_bin}"
    return 0
  fi

  local found=""
  local artifacts_dir="${PROJECT_DIR}/.build/artifacts"
  if [[ -d "${artifacts_dir}" ]]; then
    local rel=""
    rel="$(
      CDPATH="" cd "${artifacts_dir}" && find . -maxdepth 5 -type f \
        -path "*/bin/sign_update" ! -path "*/old_dsa_scripts/*" \
        -perm -111 2>/dev/null | LC_ALL=C sort | head -n 1 || true
    )"
    if [[ -n "${rel}" ]]; then
      found="${artifacts_dir}/${rel#./}"
    fi
  fi
  if [[ -n "${found}" && -x "${found}" ]]; then
    printf '%s\n' "${found}"
    return 0
  fi
  return 1
}

run_cryptokit_helper() {
  local mode="$1"
  local extra_arg="${2:-}"
  local swift_src="${WORK_TMP_DIR}/eddsa_helper.swift"

  cat <<'SWIFT' >"${swift_src}"
import CryptoKit
import Foundation

enum HelperError: Error, CustomStringConvertible {
  case invalidArguments
  case missingPrivateKey
  case invalidBase64Key
  case unsupportedKeyLength(Int)
  case signatureSelfCheckFailed

  var description: String {
    switch self {
    case .invalidArguments:
      return "Invalid arguments to EdDSA helper."
    case .missingPrivateKey:
      return "SPARKLE_EDDSA_PRIVATE_KEY is empty."
    case .invalidBase64Key:
      return "SPARKLE_EDDSA_PRIVATE_KEY is not valid base64."
    case .unsupportedKeyLength(let count):
      return "Expected 32-byte Ed25519 seed when sign_update is absent "
        + "(got \(count) bytes)."
    case .signatureSelfCheckFailed:
      return "Generated EdDSA signature failed verification."
    }
  }
}

func readPrivateKeyBase64FromStdin() throws -> Data {
  var lines: [String] = []
  while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      lines.append(trimmed)
    }
  }
  let joined = lines.joined()
  guard !joined.isEmpty else {
    throw HelperError.missingPrivateKey
  }
  guard let decoded = Data(base64Encoded: joined) else {
    throw HelperError.invalidBase64Key
  }
  return decoded
}

let args = CommandLine.arguments
guard args.count >= 2 else {
  throw HelperError.invalidArguments
}

let keyData = try readPrivateKeyBase64FromStdin()

switch args[1] {
case "--public-key":
  let allowLegacy96 = args.contains("--allow-legacy-96")
  if keyData.count == 32 {
    let privateKey = try Curve25519.Signing.PrivateKey(
      rawRepresentation: keyData
    )
    print(privateKey.publicKey.rawRepresentation.base64EncodedString())
  } else if allowLegacy96 && keyData.count == 96 {
    let publicKeyData = Data(keyData.suffix(32))
    let publicKey = try Curve25519.Signing.PublicKey(
      rawRepresentation: publicKeyData
    )
    print(publicKey.rawRepresentation.base64EncodedString())
  } else {
    throw HelperError.unsupportedKeyLength(keyData.count)
  }

case "--sign":
  guard args.count == 3 else {
    throw HelperError.invalidArguments
  }
  guard keyData.count == 32 else {
    throw HelperError.unsupportedKeyLength(keyData.count)
  }
  let privateKey = try Curve25519.Signing.PrivateKey(
    rawRepresentation: keyData
  )
  let archiveURL = URL(fileURLWithPath: args[2])
  let archiveData = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
  let signature = try privateKey.signature(for: archiveData)
  guard
    privateKey.publicKey.isValidSignature(signature, for: archiveData)
  else {
    throw HelperError.signatureSelfCheckFailed
  }
  print(signature.base64EncodedString())

default:
  throw HelperError.invalidArguments
}
SWIFT

  if [[ "${mode}" == "--public-key" ]]; then
    if [[ -n "${extra_arg}" ]]; then
      printf '%s\n' "${SPARKLE_EDDSA_PRIVATE_KEY}" | swift "${swift_src}" \
        --public-key "${extra_arg}"
    else
      printf '%s\n' "${SPARKLE_EDDSA_PRIVATE_KEY}" | swift "${swift_src}" \
        --public-key
    fi
  else
    printf '%s\n' "${SPARKLE_EDDSA_PRIVATE_KEY}" | swift "${swift_src}" \
      --sign "${extra_arg}"
  fi
}

sign_archive() {
  local archive="$1"
  local sign_update_bin="$2"
  local raw_sig=""

  if [[ -n "${sign_update_bin}" ]]; then
    raw_sig="$(
      printf '%s\n' "${SPARKLE_EDDSA_PRIVATE_KEY}" \
        | "${sign_update_bin}" -p --ed-key-file - "${archive}"
    )"
  else
    raw_sig="$(run_cryptokit_helper --sign "${archive}")"
  fi

  local cleaned_sig
  cleaned_sig="$(printf '%s' "${raw_sig}" | tr -d '[:space:]')"
  validate_base64_length "EdDSA signature" "${cleaned_sig}" 64
  printf '%s\n' "${cleaned_sig}"
}

write_appcast_xml() {
  local output_path="$1"
  local version="$2"
  local build_number="$3"
  local download_url="$4"
  local release_notes_url="$5"
  local min_macos="$6"
  local archive_length="$7"
  local ed_signature="$8"
  local pub_date="$9"

  local esc_version esc_build esc_dl esc_notes esc_min esc_sig esc_date
  esc_version="$(xml_escape "${version}")"
  esc_build="$(xml_escape "${build_number}")"
  esc_dl="$(xml_escape "${download_url}")"
  esc_notes="$(xml_escape "${release_notes_url}")"
  esc_min="$(xml_escape "${min_macos}")"
  esc_sig="$(xml_escape "${ed_signature}")"
  esc_date="$(xml_escape "${pub_date}")"

  local staged_xml="${WORK_TMP_DIR}/appcast.xml"
  cat <<XML >"${staged_xml}"
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0"
  xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"
  xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>PurePT Updates</title>
    <link>${esc_notes}</link>
    <description>Signed software updates for PurePT.</description>
    <language>en</language>
    <item>
      <title>PurePT ${esc_version}</title>
      <pubDate>${esc_date}</pubDate>
      <sparkle:version>${esc_build}</sparkle:version>
      <sparkle:shortVersionString>${esc_version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${esc_min}</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>${esc_notes}</sparkle:releaseNotesLink>
      <enclosure
        url="${esc_dl}"
        length="${archive_length}"
        type="application/octet-stream"
        sparkle:edSignature="${esc_sig}" />
    </item>
  </channel>
</rss>
XML

  if command -v xmllint >/dev/null 2>&1; then
    xmllint --noout "${staged_xml}"
  fi

  mkdir -p "$(dirname "${output_path}")"
  cp "${staged_xml}" "${output_path}"
}

main() {
  trap cleanup EXIT
  WORK_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-appcast.XXXXXX")"

  local archive=""
  local version=""
  local build_number=""
  local repo="${DEFAULT_REPO}"
  local download_url=""
  local release_notes_url=""
  local min_macos="${DEFAULT_MIN_MACOS}"
  local output_path=""
  local sign_update_bin=""
  local ed_signature=""
  local print_public_key=0
  local require_signing=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --archive)
        [[ "$#" -ge 2 ]] || { err "--archive requires a value."; exit 2; }
        archive="$2"
        shift 2
        ;;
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
      --repo)
        [[ "$#" -ge 2 ]] || { err "--repo requires a value."; exit 2; }
        repo="$2"
        shift 2
        ;;
      --download-url)
        [[ "$#" -ge 2 ]] || { err "--download-url requires a value."; exit 2; }
        download_url="$2"
        shift 2
        ;;
      --release-notes-url)
        [[ "$#" -ge 2 ]] || {
          err "--release-notes-url requires a value."
          exit 2
        }
        release_notes_url="$2"
        shift 2
        ;;
      --min-macos)
        [[ "$#" -ge 2 ]] || { err "--min-macos requires a value."; exit 2; }
        min_macos="$2"
        shift 2
        ;;
      --output)
        [[ "$#" -ge 2 ]] || { err "--output requires a value."; exit 2; }
        output_path="$2"
        shift 2
        ;;
      --sign-update-bin)
        [[ "$#" -ge 2 ]] || {
          err "--sign-update-bin requires a value."
          exit 2
        }
        sign_update_bin="$2"
        shift 2
        ;;
      --ed-signature)
        [[ "$#" -ge 2 ]] || { err "--ed-signature requires a value."; exit 2; }
        ed_signature="$2"
        shift 2
        ;;
      --print-public-key)
        print_public_key=1
        shift
        ;;
      --require-signing)
        require_signing=1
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

  if [[ "${print_public_key}" -eq 1 ]]; then
    if [[ -z "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]]; then
      err "SPARKLE_EDDSA_PRIVATE_KEY must be set for --print-public-key."
      exit 1
    fi
    local allow_legacy_flag=""
    if resolve_sign_update_bin "${sign_update_bin}" >/dev/null 2>&1; then
      allow_legacy_flag="--allow-legacy-96"
    elif [[ -n "${sign_update_bin}" ]]; then
      exit 1
    fi
    local pub_key
    pub_key="$(
      run_cryptokit_helper --public-key "${allow_legacy_flag}" \
        | tr -d '[:space:]'
    )"
    validate_base64_length "derived SUPublicEDKey" "${pub_key}" 32
    printf '%s\n' "${pub_key}"
    exit 0
  fi

  if [[ -z "${archive}" || -z "${version}" || -z "${build_number}" ]]; then
    err "--archive, --version, and --build are required."
    usage >&2
    exit 2
  fi

  if [[ ! -s "${archive}" ]]; then
    err "Archive not found or empty: ${archive}"
    exit 1
  fi

  validate_version "${version}"
  validate_build_number "${build_number}"
  validate_repo "${repo}"

  local archive_basename
  archive_basename="$(basename "${archive}")"
  if [[ -z "${download_url}" ]]; then
    download_url="https://github.com/${repo}/releases/download"
    download_url="${download_url}/v${version}/${archive_basename}"
  fi
  if [[ -z "${release_notes_url}" ]]; then
    release_notes_url="https://github.com/${repo}/releases/tag/v${version}"
  fi
  if [[ -z "${output_path}" ]]; then
    output_path="$(dirname "${archive}")/appcast.xml"
  fi

  validate_https_url "--download-url" "${download_url}"
  validate_https_url "--release-notes-url" "${release_notes_url}"

  if [[ -n "${ed_signature}" ]]; then
    ed_signature="$(printf '%s' "${ed_signature}" | tr -d '[:space:]')"
    validate_base64_length "EdDSA signature" "${ed_signature}" 64
  else
    if [[ -z "${SPARKLE_EDDSA_PRIVATE_KEY:-}" ]]; then
      if [[ "${require_signing}" -eq 1 ]]; then
        err "SPARKLE_EDDSA_PRIVATE_KEY is required when --require-signing" \
          "is set."
        exit 1
      fi
      echo "Sparkle EdDSA signing skipped" \
        "(SPARKLE_EDDSA_PRIVATE_KEY not set)."
      exit 0
    fi
    local resolved_bin=""
    if resolved_bin="$(resolve_sign_update_bin "${sign_update_bin}")"; then
      sign_update_bin="${resolved_bin}"
    elif [[ -n "${sign_update_bin}" ]]; then
      exit 1
    fi
    ed_signature="$(sign_archive "${archive}" "${sign_update_bin}")"
  fi

  local archive_length pub_date
  archive_length="$(stat -f '%z' "${archive}")"
  pub_date="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

  write_appcast_xml \
    "${output_path}" \
    "${version}" \
    "${build_number}" \
    "${download_url}" \
    "${release_notes_url}" \
    "${min_macos}" \
    "${archive_length}" \
    "${ed_signature}" \
    "${pub_date}"

  echo "✅ Generated Sparkle appcast: ${output_path}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
