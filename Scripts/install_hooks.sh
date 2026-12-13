#!/usr/bin/env bash
#
# Installs local Git hooks (pre-push) to run ./Scripts/lint.sh before pushing.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [-h|--help]

Installs the local Git pre-push hook (works in standard repos and worktrees).
EOF
}

resolve_hooks_dir() {
  local repo_dir="${1:-${PROJECT_DIR}}"
  local raw_hooks_dir

  if ! raw_hooks_dir="$(
    git -C "${repo_dir}" rev-parse --git-path hooks 2>/dev/null
  )"; then
    err "Not a Git repository: ${repo_dir}"
    return 1
  fi

  if [[ -z "${raw_hooks_dir}" ]]; then
    err "Could not resolve Git hooks directory for ${repo_dir}."
    return 1
  fi

  if [[ "${raw_hooks_dir}" == /* ]]; then
    printf '%s\n' "${raw_hooks_dir}"
  else
    printf '%s\n' "${repo_dir}/${raw_hooks_dir}"
  fi
}

main() {
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown argument: '${1}'."
        usage >&2
        exit 2
        ;;
    esac
  done

  local hooks_dir
  hooks_dir="$(resolve_hooks_dir "${PROJECT_DIR}")"
  mkdir -p "${hooks_dir}"

  local pre_push_hook="${hooks_dir}/pre-push"
  cat <<'HOOK' >"${pre_push_hook}"
#!/usr/bin/env bash
set -euo pipefail

readonly REPO_ROOT="$(git rev-parse --show-toplevel)"
"${REPO_ROOT}/Scripts/lint.sh"
HOOK

  chmod +x "${pre_push_hook}"
  echo "✅ Installed pre-push hook at ${pre_push_hook}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
