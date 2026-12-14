#!/usr/bin/env python3
"""PurePT Companion Native Messaging host (pure Python 3 stdlib).

Implements Chrome/Edge/Brave/Arc Native Messaging framing (4-byte LE uint32)
with strict action allowlisting, bounded-depth bencode validation, safe temp
file handoff, and loopback-only duplicate checking.
"""

from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import re
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any

MAX_MESSAGE_BYTES = 24 * 1024 * 1024
MAX_TORRENT_BYTES = 16 * 1024 * 1024
MAX_BENCODE_DEPTH = 64
MAX_TARGET_URL_LENGTH = 16384
STALE_TORRENT_AGE_SECONDS = 3600
DEFAULT_RPC_URL = "http://127.0.0.1:9091/transmission/rpc"

SENSITIVE_PARAM_RE = re.compile(
  r"(?i)([?&](?:passkey|torrent_pass|authkey|api_key|apikey|password|passwd|"
  r"secret|token|auth|key|pid|pk|pwd|sig|sign|pass)=)([^&\s]+)"
)
AUTH_HEADER_RE = re.compile(
  r"(?i)(Authorization\s*:\s*(?:Basic|Bearer|Token)\s+)([^\s,;]+)"
)


def redact_text(text: str) -> str:
  """Redact passkeys, credentials, and Authorization headers from text."""
  redacted = SENSITIVE_PARAM_RE.sub(r"\1[REDACTED]", str(text))
  redacted = AUTH_HEADER_RE.sub(r"\1[REDACTED]", redacted)
  return redacted


def read_message(stream: Any) -> dict[str, Any] | None:
  """Read one Native Messaging JSON object from a binary stream."""
  header = stream.read(4)
  if not header:
    return None
  if len(header) != 4:
    raise ValueError("Truncated Native Messaging length header")
  (length,) = struct.unpack("<I", header)
  if length == 0 or length > MAX_MESSAGE_BYTES:
    raise ValueError(f"Invalid Native Messaging payload length: {length}")
  payload = stream.read(length)
  if len(payload) != length:
    raise ValueError("Truncated Native Messaging payload")
  decoded = json.loads(payload.decode("utf-8"))
  if not isinstance(decoded, dict):
    raise ValueError("Native Messaging payload must be a JSON object")
  return decoded


def write_message(stream: Any, payload: dict[str, Any]) -> None:
  """Write one Native Messaging JSON object to a binary stream."""
  encoded = json.dumps(payload, separators=(",", ":")).encode("utf-8")
  if len(encoded) > MAX_MESSAGE_BYTES:
    raise ValueError("Response exceeds maximum Native Messaging payload size")
  stream.write(struct.pack("<I", len(encoded)))
  stream.write(encoded)
  stream.flush()


def parse_bencode_torrent(data: bytes) -> dict[str, Any]:
  """Validate .torrent bencode structure (depth <= 64) and compute SHA-1 infoHash."""
  if not data:
    raise ValueError("Empty .torrent payload")
  if len(data) > MAX_TORRENT_BYTES:
    raise ValueError(f"Torrent payload exceeds {MAX_TORRENT_BYTES} bytes")

  head = data[:64].lstrip().lower()
  if head.startswith(b"<!doctype") or head.startswith(b"<html") or head.startswith(b"<?xml"):
    raise ValueError("Response is HTML rather than a valid .torrent file")
  if data[0:1] != b"d":
    raise ValueError("Invalid .torrent file: root must be a bencode dictionary")

  offset = 0
  info_start = -1
  info_end = -1

  def read_bytes() -> bytes:
    nonlocal offset
    colon = data.find(b":", offset)
    if colon == -1:
      raise ValueError("Malformed bencode byte string")
    len_bytes = data[offset:colon]
    if not len_bytes.isdigit() or (len(len_bytes) > 1 and len_bytes.startswith(b"0")):
      raise ValueError("Invalid bencode string length")
    length = int(len_bytes)
    start = colon + 1
    end = start + length
    if end > len(data):
      raise ValueError("Truncated bencode string")
    offset = end
    return data[start:end]

  def decode(depth: int) -> Any:
    nonlocal offset, info_start, info_end
    if depth > MAX_BENCODE_DEPTH:
      raise ValueError(f"Bencode nesting depth exceeds {MAX_BENCODE_DEPTH}")
    if offset >= len(data):
      raise ValueError("Unexpected end of bencode data")

    ch = data[offset : offset + 1]
    if ch == b"i":
      offset += 1
      end = data.find(b"e", offset)
      if end == -1:
        raise ValueError("Unterminated bencode integer")
      raw_int = data[offset:end]
      if not re.fullmatch(rb"-?(?:0|[1-9]\d*)", raw_int):
        raise ValueError("Invalid bencode integer")
      offset = end + 1
      return int(raw_int)

    if ch == b"l":
      offset += 1
      items = []
      while offset < len(data) and data[offset : offset + 1] != b"e":
        items.append(decode(depth + 1))
      if offset >= len(data) or data[offset : offset + 1] != b"e":
        raise ValueError("Unterminated bencode list")
      offset += 1
      return items

    if ch == b"d":
      offset += 1
      mapping: dict[bytes, Any] = {}
      while offset < len(data) and data[offset : offset + 1] != b"e":
        key = read_bytes()
        val_start = offset
        val = decode(depth + 1)
        val_end = offset
        if depth == 0 and key == b"info":
          info_start = val_start
          info_end = val_end
        mapping[key] = val
      if offset >= len(data) or data[offset : offset + 1] != b"e":
        raise ValueError("Unterminated bencode dictionary")
      offset += 1
      return mapping

    if b"0" <= ch <= b"9":
      return read_bytes()

    raise ValueError("Invalid bencode token")

  root = decode(0)
  if offset != len(data) or not isinstance(root, dict):
    raise ValueError("Invalid .torrent file: malformed root dictionary")
  if not isinstance(root.get(b"info"), dict) or info_start < 0 or info_end <= info_start:
    raise ValueError("Invalid .torrent file: missing info dictionary")

  info_hash = hashlib.sha1(data[info_start:info_end]).hexdigest()
  return {"infoHash": info_hash}


def sanitize_filename(raw_name: str | None) -> str:
  """Sanitize filename to prevent path traversal or control characters."""
  cleaned = re.sub(r"[\x00-\x1f\x7f]", "", str(raw_name or ""))
  cleaned = cleaned.replace("/", "_").replace("\\", "_")
  cleaned = re.sub(r"\.\.+", ".", cleaned).strip()
  if not cleaned or cleaned in {".", ".."}:
    cleaned = "download.torrent"
  if not cleaned.lower().endswith(".torrent"):
    cleaned = f"{cleaned}.torrent"
  if len(cleaned) > 200:
    cleaned = f"{cleaned[:192]}.torrent"
  return cleaned


def validate_purept_url(raw_url: str) -> str:
  """Validate purept:// URL against #51 strict allowlist."""
  url = str(raw_url or "").strip()
  if (
    not url
    or re.search(r"[\x00-\x1f\x7f]", url)
    or re.search(r"[\x00-\x1f\x7f]", urllib.parse.unquote(url))
  ):
    raise ValueError("Invalid purept:// URL")
  parsed = urllib.parse.urlparse(url)
  if parsed.scheme.lower() != "purept":
    raise ValueError("URL scheme must be purept://")

  action = parsed.netloc.lower()
  if action in {"", "open", "create", "create-torrent"}:
    return url
  if action != "add":
    raise ValueError(f"Unsupported purept:// action: {action}")

  raw_params = urllib.parse.parse_qs(parsed.query, keep_blank_values=False)
  params: dict[str, list[str]] = {}
  for k, vals in raw_params.items():
    params.setdefault(k.lower(), []).extend(vals)

  target = ""
  for key in ("url", "uri", "magnet"):
    vals = params.get(key)
    if vals:
      target = vals[0]
      break

  if not target or len(target) > MAX_TARGET_URL_LENGTH:
    raise ValueError("Missing or oversized target URL in purept://add")
  if re.search(r"[\x00-\x1f\x7f]", target):
    raise ValueError("Target URL contains control characters")

  lower_target = target.lower()
  if lower_target.startswith("magnet:?"):
    pass
  elif lower_target.startswith("http://") or lower_target.startswith("https://"):
    parsed_target = urllib.parse.urlparse(target)
    if parsed_target.scheme.lower() not in {"http", "https"} or not parsed_target.hostname:
      raise ValueError("HTTP(S) target URL must include a valid host")
  else:
    raise ValueError("purept://add target must use magnet:, http://, or https://")

  for dir_key in ("dir", "download-dir", "downloaddir"):
    for dir_val in params.get(dir_key, []):
      if re.search(r"[\x00-\x1f\x7f]", dir_val):
        raise ValueError("Download directory contains control characters")
      if not dir_val.startswith("/") or ".." in dir_val.split("/"):
        raise ValueError("Invalid download directory in purept://add")

  for label_key in ("labels", "label"):
    for label_val in params.get(label_key, []):
      if re.search(r"[\x00-\x1f\x7f]", label_val):
        raise ValueError("Label contains control characters")

  return url


def ensure_private_staging_dir(base_tmp: str | None = None) -> Path:
  """Create or verify a private 0700 staging directory owned by current UID."""
  root = Path(base_tmp or tempfile.gettempdir())
  staging = root / f"purept-companion-{os.getuid()}"
  if staging.is_symlink():
    raise RuntimeError("Staging directory must not be a symlink")
  if not staging.exists():
    staging.mkdir(mode=0o700, parents=True, exist_ok=True)
  st = os.lstat(staging)
  if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
    raise RuntimeError("Staging path is not a valid directory")
  if st.st_uid != os.getuid():
    raise RuntimeError("Staging directory has unexpected owner")
  os.chmod(staging, 0o700)

  now = time.time()
  for entry in staging.iterdir():
    if entry.suffix == ".torrent" and not entry.is_symlink():
      try:
        if now - entry.stat().st_mtime > STALE_TORRENT_AGE_SECONDS:
          entry.unlink(missing_ok=True)
      except OSError:
        pass
  return staging


def default_open_runner(args: list[str]) -> int:
  """Invoke /usr/bin/open without shell interpolation."""
  proc = subprocess.run(args, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
  return proc.returncode


def is_purept_installed() -> bool:
  """Check if PurePT.app exists in standard macOS Applications folders."""
  candidates = [
    Path("/Applications/PurePT.app"),
    Path.home() / "Applications" / "PurePT.app",
  ]
  return any(path.exists() for path in candidates)


def load_loopback_rpc_config(config_path: Path | None = None) -> dict[str, str]:
  """Load optional ~/.config/purept/companion-host.json, enforcing loopback-only RPC."""
  path = config_path or (Path.home() / ".config" / "purept" / "companion-host.json")
  rpc_url = DEFAULT_RPC_URL
  username = ""
  password = ""
  if path.exists():
    raw = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(raw, dict):
      rpc_url = str(raw.get("rpcUrl") or DEFAULT_RPC_URL)
      username = str(raw.get("username") or "")
      password = str(raw.get("password") or "")

  parsed = urllib.parse.urlparse(rpc_url)
  host = (parsed.hostname or "").lower()
  if parsed.scheme not in {"http", "https"} or host not in {"127.0.0.1", "localhost", "::1"}:
    raise ValueError("Native host check_duplicates only permits loopback RPC URLs")

  return {"rpcUrl": rpc_url, "username": username, "password": password}


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
  """Refuse HTTP redirects to prevent leaking Basic Auth credentials."""

  def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
    raise urllib.error.HTTPError(req.full_url, code, "Redirects are disabled", headers, fp)


_NO_REDIRECT_OPENER = urllib.request.build_opener(_NoRedirectHandler())
_MAX_SESSION_CACHE_ENTRIES = 32
_SESSION_ID_CACHE: dict[str, str] = {}


def clear_session_id_cache() -> None:
  """Clear cached Transmission session IDs (used by unit tests)."""
  _SESSION_ID_CACHE.clear()


def _set_cached_session_id(rpc_url: str, session_id: str) -> None:
  if not rpc_url or not session_id:
    return
  _SESSION_ID_CACHE.pop(rpc_url, None)
  _SESSION_ID_CACHE[rpc_url] = session_id
  if len(_SESSION_ID_CACHE) > _MAX_SESSION_CACHE_ENTRIES:
    oldest = next(iter(_SESSION_ID_CACHE))
    _SESSION_ID_CACHE.pop(oldest, None)


def check_duplicates_rpc(
  hashes: list[str], config_path: Path | None = None
) -> dict[str, Any]:
  """Query local loopback Transmission RPC for matching infoHashes."""
  valid_hashes = [
    h.strip().lower()
    for h in hashes
    if isinstance(h, str) and re.fullmatch(r"[a-fA-F0-9]{40}", h.strip())
  ][:200]
  if not valid_hashes:
    return {"ok": True, "matches": {}}

  try:
    cfg = load_loopback_rpc_config(config_path)
  except Exception as exc:
    return {"ok": False, "errorCode": "invalid_config", "message": redact_text(str(exc)), "matches": {}}

  payload = json.dumps(
    {
      "method": "torrent-get",
      "arguments": {
        "ids": valid_hashes,
        "fields": ["hashString", "status", "percentDone"],
      },
    }
  ).encode("utf-8")

  headers = {"Content-Type": "application/json"}
  if cfg["username"] or cfg["password"]:
    token = base64.b64encode(f"{cfg['username']}:{cfg['password']}".encode("utf-8")).decode("ascii")
    headers["Authorization"] = f"Basic {token}"

  session_id = _SESSION_ID_CACHE.get(cfg["rpcUrl"], "")
  for attempt in range(2):
    req_headers = dict(headers)
    if session_id:
      req_headers["X-Transmission-Session-Id"] = session_id
    req = urllib.request.Request(cfg["rpcUrl"], data=payload, headers=req_headers, method="POST")
    try:
      with _NO_REDIRECT_OPENER.open(req, timeout=2.0) as resp:
        body = json.loads(resp.read().decode("utf-8"))
        torrents = body.get("arguments", {}).get("torrents", [])
        wanted = set(valid_hashes)
        matches: dict[str, dict[str, Any]] = {}
        for item in torrents:
          if not isinstance(item, dict):
            continue
          h = str(item.get("hashString") or "").strip().lower()
          if h in wanted:
            matches[h] = {
              "status": item.get("status", 0),
              "percentDone": item.get("percentDone", 0),
            }
        return {"ok": True, "matches": matches}
    except urllib.error.HTTPError as err:
      if err.code == 409 and attempt == 0:
        session_id = err.headers.get("X-Transmission-Session-Id", "")
        if session_id:
          _set_cached_session_id(cfg["rpcUrl"], session_id)
          continue
      if err.code in {401, 403}:
        return {"ok": False, "errorCode": "auth_required", "matches": {}}
      return {"ok": False, "errorCode": f"http_{err.code}", "matches": {}}
    except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError):
      return {"ok": False, "errorCode": "daemon_unreachable", "matches": {}}

  return {"ok": False, "errorCode": "daemon_unreachable", "matches": {}}


def handle_request(
  request: dict[str, Any],
  *,
  open_runner: Any = default_open_runner,
  base_tmp: str | None = None,
  rpc_config_path: Path | None = None,
) -> dict[str, Any]:
  """Handle one validated Native Messaging request."""
  action = request.get("action")

  if action == "ping":
    return {"ok": True, "protocolVersion": 1, "appInstalled": is_purept_installed()}

  if action == "open_purept_url":
    url = validate_purept_url(str(request.get("url") or ""))
    rc = open_runner(["/usr/bin/open", url])
    if rc != 0:
      return {"ok": False, "errorCode": "open_failed", "message": "Failed to launch PurePT URL"}
    return {"ok": True}

  if action == "handoff_torrent":
    b64 = request.get("metainfoBase64")
    if not isinstance(b64, str) or not b64:
      raise ValueError("metainfoBase64 is required")
    raw_bytes = base64.b64decode(b64, validate=True)
    meta = parse_bencode_torrent(raw_bytes)
    filename = sanitize_filename(request.get("filename"))
    staging = ensure_private_staging_dir(base_tmp)
    unique_name = f"{uuid.uuid4().hex[:8]}-{filename}"
    target_path = staging / unique_name
    fd = os.open(target_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
      with os.fdopen(fd, "wb") as handle:
        handle.write(raw_bytes)
    except Exception:
      target_path.unlink(missing_ok=True)
      raise

    rc = open_runner(["/usr/bin/open", "-b", "com.purept.app", str(target_path)])
    if rc != 0:
      rc = open_runner(["/usr/bin/open", "-a", "PurePT", str(target_path)])
    if rc != 0:
      return {"ok": False, "errorCode": "open_failed", "message": "Failed to open .torrent in PurePT"}
    return {"ok": True, "infoHash": meta["infoHash"]}

  if action == "check_duplicates":
    hashes = request.get("hashes")
    if not isinstance(hashes, list):
      raise ValueError("hashes must be a list")
    return check_duplicates_rpc(hashes, config_path=rpc_config_path)

  return {"ok": False, "errorCode": "unsupported_action", "message": "Unsupported action"}


def main() -> int:
  stdin = sys.stdin.buffer
  stdout = sys.stdout.buffer
  while True:
    try:
      msg = read_message(stdin)
      if msg is None:
        return 0
      response = handle_request(msg)
      write_message(stdout, response)
    except Exception as exc:
      write_message(
        stdout,
        {"ok": False, "errorCode": "request_error", "message": redact_text(str(exc))},
      )


if __name__ == "__main__":
  sys.exit(main())
