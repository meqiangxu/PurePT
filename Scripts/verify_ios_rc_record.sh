#!/usr/bin/env bash
# Verifies a recorded iOS RC TestFlight upload and acceptance record before
# allowing promotion to a stable release without re-uploading.

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly TAG_VALIDATOR="${SCRIPT_DIR}/validate_ios_release_tag.sh"
readonly RECORDS_DIR_REL="iOS/release-records"

TEMP_FILE=""

err() {
  echo "Error: $*" >&2
}

cleanup() {
  if [[ -n "${TEMP_FILE}" && -f "${TEMP_FILE}" ]]; then
    rm -f "${TEMP_FILE}"
  fi
}

usage() {
  cat <<'EOF'
Usage: Scripts/verify_ios_rc_record.sh \
  --rc-tag <ios-vX.Y.Z-rc.N> \
  --target-tag <ios-vX.Y.Z> \
  --commit <40-hex-sha> \
  --build-number <positive-int> \
  (--record <path> | --record-ref <git-ref>) \
  [--github-output <path>]

Verifies that the RC upload succeeded and was accepted for the exact RC tag,
marketing version, commit SHA, and build number. Fails closed on missing,
malformed, unaccepted, or mismatched records.
EOF
}

extract_field() {
  local metadata="$1"
  local key="$2"
  printf '%s\n' "${metadata}" | awk -F= -v k="${key}" '$1==k{print $2}'
}

load_record_from_git_ref() {
  local record_ref="$1"
  local rc_tag="$2"
  local dest_file="$3"
  local record_rel="${RECORDS_DIR_REL}/${rc_tag}.json"

  if ! git rev-parse -q --verify "${record_ref}^{commit}" >/dev/null; then
    err "Cannot resolve git ref '${record_ref}' for RC record lookup."
    exit 1
  fi

  local tree_entry=""
  tree_entry="$(git ls-tree --full-tree -- "${record_ref}" "${record_rel}")"
  if [[ -z "${tree_entry}" ]]; then
    err "Missing RC acceptance record '${record_ref}:${record_rel}'."
    exit 1
  fi

  local entry_mode=""
  local entry_type=""
  local entry_path=""
  IFS=$'\t' read -r entry_meta entry_path <<<"${tree_entry}"
  read -r entry_mode entry_type _ <<<"${entry_meta}"

  if [[ "${entry_path}" != "${record_rel}" \
    || "${entry_type}" != "blob" \
    || ( "${entry_mode}" != "100644" && "${entry_mode}" != "100755" ) ]]; then
    err "RC record '${record_ref}:${record_rel}' is not a regular file blob."
    exit 1
  fi

  git show "${record_ref}:${record_rel}" >"${dest_file}"
}

validate_record_json() {
  local record_path="$1"
  local rc_tag="$2"
  local marketing_version="$3"
  local build_number="$4"
  local commit_sha="$5"
  local record_label="$6"

  local py_script
  py_script="$(cat <<'PY'
import datetime
import json
import os
import re
import stat
import sys

path, exp_tag, exp_ver, exp_build_s, exp_sha, label = sys.argv[1:7]
exp_build = int(exp_build_s)

TS_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2})$"
)
RUN_ID_RE = re.compile(r"^[1-9][0-9]*$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
TOP_KEYS = {
    "schema_version",
    "rc_tag",
    "marketing_version",
    "build_number",
    "commit_sha",
    "upload",
    "acceptance",
}
UPLOAD_KEYS = {"status", "uploaded_at", "workflow_run_id"}
ACCEPT_KEYS = {"status", "accepted_at", "accepted_by"}


def fail(msg):
    sys.stderr.write(f"Error: {msg}\n")
    sys.exit(1)


def no_dup_pairs(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            fail(f"Duplicate JSON key '{k}' in {label}.")
        obj[k] = v
    return obj


def parse_ts(value, field):
    if not isinstance(value, str) or not TS_RE.fullmatch(value):
        fail(f"Invalid RFC 3339 timestamp for '{field}' in {label}.")
    norm = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        dt = datetime.datetime.fromisoformat(norm)
    except ValueError:
        fail(f"Invalid calendar timestamp for '{field}' in {label}.")
    if dt.tzinfo is None:
        fail(f"Timestamp '{field}' must include timezone in {label}.")
    return dt.astimezone(datetime.timezone.utc)


def check_keys(obj, expected, section):
    if not isinstance(obj, dict):
        fail(f"'{section}' must be a JSON object in {label}.")
    actual = set(obj.keys())
    missing = sorted(expected - actual)
    extra = sorted(actual - expected)
    if missing:
        fail(f"Missing keys in {section} ({label}): {', '.join(missing)}.")
    if extra:
        fail(f"Unexpected keys in {section} ({label}): {', '.join(extra)}.")


flags = (
    os.O_RDONLY
    | getattr(os, "O_NOFOLLOW", 0)
    | getattr(os, "O_NONBLOCK", 0)
)
try:
    fd = os.open(path, flags)
except OSError as exc:
    fail(f"Cannot open RC acceptance record '{label}': {exc.strerror}.")

try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        fail(f"RC acceptance record '{label}' must be a regular file.")
    with os.fdopen(fd, "rb") as fh:
        raw = fh.read()
except Exception:
    try:
        os.close(fd)
    except OSError:
        pass
    raise

try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    fail(f"RC acceptance record '{label}' is not valid UTF-8.")

try:
    data = json.loads(
        text,
        object_pairs_hook=no_dup_pairs,
        parse_constant=lambda c: fail(
            f"Invalid JSON constant '{c}' in {label}."
        ),
    )
except json.JSONDecodeError as exc:
    fail(f"Invalid JSON in RC acceptance record '{label}': {exc.msg}.")

check_keys(data, TOP_KEYS, "record")

schema = data["schema_version"]
if type(schema) is not int or schema != 1:
    fail(f"Unsupported schema_version in {label}; expected integer 1.")

if type(data["rc_tag"]) is not str or data["rc_tag"] != exp_tag:
    fail(
        f"RC record tag mismatch in {label}: "
        f"expected '{exp_tag}', got {data['rc_tag']!r}."
    )

if (
    type(data["marketing_version"]) is not str
    or data["marketing_version"] != exp_ver
):
    fail(
        f"RC record marketing_version mismatch in {label}: "
        f"expected '{exp_ver}', got {data['marketing_version']!r}."
    )

rec_build = data["build_number"]
if type(rec_build) is not int or rec_build != exp_build:
    fail(
        f"RC record build_number mismatch in {label}: "
        f"expected {exp_build}, got {rec_build!r}."
    )

rec_sha = data["commit_sha"]
if type(rec_sha) is not str or not SHA_RE.fullmatch(rec_sha):
    fail(f"RC record commit_sha must be a 40-char lowercase hex SHA.")
if rec_sha != exp_sha:
    fail(
        f"RC record commit_sha mismatch in {label}: "
        f"expected '{exp_sha}', got '{rec_sha}'."
    )

upload = data["upload"]
check_keys(upload, UPLOAD_KEYS, "upload")
if upload["status"] != "succeeded":
    fail(
        f"RC upload status in {label} must be 'succeeded', "
        f"got {upload['status']!r}."
    )
uploaded_at = parse_ts(upload["uploaded_at"], "upload.uploaded_at")
run_id = upload["workflow_run_id"]
if type(run_id) is not str or not RUN_ID_RE.fullmatch(run_id):
    fail(
        f"upload.workflow_run_id in {label} must be a positive integer string."
    )

accept = data["acceptance"]
check_keys(accept, ACCEPT_KEYS, "acceptance")
if accept["status"] != "accepted":
    fail(
        f"RC acceptance status in {label} must be 'accepted', "
        f"got {accept['status']!r}."
    )
accepted_at = parse_ts(accept["accepted_at"], "acceptance.accepted_at")
if accepted_at < uploaded_at:
    fail(f"acceptance.accepted_at precedes upload.uploaded_at in {label}.")

accepted_by = accept["accepted_by"]
if (
    type(accepted_by) is not str
    or not accepted_by
    or accepted_by.strip() != accepted_by
    or any(ord(ch) < 32 or ord(ch) == 127 for ch in accepted_by)
):
    fail(f"acceptance.accepted_by in {label} must be a clean non-empty string.")
PY
)"

  python3 -c "${py_script}" \
    "${record_path}" \
    "${rc_tag}" \
    "${marketing_version}" \
    "${build_number}" \
    "${commit_sha}" \
    "${record_label}"
}

main() {
  local rc_tag=""
  local target_tag=""
  local commit_sha=""
  local build_number=""
  local record_path=""
  local record_ref=""
  local github_output=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --rc-tag)
        if [[ $# -lt 2 ]]; then
          err "--rc-tag requires a value."
          exit 1
        fi
        rc_tag="$2"
        shift 2
        ;;
      --target-tag)
        if [[ $# -lt 2 ]]; then
          err "--target-tag requires a value."
          exit 1
        fi
        target_tag="$2"
        shift 2
        ;;
      --commit)
        if [[ $# -lt 2 ]]; then
          err "--commit requires a value."
          exit 1
        fi
        commit_sha="$2"
        shift 2
        ;;
      --build-number)
        if [[ $# -lt 2 ]]; then
          err "--build-number requires a value."
          exit 1
        fi
        build_number="$2"
        shift 2
        ;;
      --record)
        if [[ $# -lt 2 ]]; then
          err "--record requires a value."
          exit 1
        fi
        record_path="$2"
        shift 2
        ;;
      --record-ref)
        if [[ $# -lt 2 ]]; then
          err "--record-ref requires a value."
          exit 1
        fi
        record_ref="$2"
        shift 2
        ;;
      --github-output)
        if [[ $# -lt 2 ]]; then
          err "--github-output requires a value."
          exit 1
        fi
        github_output="$2"
        shift 2
        ;;
      -h | --help)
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

  if [[ -z "${rc_tag}" || -z "${target_tag}" \
    || -z "${commit_sha}" || -z "${build_number}" ]]; then
    err "--rc-tag, --target-tag, --commit, and --build-number are required."
    exit 1
  fi

  if [[ -n "${record_path}" && -n "${record_ref}" ]]; then
    err "Specify only one of --record or --record-ref."
    exit 1
  fi

  if [[ -z "${record_path}" && -z "${record_ref}" ]]; then
    err "One of --record or --record-ref is required."
    exit 1
  fi

  local build_re='^[1-9][0-9]*$'
  if [[ ! "${build_number}" =~ ${build_re} ]]; then
    err "build_number must be a positive integer."
    exit 1
  fi

  local sha_re='^[0-9a-f]{40}$'
  if [[ ! "${commit_sha}" =~ ${sha_re} ]]; then
    err "commit must be a 40-character lowercase hex SHA."
    exit 1
  fi

  local rc_meta
  rc_meta="$("${TAG_VALIDATOR}" --tag "${rc_tag}")"
  local rc_channel
  rc_channel="$(extract_field "${rc_meta}" "channel")"
  local rc_mkt_ver
  rc_mkt_ver="$(extract_field "${rc_meta}" "marketing_version")"

  local target_meta
  target_meta="$("${TAG_VALIDATOR}" --tag "${target_tag}")"
  local target_channel
  target_channel="$(extract_field "${target_meta}" "channel")"
  local target_mkt_ver
  target_mkt_ver="$(extract_field "${target_meta}" "marketing_version")"

  if [[ "${rc_channel}" != "rc" ]]; then
    err "rc_tag '${rc_tag}' must be an RC tag (ios-vX.Y.Z-rc.N)."
    exit 1
  fi

  if [[ "${target_channel}" != "stable" ]]; then
    err "target_tag '${target_tag}' must be a stable tag (ios-vX.Y.Z)."
    exit 1
  fi

  if [[ "${rc_mkt_ver}" != "${target_mkt_ver}" ]]; then
    err "rc_tag '${rc_tag}' (${rc_mkt_ver}) does not match" \
      "target_tag '${target_tag}' (${target_mkt_ver})."
    exit 1
  fi

  trap cleanup EXIT
  trap 'cleanup; exit 130' INT
  trap 'cleanup; exit 143' TERM
  local record_label="${record_path}"
  if [[ -n "${record_ref}" ]]; then
    TEMP_FILE="$(mktemp "${TMPDIR:-/tmp}/ios-rc-record.XXXXXX")"
    record_label="${record_ref}:${RECORDS_DIR_REL}/${rc_tag}.json"
    load_record_from_git_ref "${record_ref}" "${rc_tag}" "${TEMP_FILE}"
    record_path="${TEMP_FILE}"
  fi

  validate_record_json \
    "${record_path}" \
    "${rc_tag}" \
    "${rc_mkt_ver}" \
    "${build_number}" \
    "${commit_sha}" \
    "${record_label}"

  local verified_output
  verified_output="$(cat <<EOF
rc_tag=${rc_tag}
target_tag=${target_tag}
marketing_version=${rc_mkt_ver}
build_number=${build_number}
commit_sha=${commit_sha}
rc_record_verified=true
EOF
)"

  if [[ -n "${github_output}" ]]; then
    printf '%s\n' "${verified_output}" >>"${github_output}"
  else
    printf '%s\n' "${verified_output}"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
