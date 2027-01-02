#!/usr/bin/env bash
#
# Enforces Google Swift Style Guide (via `swift format`) and validates shell
# scripts in PurePT.
#
# Usage:
#   ./Scripts/lint.sh         # Check formatting, strict lint, and shell style
#   ./Scripts/lint.sh --fix   # Auto-format Swift files in place, then lint

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly CONFIG_PATH="${PROJECT_DIR}/.swift-format"
readonly MAX_SWIFT_LINE_LENGTH=100
readonly MAX_SHELL_LINE_LENGTH=80

TEMP_DIR=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [--fix] [-h|--help]

Options:
  --fix       Auto-format Swift files in place, then run lint checks
  -h, --help  Show this help message
EOF
}

cleanup() {
  if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
    rm -rf "${TEMP_DIR}"
  fi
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
  if [[ -d "${PROJECT_DIR}/Extensions/Browser" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/Extensions/Browser" \
        \( -path "${PROJECT_DIR}/Extensions/Browser/build" \
        -o -path "${PROJECT_DIR}/Extensions/Browser/dist" \) -prune \
        -o -name '*.swift' -type f -print | sort
    )
  fi
  if [[ -d "${PROJECT_DIR}/Extensions/Widget" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/Extensions/Widget" -name '*.swift' -type f | sort
    )
  fi
  if [[ -d "${PROJECT_DIR}/Extensions/QuickLook" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/Extensions/QuickLook" -name '*.swift' -type f | sort
    )
  fi
  if [[ -d "${PROJECT_DIR}/iOS" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/iOS" \
        \( -path "${PROJECT_DIR}/iOS/build" \
        -o -path "${PROJECT_DIR}/iOS/.build" \
        -o -path '*/DerivedData' \) -prune \
        -o -name '*.swift' -type f -print | sort
    )
  fi
  printf '%s\n' "${files[@]}"
}

collect_shell_files() {
  local -a files=()
  local file
  while IFS= read -r file; do
    files+=("${file}")
  done < <(
    find "${PROJECT_DIR}/Scripts" -maxdepth 1 -name '*.sh' -type f | sort
  )
  if [[ -d "${PROJECT_DIR}/Extensions/Browser" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/Extensions/Browser" \
        \( -path "${PROJECT_DIR}/Extensions/Browser/build" \
        -o -path "${PROJECT_DIR}/Extensions/Browser/dist" \) -prune \
        -o -name '*.sh' -type f -print | sort
    )
  fi
  if [[ -d "${PROJECT_DIR}/Extensions/Raycast/scripts" ]]; then
    while IFS= read -r file; do
      files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/Extensions/Raycast/scripts" -name '*.sh' -type f \
        | sort
    )
  fi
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
  local formatted_tmp="${TEMP_DIR}/formatted.swift"

  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Checking formatting on ${#swift_files[@]} Swift files..."
  for file in "${swift_files[@]}"; do
    if ! swift format format --configuration "${CONFIG_PATH}" "${file}" \
      >"${formatted_tmp}"; then
      err "swift format failed on ${file}."
      return 1
    fi

    local diff_output
    if ! diff_output="$(diff -u "${file}" "${formatted_tmp}")"; then
      err "Formatting mismatch in ${file}:"
      echo "${diff_output}" >&2
      has_diff=1
    fi
  done

  if [[ "${has_diff}" -ne 0 ]]; then
    err "Run './Scripts/lint.sh --fix' to auto-format Swift files."
    return 1
  fi
}

check_line_length() {
  local limit="$1"
  local label="$2"
  shift 2
  local -a files=("$@")

  if [[ "${#files[@]}" -eq 0 ]]; then
    return 0
  fi

  local violations
  violations="$(
    LINE_LIMIT="${limit}" /usr/bin/perl -CSD -ne '
      BEGIN { $limit = int($ENV{LINE_LIMIT} // 100); }
      chomp;
      s/\r$//;
      if (length($_) > $limit) {
        print "$ARGV:$. (" . length($_) . "): $_\n";
      }
      close ARGV if eof;
    ' -- "${files[@]}"
  )"

  if [[ -n "${violations}" ]]; then
    err "${label} lines exceeding ${limit} columns:"
    echo "${violations}" >&2
    return 1
  fi
}

check_swift_line_length() {
  local -a swift_files=()
  local file
  while IFS= read -r file; do
    swift_files+=("${file}")
  done < <(collect_swift_files)

  echo "==> Checking ${MAX_SWIFT_LINE_LENGTH}-column Swift line limit..."
  check_line_length "${MAX_SWIFT_LINE_LENGTH}" "Swift" "${swift_files[@]}"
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

  echo "==> Checking UseLetInEveryBoundCaseVariable (Swift 6.1 compat)..."
  local violations
  violations="$(
    grep -rnE '\b(case|catch)[[:space:]]+let[[:space:]]+[A-Za-z0-9_.]+\(' \
      "${swift_files[@]}" || true
  )"

  if [[ -n "${violations}" ]]; then
    err "Move 'let' inside the case pattern (Swift 6.1 compatibility):"
    echo "${violations}" >&2
    return 1
  fi
}

check_test_force_unwraps() {
  local -a test_files=()
  local file
  while IFS= read -r file; do
    test_files+=("${file}")
  done < <(find "${PROJECT_DIR}/Tests" -name '*.swift' -type f | sort)
  if [[ -d "${PROJECT_DIR}/iOS/PurePTMobileTests" ]]; then
    while IFS= read -r file; do
      test_files+=("${file}")
    done < <(
      find "${PROJECT_DIR}/iOS/PurePTMobileTests" -name '*.swift' -type f | sort
    )
  fi

  if [[ "${#test_files[@]}" -eq 0 ]]; then
    return 0
  fi

  echo "==> Checking Tests/ for force unwraps (!, as!, try!)..."
  local violations
  violations="$(
    /usr/bin/perl -0777 -ne '
      my $src = $_;
      # Replace comments and double-quoted strings with spaces/newlines
      # while preserving line numbers.
      $src =~ s{
        /\*.*?\*/ |
        //[^\n]* |
        """[\s\S]*?""" |
        (\#+)"[\s\S]*?"\1 |
        "(?:\\.|[^"\\])*"
      }{
        my $m = $&;
        $m =~ s/[^\n]/ /g;
        $m;
      }gsex;
      my @lines = split(/\n/, $src, -1);
      my $re = qr/(?:^|[^\w\)\]])(?:try|as)!(?!=)|(?<=[\w\)\]])!(?!=)/;
      for my $i (0 .. $#lines) {
        if ($lines[$i] =~ $re) {
          my $ln = $i + 1;
          print "$ARGV:$ln\n";
        }
      }
    ' -- "${test_files[@]}"
  )"

  if [[ -n "${violations}" ]]; then
    err "Force unwraps found in Tests/ (forbidden by GEMINI.md):"
    echo "${violations}" >&2
    return 1
  fi
}

check_shell_scripts() {
  local -a shell_files=()
  local script
  while IFS= read -r script; do
    shell_files+=("${script}")
  done < <(collect_shell_files)

  echo "==> Validating shell script syntax and" \
    "${MAX_SHELL_LINE_LENGTH}-column limit..."
  for script in "${shell_files[@]}"; do
    bash -n "${script}"
  done

  check_line_length "${MAX_SHELL_LINE_LENGTH}" "Shell" "${shell_files[@]}"
}

main() {
  local fix_mode=0

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --fix)
        fix_mode=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown argument: '${1}'. Usage: $0 [--fix]"
        exit 2
        ;;
    esac
  done

  if ! swift format --version >/dev/null 2>&1; then
    err "'swift format' is required (included with Swift 6+ toolchain)."
    exit 1
  fi

  trap cleanup EXIT
  trap 'cleanup; exit 130' INT
  trap 'cleanup; exit 143' TERM
  TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-lint.XXXXXX")"

  if [[ "${fix_mode}" -eq 1 ]]; then
    format_swift_in_place
  else
    check_swift_formatting
  fi

  lint_swift_files
  check_swift_line_length
  check_bound_case_let_style
  check_test_force_unwraps
  check_shell_scripts

  echo "✅ All Google coding style checks passed."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
