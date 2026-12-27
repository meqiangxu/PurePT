#!/usr/bin/env bash
# Install or uninstall the PurePT Companion Native Messaging host on macOS.

set -euo pipefail

readonly HOST_NAME="com.purept.companion"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly HOST_PY="${SCRIPT_DIR}/purept_native_host.py"
readonly TEMPLATE="${SCRIPT_DIR}/com.purept.companion.json.template"
readonly SHIM_DIR="${HOME}/.local/share/purept"
readonly SHIM_PATH="${SHIM_DIR}/purept-native-host"

err() {
  echo "error: $*" >&2
}

usage() {
  cat <<'EOF'
Usage:
  install_native_host.sh --extension-id <32-char-id> [--browser <target>]
  install_native_host.sh --uninstall [--browser <target>]

Browsers: chrome | chromium | brave | edge | arc | all (default: all)
EOF
}

browser_host_dir() {
  local browser="$1"
  local app_support="${HOME}/Library/Application Support"
  case "${browser}" in
    chrome)
      echo "${app_support}/Google/Chrome/NativeMessagingHosts"
      ;;
    chromium)
      echo "${app_support}/Chromium/NativeMessagingHosts"
      ;;
    brave)
      echo "${app_support}/BraveSoftware/Brave-Browser/NativeMessagingHosts"
      ;;
    edge)
      echo "${app_support}/Microsoft Edge/NativeMessagingHosts"
      ;;
    arc)
      echo "${app_support}/Arc/User Data/NativeMessagingHosts"
      ;;
    *)
      return 1
      ;;
  esac
}

resolve_targets() {
  local browser="$1"
  if [[ "${browser}" == "all" ]]; then
    echo "chrome chromium brave edge arc"
    return 0
  fi
  if ! browser_host_dir "${browser}" >/dev/null; then
    err "Unsupported browser: ${browser}"
    exit 1
  fi
  echo "${browser}"
}

write_launcher_shim() {
  local py_bin
  py_bin="$(command -v python3 || true)"
  if [[ -z "${py_bin}" ]]; then
    err "python3 not found in PATH"
    exit 1
  fi
  mkdir -p "${SHIM_DIR}"
  cat >"${SHIM_PATH}" <<EOF
#!/usr/bin/env bash
exec "${py_bin}" "${HOST_PY}" "\$@"
EOF
  chmod 0755 "${SHIM_PATH}"
}

validate_target_dir() {
  local browser="$1"
  local explicit_target="${2:-false}"
  local host_dir
  host_dir="$(browser_host_dir "${browser}")"
  local parent_dir
  parent_dir="$(dirname "${host_dir}")"
  if [[ "${browser}" != "chrome" && ! -d "${parent_dir}" ]]; then
    if [[ "${explicit_target}" == "true" ]]; then
      err "Browser directory not found for ${browser}: ${parent_dir}"
      return 1
    fi
  fi
  return 0
}

install_for_browser() {
  local browser="$1"
  local ext_id="$2"
  local explicit_target="${3:-false}"
  local host_dir
  host_dir="$(browser_host_dir "${browser}")"
  local parent_dir
  parent_dir="$(dirname "${host_dir}")"
  if [[ "${browser}" != "chrome" && ! -d "${parent_dir}" ]]; then
    if [[ "${explicit_target}" == "true" ]]; then
      err "Browser directory not found for ${browser}: ${parent_dir}"
      return 1
    fi
    echo "Skipping ${browser}: ${parent_dir} not found"
    return 0
  fi
  mkdir -p "${host_dir}"
  local dest="${host_dir}/${HOST_NAME}.json"
  sed -e "s|__HOST_PATH__|${SHIM_PATH}|g" \
    -e "s|__EXTENSION_ID__|${ext_id}|g" \
    "${TEMPLATE}" >"${dest}"
  echo "Installed ${HOST_NAME} for ${browser}: ${dest}"
}

uninstall_for_browser() {
  local browser="$1"
  local host_dir
  host_dir="$(browser_host_dir "${browser}")"
  local dest="${host_dir}/${HOST_NAME}.json"
  if [[ -f "${dest}" ]]; then
    rm -f "${dest}"
    echo "Removed ${dest}"
  fi
}

require_value() {
  local flag="$1"
  local remaining="$2"
  if [[ "${remaining}" -lt 2 ]]; then
    err "${flag} requires a value"
    usage >&2
    exit 1
  fi
}

main() {
  local ext_id=""
  local browser="all"
  local uninstall="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --extension-id)
        require_value "$1" "$#"
        ext_id="$2"
        shift 2
        ;;
      --browser)
        require_value "$1" "$#"
        browser="$2"
        shift 2
        ;;
      --uninstall)
        uninstall="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown argument: $1"
        usage >&2
        exit 1
        ;;
    esac
  done

  if [[ -z "${browser}" ]]; then
    err "--browser must not be empty"
    exit 1
  fi

  local targets
  targets="$(resolve_targets "${browser}")"
  local explicit_target="false"
  if [[ "${browser}" != "all" ]]; then
    explicit_target="true"
  fi

  if [[ "${uninstall}" == "true" ]]; then
    local b
    for b in ${targets}; do
      uninstall_for_browser "${b}"
    done
    rm -f "${SHIM_PATH}"
    exit 0
  fi

  if [[ ! "${ext_id}" =~ ^[a-p]{32}$ ]]; then
    err "--extension-id must be a 32-character lowercase [a-p] Chrome ID"
    exit 1
  fi

  local b
  for b in ${targets}; do
    validate_target_dir "${b}" "${explicit_target}"
  done

  write_launcher_shim
  for b in ${targets}; do
    install_for_browser "${b}" "${ext_id}" "${explicit_target}"
  done
}

main "$@"
