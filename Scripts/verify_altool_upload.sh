#!/usr/bin/env bash
# Verifies xcrun altool --upload-app exit status and output fail-closed.
# Xcode 26.3 altool can exit 0 while emitting an ERROR line (e.g. missing
# App Store Connect app record), so both exit code and output are checked.

set -euo pipefail

readonly ERROR_PATTERN='(^|[[:space:]])ERROR:|\*\*\* Error:'
readonly SUCCESS_PATTERN='UPLOAD SUCCEEDED with no errors|No errors uploading'
readonly DELIVERY_PATTERN='^Delivery UUID:[[:space:]]*[^[:space:]]+'

err() {
  echo "Error: $*" >&2
}

usage() {
  cat <<'EOF'
Usage: Scripts/verify_altool_upload.sh --exit-code <int> --log <path>

Fails closed unless altool exited 0, emitted no error lines, printed an
explicit zero-error success marker, and included a Delivery UUID when
reporting UPLOAD SUCCEEDED.
EOF
}

verify_upload() {
  local exit_code="$1"
  local log_file="$2"

  if [[ ! "${exit_code}" =~ ^[0-9]+$ ]]; then
    err "Invalid --exit-code value: '${exit_code}'."
    return 1
  fi
  if [[ ! -r "${log_file}" ]]; then
    err "altool log file is missing or unreadable: '${log_file}'."
    return 1
  fi
  if ((exit_code != 0)); then
    err "xcrun altool exited with status ${exit_code}."
    return 1
  fi
  if grep -Eq "${ERROR_PATTERN}" "${log_file}"; then
    err "xcrun altool reported an error in upload output."
    return 1
  fi
  if ! grep -Eq "${SUCCESS_PATTERN}" "${log_file}"; then
    err "xcrun altool output did not confirm a successful upload."
    return 1
  fi
  if grep -q 'UPLOAD SUCCEEDED' "${log_file}"; then
    if ! grep -Eq "${DELIVERY_PATTERN}" "${log_file}"; then
      err "xcrun altool reported UPLOAD SUCCEEDED without a Delivery UUID."
      return 1
    fi
  fi
}

main() {
  local exit_code=""
  local log_file=""

  while (($# > 0)); do
    case "$1" in
      --exit-code)
        shift
        if (($# == 0)); then
          err "--exit-code requires a value."
          return 1
        fi
        exit_code="$1"
        ;;
      --log)
        shift
        if (($# == 0)); then
          err "--log requires a value."
          return 1
        fi
        log_file="$1"
        ;;
      -h|--help)
        usage
        return 0
        ;;
      *)
        err "Unknown argument: $1"
        usage >&2
        return 1
        ;;
    esac
    shift
  done

  if [[ -z "${exit_code}" || -z "${log_file}" ]]; then
    err "Both --exit-code and --log are required."
    usage >&2
    return 1
  fi

  verify_upload "${exit_code}" "${log_file}"
}

main "$@"
