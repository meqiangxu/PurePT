#!/usr/bin/env bash
#
# Enforces Google Swift Style Guide (via `swift format`) and validates shell
# scripts in PurePT.
#
# Usage:
#   ./Scripts/lint.sh         # Check formatting, strict lint, and bash syntax
#   ./Scripts/lint.sh --fix   # Auto-format Swift files in place, then lint

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly CONFIG_PATH="${PROJECT_DIR}/.swift-format"
readonly MAX_SWIFT_LINE_LENGTH=100

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

collect_swift_files() {
  local -a files=("${PROJECT_DIR}/Package.swift")
  local file
  while IFS= read -r file; do
    files+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Sources" "${PROJECT_DIR}/Tests" \
      -name '*.swift' -type f | sort
  )
  printf '%s\n' "${files[@]}"
}

format_swift_in_place() {
  local -a swift_files=()
  local file
  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Formatting ${#swift_files[@]} Swift files with Google style..."
  swift format format \
    --configuration "${CONFIG_PATH}" \
    --in-place \
    --parallel \
    "${swift_files[@]}"
}

check_swift_formatting() {
  local -a swift_files=()
  local file
  local has_diff=0

  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Checking formatting on ${#swift_files[@]} Swift files..."
  for file in "${swift_files[@]}"; do
    local formatted_tmp
    formatted_tmp="$(mktemp)"
    if ! swift format format --configuration "${CONFIG_PATH}" "${file}" >"${formatted_tmp}"; then
      rm -f "${formatted_tmp}"
      err "swift format failed on ${file}."
      return 1
    fi

    local diff_output
    if ! diff_output="$(diff -u "${file}" "${formatted_tmp}")"; then
      err "Formatting mismatch in ${file}:"
      echo "${diff_output}" >&2
      has_diff=1
    fi
    rm -f "${formatted_tmp}"
  done

  if [[ "${has_diff}" -ne 0 ]]; then
    err "Run './Scripts/lint.sh --fix' to auto-format Swift files."
    return 1
  fi
}

check_swift_line_length() {
  local -a swift_files=()
  local file
  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Checking ${MAX_SWIFT_LINE_LENGTH}-column line limit..."
  local violations
  violations="$(
    awk -v limit="${MAX_SWIFT_LINE_LENGTH}" \
      'length($0) > limit { print FILENAME ":" FNR " (" length($0) "): " $0 }' \
      "${swift_files[@]}"
  )"

  if [[ -n "${violations}" ]]; then
    err "Swift lines exceeding ${MAX_SWIFT_LINE_LENGTH} columns:"
    echo "${violations}" >&2
    return 1
  fi
}

lint_swift_files() {
  local -a swift_files=()
  local file
  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Running strict Google Swift style lint..."
  swift format lint \
    --configuration "${CONFIG_PATH}" \
    --strict \
    --parallel \
    "${swift_files[@]}"
}

check_bound_case_let_style() {
  local -a swift_files=()
  local file
  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Checking UseLetInEveryBoundCaseVariable (Swift 6.1 CI compatibility)..."
  local violations
  violations="$(
    grep -rnE '\b(case|catch)[[:space:]]+let[[:space:]]+[A-Za-z0-9_.]+\(' \
      "${swift_files[@]}" || true
  )"

  if [[ -n "${violations}" ]]; then
    err "Move 'let' inside the case pattern (Swift 6.1 UseLetInEveryBoundCaseVariable):"
    echo "${violations}" >&2
    return 1
  fi
}

check_shell_scripts() {
  local script
  echo "==> Validating shell script syntax..."
  for script in "${PROJECT_DIR}"/Scripts/*.sh; do
    bash -n "${script}"
  done
}

main() {
  local fix_mode=0
  if [[ "${1:-}" == "--fix" ]]; then
    fix_mode=1
  elif [[ -n "${1:-}" ]]; then
    err "Unknown argument: ${1}. Usage: $0 [--fix]"
    exit 2
  fi

  if ! swift format --version >/dev/null 2>&1; then
    err "'swift format' is required (included with Swift 6+ toolchain)."
    exit 1
  fi

  if [[ "${fix_mode}" -eq 1 ]]; then
    format_swift_in_place
  else
    check_swift_formatting
  fi

  lint_swift_files
  check_swift_line_length
  check_bound_case_let_style
  check_shell_scripts

  echo "✅ All Google coding style checks passed."
}

main "$@"
