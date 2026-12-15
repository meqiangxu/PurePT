#!/usr/bin/env bash
# Runs offline Node.js tests and shell style checks for PurePT Raycast.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RAYCAST_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

err() {
  echo "error: $*" >&2
}

check_shell_scripts() {
  local script
  while IFS= read -r script; do
    bash -n "${script}"
    local long_lines
    long_lines="$(awk 'length($0) > 80 { print NR ":" $0 }' "${script}")"
    if [[ -n "${long_lines}" ]]; then
      err "Lines exceed 80 chars in ${script}:"
      echo "${long_lines}" >&2
      exit 1
    fi
  done < <(find "${RAYCAST_DIR}/scripts" -name '*.sh' | sort)
}

main() {
  echo "==> Running Raycast extension offline Node.js tests"
  node --test "${RAYCAST_DIR}"/tests/*.test.mjs

  echo "==> Checking Raycast shell scripts (bash -n & <= 80 cols)"
  check_shell_scripts

  echo "All Raycast extension checks passed!"
}

main "$@"
