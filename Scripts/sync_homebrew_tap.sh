#!/usr/bin/env bash
#
# Updates Casks/purept.rb in a standalone Homebrew Tap repository and pushes or
# opens a pull request. Skips gracefully when HOMEBREW_TAP_TOKEN is unset.
#
# Usage:
#   ./Scripts/sync_homebrew_tap.sh --version <semver> \
#     (--sha256 <64-hex> | --checksums <file>) [options]

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RENDER_SCRIPT="${SCRIPT_DIR}/render_homebrew_cask.sh"
readonly DEFAULT_TAP_REPO="meqiangxu/homebrew-tap"
readonly DEFAULT_SOURCE_REPO="meqiangxu/PurePT"
readonly DEFAULT_BRANCH="main"
readonly DEFAULT_MODE="push"

WORK_DIR=""

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

usage() {
  cat <<EOF
Usage: $0 --version <semver> (--sha256 <hex> | --checksums <file>) [options]

Options:
  --version <semver>         Release SemVer without leading v (required)
  --sha256 <64-hex>          SHA-256 hex digest for PurePT-<version>.dmg
  --checksums <file>         Path to SHA256SUMS.txt
  --tap-repo <owner/name>    Tap repo (default: ${DEFAULT_TAP_REPO})
  --tap-url <git-url>        Override tap git URL (for local repo testing)
  --branch <name>            Target base branch (default: ${DEFAULT_BRANCH})
  --mode <push|pr>           Update mode (default: ${DEFAULT_MODE})
  --source-repo <owner/name> PurePT repo (default: ${DEFAULT_SOURCE_REPO})
  --app <path>               Staged .app, required to publish binary stanzas
  --allow-prerelease         Permit syncing prerelease SemVer versions
  --dry-run                  Render, validate, and diff without pushing
  --require-token            Fail with exit 1 if HOMEBREW_TAP_TOKEN is unset
  -h, --help                 Show this help message
EOF
}

cleanup() {
  if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
    rm -rf "${WORK_DIR}"
  fi
}

validate_version() {
  local version="$1"
  local allow_prerelease="$2"
  local pattern='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
  if [[ ! "${version}" =~ ${pattern} ]]; then
    err "Invalid --version '${version}'. Expected SemVer (e.g. 1.0.0)."
    return 1
  fi
  if [[ "${version}" == *-* && "${allow_prerelease}" -ne 1 ]]; then
    err "Prerelease version '${version}' blocked (pass --allow-prerelease)."
    return 1
  fi
}

validate_repo() {
  local repo="$1"
  local flag_name="$2"
  local pattern='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  if [[ ! "${repo}" =~ ${pattern} ]]; then
    err "Invalid ${flag_name} '${repo}'. Expected <owner>/<name>."
    return 1
  fi
}

validate_branch() {
  local branch="$1"
  local pattern='^[A-Za-z0-9._/-]+$'
  if [[ ! "${branch}" =~ ${pattern} ]] \
    || [[ "${branch}" == *..* ]] \
    || [[ "${branch}" == -* ]] \
    || [[ "${branch}" == /* ]] \
    || [[ "${branch}" == */ ]]; then
    err "Invalid --branch '${branch}'."
    return 1
  fi
}

validate_mode() {
  local mode="$1"
  case "${mode}" in
    push|pr)
      return 0
      ;;
    *)
      err "Invalid --mode '${mode}'. Expected 'push' or 'pr'."
      return 1
      ;;
  esac
}

init_work_dir() {
  local old_umask
  old_umask="$(umask)"
  umask 077
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/purept-tap-sync.XXXXXX")"
  umask "${old_umask}"
}

create_git_askpass() {
  local askpass_path="${WORK_DIR}/git-askpass.sh"
  cat <<'EOF' >"${askpass_path}"
#!/usr/bin/env bash
case "${1:-}" in
  Username*|username*)
    printf '%s\n' "x-access-token"
    ;;
  *)
    printf '%s\n' "${HOMEBREW_TAP_TOKEN:-}"
    ;;
esac
EOF
  chmod 700 "${askpass_path}"
  printf '%s\n' "${askpass_path}"
}

run_git_auth() {
  local askpass_path="$1"
  shift
  if [[ -n "${askpass_path}" ]]; then
    GIT_ASKPASS="${askpass_path}" GIT_TERMINAL_PROMPT=0 \
      git -c credential.helper= "$@"
  else
    GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"
  fi
}

invoke_render() {
  local version="$1"
  local raw_sha256="$2"
  local checksums_file="$3"
  local source_repo="$4"
  local app_path="$5"
  local output_path="$6"

  local -a args=(
    --version "${version}"
    --repo "${source_repo}"
  )
  if [[ -n "${raw_sha256}" ]]; then
    args+=(--sha256 "${raw_sha256}")
  else
    args+=(--checksums "${checksums_file}")
  fi
  if [[ -n "${app_path}" ]]; then
    args+=(--app "${app_path}")
  fi
  if [[ -n "${output_path}" ]]; then
    args+=(--output "${output_path}")
  fi

  "${RENDER_SCRIPT}" "${args[@]}"
}

publish_pr_mode() {
  local repo_dir="$1"
  local askpass_path="$2"
  local tap_repo="$3"
  local base_branch="$4"
  local version="$5"
  local token="${HOMEBREW_TAP_TOKEN:-}"

  if [[ -z "${token}" ]]; then
    err "HOMEBREW_TAP_TOKEN is required for --mode pr."
    return 1
  fi
  if ! command -v gh >/dev/null 2>&1; then
    err "'gh' CLI is required for --mode pr."
    return 1
  fi

  local pr_branch="bump/purept-${version}"
  git -C "${repo_dir}" checkout -b "${pr_branch}"

  local remote_sha=""
  remote_sha="$(
    run_git_auth "${askpass_path}" -C "${repo_dir}" ls-remote \
      --heads origin "refs/heads/${pr_branch}" | awk 'NR==1 { print $1 }'
  )"
  local lease_spec="refs/heads/${pr_branch}:${remote_sha}"
  run_git_auth "${askpass_path}" -C "${repo_dir}" push \
    --force-with-lease="${lease_spec}" origin "HEAD:refs/heads/${pr_branch}"

  local open_count
  open_count="$(
    GH_TOKEN="${token}" gh pr list \
      --repo "${tap_repo}" \
      --head "${pr_branch}" \
      --state open \
      --json number \
      --jq 'length'
  )"

  if [[ "${open_count}" -eq 0 ]]; then
    GH_TOKEN="${token}" gh pr create \
      --repo "${tap_repo}" \
      --base "${base_branch}" \
      --head "${pr_branch}" \
      --title "chore(purept): update cask to v${version}" \
      --body "Automated Homebrew Cask update for PurePT v${version}."
  else
    echo "==> Updated existing PR branch ${pr_branch} on ${tap_repo}."
  fi
}

main() {
  trap cleanup EXIT

  local version=""
  local raw_sha256=""
  local checksums_file=""
  local tap_repo="${DEFAULT_TAP_REPO}"
  local tap_url=""
  local branch="${DEFAULT_BRANCH}"
  local mode="${DEFAULT_MODE}"
  local source_repo="${DEFAULT_SOURCE_REPO}"
  local app_path=""
  local allow_prerelease=0
  local dry_run=0
  local require_token=0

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
      --tap-repo)
        [[ "$#" -ge 2 ]] || { err "--tap-repo requires a value."; exit 2; }
        tap_repo="$2"
        shift 2
        ;;
      --tap-url)
        [[ "$#" -ge 2 ]] || { err "--tap-url requires a value."; exit 2; }
        tap_url="$2"
        shift 2
        ;;
      --branch)
        [[ "$#" -ge 2 ]] || { err "--branch requires a value."; exit 2; }
        branch="$2"
        shift 2
        ;;
      --mode)
        [[ "$#" -ge 2 ]] || { err "--mode requires a value."; exit 2; }
        mode="$2"
        shift 2
        ;;
      --source-repo)
        [[ "$#" -ge 2 ]] || { err "--source-repo requires a value."; exit 2; }
        source_repo="$2"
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
      --allow-prerelease)
        allow_prerelease=1
        shift
        ;;
      --dry-run)
        dry_run=1
        shift
        ;;
      --require-token)
        require_token=1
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

  validate_version "${version}" "${allow_prerelease}"
  validate_repo "${tap_repo}" "--tap-repo"
  validate_repo "${source_repo}" "--source-repo"
  validate_branch "${branch}"
  validate_mode "${mode}"

  local token="${HOMEBREW_TAP_TOKEN:-}"
  if [[ -z "${tap_url}" && -z "${token}" ]]; then
    if [[ "${dry_run}" -eq 1 ]]; then
      echo "==> Dry run (no HOMEBREW_TAP_TOKEN); validating rendered Cask..."
      invoke_render "${version}" "${raw_sha256}" "${checksums_file}" \
        "${source_repo}" "${app_path}" ""
      exit 0
    fi
    if [[ "${require_token}" -eq 1 ]]; then
      err "HOMEBREW_TAP_TOKEN is not configured and --require-token was set."
      exit 1
    fi
    echo "==> Skipping Homebrew Tap sync (HOMEBREW_TAP_TOKEN not configured)."
    exit 0
  fi

  init_work_dir
  local rendered_cask="${WORK_DIR}/purept.rb"
  invoke_render "${version}" "${raw_sha256}" "${checksums_file}" \
    "${source_repo}" "${app_path}" "${rendered_cask}"
  if [[ "${dry_run}" -eq 0 && -z "${app_path}" ]] \
    && grep -Eq '^[[:space:]]*binary[[:space:]]' "${rendered_cask}"; then
    err "--app is required to publish a Cask with binary stanzas."
    exit 1
  fi

  local askpass_path=""
  local remote_url="${tap_url}"
  if [[ -z "${remote_url}" ]]; then
    remote_url="https://github.com/${tap_repo}.git"
    askpass_path="$(create_git_askpass)"
  fi

  local repo_dir="${WORK_DIR}/tap"
  echo "==> Cloning ${remote_url} (branch: ${branch})..."
  run_git_auth "${askpass_path}" clone \
    --depth 1 \
    --branch "${branch}" \
    "${remote_url}" \
    "${repo_dir}"

  mkdir -p "${repo_dir}/Casks"
  local cask_rel="Casks/purept.rb"
  local cask_abs="${repo_dir}/${cask_rel}"
  install -m 644 "${rendered_cask}" "${cask_abs}"

  local status_out
  status_out="$(git -C "${repo_dir}" status --porcelain -- "${cask_rel}")"
  if [[ -z "${status_out}" ]]; then
    echo "==> Homebrew Tap Cask is already up to date (v${version})."
    exit 0
  fi

  if [[ "${dry_run}" -eq 1 ]]; then
    echo "==> Dry run diff for ${cask_rel} (v${version}):"
    if git -C "${repo_dir}" ls-files --error-unmatch "${cask_rel}" \
      >/dev/null 2>&1; then
      git -C "${repo_dir}" diff -- "${cask_rel}"
    else
      cat "${cask_abs}"
    fi
    exit 0
  fi

  local bot_name="${TAP_GIT_USER_NAME:-github-actions[bot]}"
  local default_email="41898282+github-actions[bot]"
  default_email="${default_email}@users.noreply.github.com"
  local bot_email="${TAP_GIT_USER_EMAIL:-${default_email}}"

  git -C "${repo_dir}" config user.name "${bot_name}"
  git -C "${repo_dir}" config user.email "${bot_email}"
  git -C "${repo_dir}" add "${cask_rel}"
  git -C "${repo_dir}" commit -m "chore(purept): update cask to v${version}"

  if [[ "${mode}" == "push" ]]; then
    echo "==> Pushing ${cask_rel} (v${version}) to ${branch}..."
    run_git_auth "${askpass_path}" -C "${repo_dir}" push origin \
      "HEAD:refs/heads/${branch}"
  else
    publish_pr_mode "${repo_dir}" "${askpass_path}" "${tap_repo}" \
      "${branch}" "${version}"
  fi

  echo "✅ Homebrew Tap updated to PurePT v${version}."
}

main "$@"
