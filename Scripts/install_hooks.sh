#!/usr/bin/env bash
#
# Installs local Git hooks (pre-push) to run ./Scripts/lint.sh before pushing.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly HOOKS_DIR="${PROJECT_DIR}/.git/hooks"
readonly PRE_PUSH_HOOK="${HOOKS_DIR}/pre-push"

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

main() {
  if [[ ! -d "${HOOKS_DIR}" ]]; then
    err "Git hooks directory not found at ${HOOKS_DIR}."
    return 1
  fi

  cat <<'HOOK' >"${PRE_PUSH_HOOK}"
#!/usr/bin/env bash
set -euo pipefail

readonly REPO_ROOT="$(git rev-parse --show-toplevel)"
"${REPO_ROOT}/Scripts/lint.sh"
HOOK

  chmod +x "${PRE_PUSH_HOOK}"
  echo "✅ Installed pre-push hook at ${PRE_PUSH_HOOK}"
}

main "$@"
