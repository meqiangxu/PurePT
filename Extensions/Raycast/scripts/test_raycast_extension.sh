#!/usr/bin/env bash
# Runs offline Node.js, TypeScript, and shell checks for PurePT Raycast.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RAYCAST_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

err() {
  echo "error: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [--require-typecheck] [-h|--help]

Options:
  --require-typecheck  Fail if node_modules/.bin/tsc is missing
  -h, --help           Show this help message
EOF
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
  done < <(find "${RAYCAST_DIR}/scripts" -name '*.sh' -type f | sort)
}

check_typecheck() {
  local require_typecheck="$1"
  local tsc_bin="${RAYCAST_DIR}/node_modules/.bin/tsc"
  if [[ -x "${tsc_bin}" ]]; then
    echo "==> Running strict TypeScript check (tsc --noEmit)"
    "${tsc_bin}" -p "${RAYCAST_DIR}/tsconfig.json" --noEmit
    return 0
  fi

  if [[ "${require_typecheck}" -eq 1 ]]; then
    err "tsc not found at ${tsc_bin}. Run 'npm ci --prefix Extensions/Raycast'."
    return 1
  fi

  echo "==> Skipping tsc --noEmit (run 'npm ci --prefix Extensions/Raycast'" \
    "to enable)"
}

check_lint() {
  local require_lint="$1"
  local eslint_bin="${RAYCAST_DIR}/node_modules/.bin/eslint"
  local prettier_bin="${RAYCAST_DIR}/node_modules/.bin/prettier"
  if [[ -x "${eslint_bin}" && -x "${prettier_bin}" ]]; then
    echo "==> Running ESLint and Prettier checks"
    "${eslint_bin}" --config "${RAYCAST_DIR}/eslint.config.js" \
      --max-warnings 0 "${RAYCAST_DIR}/src"
    "${prettier_bin}" --check \
      "${RAYCAST_DIR}/src/**/*.{js,ts,tsx}" \
      "${RAYCAST_DIR}/tests/**/*.mjs"
    return 0
  fi

  if [[ "${require_lint}" -eq 1 ]]; then
    err "eslint/prettier missing in ${RAYCAST_DIR}/node_modules/.bin."
    err "Run 'npm ci --prefix Extensions/Raycast'."
    return 1
  fi

  echo "==> Skipping ESLint/Prettier (run 'npm ci --prefix" \
    "Extensions/Raycast' to enable)"
}

main() {
  local require_typecheck=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --require-typecheck)
        require_typecheck=1
        shift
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

  echo "==> Running Raycast extension offline Node.js tests"
  if [[ "${require_typecheck}" -eq 1 ]]; then
    PUREPT_REQUIRE_TYPESCRIPT=1 node --test "${RAYCAST_DIR}"/tests/*.test.mjs
  else
    node --test "${RAYCAST_DIR}"/tests/*.test.mjs
  fi

  echo "==> Checking Raycast shell scripts (bash -n & <= 80 cols)"
  check_shell_scripts

  check_typecheck "${require_typecheck}"
  check_lint "${require_typecheck}"

  echo "All Raycast extension checks passed!"
}

main "$@"
