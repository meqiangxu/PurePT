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
import unicodedata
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

REDACTED = "REDACTED"
MAX_NESTED_URL_DEPTH = 8

COMPOUND_SENSITIVE_STEMS = (
  "passkey",
  "torrent_pass",
  "authkey",
  "rsskey",
  "dlkey",
  "passhash",
  "downhash",
  "session_id",
  "session-id",
  "sessionid",
  "api_key",
  "apikey",
  "password",
  "passwd",
  "secret",
  "token",
  "auth",
)
DELIMITED_SENSITIVE_KEYS = frozenset({
  "key",
  "pid",
  "pk",
  "pwd",
  "sid",
  "sig",
  "sign",
  "pass",
})
EXPLICIT_SECRET_PATH_LABELS = frozenset({
  "passkey",
  "torrent_pass",
  "pid",
  "auth",
  "authkey",
  "rsskey",
  "dlkey",
  "passhash",
  "downhash",
  "sid",
  "session_id",
  "session-id",
  "sessionid",
  "token",
  "key",
  "apikey",
  "api_key",
  "pk",
  "secret",
  "password",
  "passwd",
  "pwd",
  "sig",
  "sign",
})
BENIGN_ROUTING_WORDS = frozenset({
  "tracker",
  "bt",
  "bittorrent",
  "torrent",
  "torrents",
  "api",
  "rpc",
  "public",
  "private",
  "ssl",
  "tls",
  "ipv4",
  "ipv6",
  "http",
  "https",
  "udp",
  "ws",
  "wss",
  "php",
  "cgi-bin",
  "transmission",
  "redacted",
})
SCRIPT_EXTENSIONS = (
  ".php",
  ".cgi",
  ".py",
  ".pl",
  ".aspx",
  ".asp",
  ".jsp",
  ".html",
  ".htm",
  ".torrent",
)
BENIGN_SECRET_STATUS_WORDS = frozenset({
  "invalid",
  "unknown",
  "missing",
  "expired",
  "disabled",
  "enabled",
  "required",
  "failed",
  "error",
  "denied",
  "rejected",
  "blocked",
  "banned",
  "unregistered",
  "unauthorized",
  "forbidden",
  "not",
  "none",
  "null",
  "nil",
  "empty",
  "true",
  "false",
  "ok",
  "valid",
  "redacted",
  "please",
  "check",
  "reset",
  "mismatch",
  "bearer",
  "basic",
})

_URL_MATCH_RE = re.compile(
  r"(?i)\b(?:https?|wss?|udp|ftp|purept)://[^\s'\"<>]+|\bmagnet:\?[^\s'\"<>]+"
)
_SCHEMELESS_USERINFO_URL_RE = re.compile(
  r"(?i)(?:^|(?<=[\s(\[{\"']))(?!mailto:)[^\s/@:'\"<>]+:[^\s/@'\"<>]+@[^\s'\"<>]+"
)
_SCHEMELESS_HOST_PATTERN = (
  r"(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}"
  r"|(?:\d{1,3}\.){3}\d{1,3}|localhost|\[[0-9a-fA-F:]+\])"
)
_SCHEMELESS_HOST_URL_RE = re.compile(
  rf"(?<![A-Za-z0-9._~:/@-]){_SCHEMELESS_HOST_PATTERN}(?::\d{{1,5}})?/[^\s'\"<>]+"
)
_SCHEMELESS_PATH_RE = re.compile(r"(?<![A-Za-z0-9._~:/-])/(?:[^\s'\"<>?#)]+)")
_ENCODED_KEY_VALUE_RE = re.compile(
  r"(?i)(%3F|%26)([a-z0-9_-]+)%3D((?:(?!%26|%23)[^\s&;\"'#])+)"
)
_AUTH_HEADER_RE = re.compile(
  r"(?i)(\bauthorization\s*:\s*(?:(?:bearer|basic|token)\s+)?)([^\s,;\"']+)"
)
_BEARER_TOKEN_RE = re.compile(r"(?i)(\b(?:bearer|basic)\s+)([A-Za-z0-9._~+/=-]{8,})")
_JSON_KEY_VALUE_RE = re.compile(
  r"(?i)([\"'])([a-z0-9_-]+)\1(\s*:\s*)(?:([\"'])((?:\\.|(?!\4)[^\\])*)\4|([A-Za-z0-9._~+/=-]+))"
)
_COLON_KEY_VALUE_RE = re.compile(
  r"(?:^|(?<=[\s(\[{\"',;]))([a-zA-Z0-9_-]+)(\s*:\s*)"
  r"(?:(['\"])((?:\\.|(?!\3)[^\\])+)\3|([^\s\"',);\]{}#]+))"
)
_SPACE_KEY_VALUE_RE = re.compile(
  r"(?:^|(?<=[\s(\[{\"',;]))([a-zA-Z0-9_-]+)([ \t]+)"
  r"(?:(['\"])((?:\\.|(?!\3)[^\\])+)\3|([^\s\"',);\]{}#:=]+))"
)
_KEY_VALUE_RE = re.compile(
  r"(?i)((?:^|[?&\s,(;\[{:'\"])(?:(?:set-)?cookie\s*=\s*)?([a-z0-9_-]+)\s*=\s*)"
  r"(?:(['\"])((?:\\.|(?!\3)[^\\])*)\3|([^&\s\"',);\]{}#]+))"
)
_UUID_RE = re.compile(
  r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.IGNORECASE
)
_HEX16_RE = re.compile(r"^[0-9a-f]{16,}$", re.IGNORECASE)
_VERSION_SEGMENT_RE = re.compile(r"^v\d+$")
_MAGNET_URL_PARAM_RE = re.compile(r"^(?:tr|ws|as|xs|mt)(?:\.\d+)?$")
_PCT_SEQ_RE = re.compile(r"(?:%[0-9a-fA-F]{2})+")
_SIMPLE_TRAILING_PUNCTUATION = frozenset({".", ",", ";", ":", "!", "?"})


def _decode_percent_safe(value: str) -> str:
  def decode_seq(match: re.Match[str]) -> str:
    seq = match.group(0)
    try:
      return urllib.parse.unquote(seq, encoding="utf-8", errors="strict")
    except UnicodeDecodeError:
      def decode_single(byte_match: re.Match[str]) -> str:
        token = byte_match.group(0)
        raw_byte = int(token[1:], 16)
        return chr(raw_byte) if raw_byte < 0x80 else token

      return re.sub(r"%[0-9a-fA-F]{2}", decode_single, seq)

  return _PCT_SEQ_RE.sub(decode_seq, str(value))


def _is_sensitive_param_name(raw_key: str) -> bool:
  lower = str(raw_key or "").strip().lower()
  if not lower:
    return False
  if any(stem in lower for stem in COMPOUND_SENSITIVE_STEMS):
    return True
  return any(part in DELIMITED_SENSITIVE_KEYS for part in re.split(r"[_-]+", lower))


def _is_endpoint_segment(lower_segment: str) -> bool:
  return (
    lower_segment in {"announce", "scrape"}
    or lower_segment.startswith("announce.")
    or lower_segment.startswith("scrape.")
  )


def _is_tracker_php_segment(lower_segment: str) -> bool:
  return lower_segment == "tracker.php"


def _is_benign_routing_segment(lower_segment: str) -> bool:
  if lower_segment in BENIGN_ROUTING_WORDS or _VERSION_SEGMENT_RE.match(lower_segment):
    return True
  if "-" in lower_segment and not _UUID_RE.match(lower_segment):
    parts = lower_segment.split("-")
    if parts and all(
      part
      and (
        part in BENIGN_ROUTING_WORDS
        or _is_endpoint_segment(part)
        or _VERSION_SEGMENT_RE.match(part)
      )
      for part in parts
    ):
      return True
  return False


def _has_script_extension(lower_segment: str) -> bool:
  return any(lower_segment.endswith(ext) for ext in SCRIPT_EXTENSIONS)


def _is_high_entropy_token(segment: str) -> bool:
  if _UUID_RE.match(segment) or _HEX16_RE.match(segment):
    return True
  if len(segment) < 16 or "." in segment:
    return False
  if not re.fullmatch(r"[A-Za-z0-9_-]+", segment):
    return False
  return bool(re.search(r"[A-Za-z]", segment) and re.search(r"\d", segment))


def _is_likely_space_delimited_secret_token(value: str) -> bool:
  lower = value.lower()
  if not value or lower == "redacted" or lower in BENIGN_SECRET_STATUS_WORDS:
    return False
  if _is_high_entropy_token(value):
    return True
  if not re.fullmatch(r"[A-Za-z0-9_+\-/=.]+", value):
    return False
  if re.fullmatch(r"\d{4,}", value):
    return True
  if len(value) >= 6 and re.search(r"\d", value):
    return True
  has_upper = bool(re.search(r"[A-Z]", value))
  has_lower = bool(re.search(r"[a-z]", value))
  has_punct = bool(re.search(r"[_+\-/=.]", value))
  return len(value) >= 12 and ((has_upper and has_lower) or has_punct)


def _is_safe_urn(value: str) -> bool:
  lower = _decode_percent_safe(value).lower()
  return (
    lower.startswith("urn:")
    and "://" not in lower
    and "magnet:?" not in lower
    and "@" not in lower
    and "?" not in lower
    and "=" not in lower
  )


def _redact_path(path: str, is_known_tracker_url: bool) -> str:
  if not path or "/" not in path:
    return path
  raw_components = path.split("/")
  non_empty_indices = [i for i, comp in enumerate(raw_components) if comp]
  if not non_empty_indices:
    return path

  segments = [raw_components[i] for i in non_empty_indices]
  should_redact = [False] * len(segments)
  for index, segment in enumerate(segments):
    lower = segment.lower()
    if index > 0:
      prev_lower = segments[index - 1].lower()
      if prev_lower in EXPLICIT_SECRET_PATH_LABELS and not _is_endpoint_segment(lower):
        should_redact[index] = True
        continue
    if (
      _is_endpoint_segment(lower)
      or _is_tracker_php_segment(lower)
      or _is_benign_routing_segment(lower)
      or _has_script_extension(lower)
    ):
      continue
    if any(
      _is_endpoint_segment(segments[j].lower()) or _is_tracker_php_segment(segments[j].lower())
      for j in range(index)
    ):
      should_redact[index] = True
      continue
    if index + 1 < len(segments) and _is_endpoint_segment(segments[index + 1].lower()):
      if len(segment) >= 8 or re.search(r"\d", segment):
        should_redact[index] = True
        continue
    has_following_endpoint = any(
      _is_endpoint_segment(segments[j].lower()) for j in range(index + 1, len(segments))
    )
    if (has_following_endpoint or is_known_tracker_url) and _is_high_entropy_token(segment):
      should_redact[index] = True

  for seg_idx, comp_idx in enumerate(non_empty_indices):
    if should_redact[seg_idx]:
      raw_components[comp_idx] = REDACTED
  return "/".join(raw_components)


def _redact_userinfo_in_authority(authority: str) -> str:
  if "@" not in authority:
    return authority
  userinfo, host_part = authority.rsplit("@", 1)
  if ":" in userinfo:
    return f"{REDACTED}:{REDACTED}@{host_part}"
  return f"{REDACTED}@{host_part}"


def _redact_base_authority_and_path(base: str, is_known_tracker_url: bool) -> str:
  scheme_sep = base.find("://")
  if scheme_sep != -1:
    scheme_prefix = base[: scheme_sep + 3]
    remainder = base[scheme_sep + 3 :]
    slash_idx = remainder.find("/")
    authority = remainder if slash_idx == -1 else remainder[:slash_idx]
    path = "" if slash_idx == -1 else remainder[slash_idx:]
    redacted_path = _redact_path(path, is_known_tracker_url) if path else ""
    return scheme_prefix + _redact_userinfo_in_authority(authority) + redacted_path
  if base.startswith("/"):
    return _redact_path(base, is_known_tracker_url)
  slash_idx = base.find("/")
  first_part = base if slash_idx == -1 else base[:slash_idx]
  path = "" if slash_idx == -1 else base[slash_idx:]
  redacted_path = _redact_path(path, is_known_tracker_url) if path else ""
  return _redact_userinfo_in_authority(first_part) + redacted_path


def _redact_nested_url_value(
  raw_key: str, raw_value: str, depth: int, allow_urn: bool
) -> str:
  decoded_target = _decode_percent_safe(raw_value)
  if depth >= MAX_NESTED_URL_DEPTH:
    if allow_urn and _is_safe_urn(decoded_target):
      return f"{raw_key}={raw_value}"
    return f"{raw_key}={REDACTED}"
  redacted_target = redact_url(decoded_target, is_known_tracker_url=True, _depth=depth + 1)
  was_percent_encoded = "%" in raw_value and decoded_target != raw_value
  if was_percent_encoded:
    return f"{raw_key}={urllib.parse.quote(redacted_target, safe='')}"
  return f"{raw_key}={redacted_target}"


def _redact_query_string(query: str, is_purept_scheme: bool = False, depth: int = 0) -> str:
  out: list[str] = []
  for pair in query.split("&"):
    eq_idx = pair.find("=")
    if eq_idx == -1:
      out.append(pair)
      continue
    raw_key = pair[:eq_idx]
    raw_value = pair[eq_idx + 1 :]
    decoded_key = _decode_percent_safe(raw_key)
    if _is_sensitive_param_name(decoded_key):
      out.append(f"{raw_key}={REDACTED}")
      continue
    if is_purept_scheme and decoded_key.lower() in {"url", "uri", "magnet"} and raw_value:
      out.append(_redact_nested_url_value(raw_key, raw_value, depth, False))
      continue
    out.append(pair)
  return "&".join(out)


def _redact_fragment(
  fragment: str, is_known_tracker_url: bool, is_purept_scheme: bool = False, depth: int = 0
) -> str:
  q_idx = fragment.find("?")
  if q_idx != -1:
    prefix = fragment[:q_idx]
    query = fragment[q_idx + 1 :]
    redacted_prefix = _redact_path(prefix, is_known_tracker_url) if "/" in prefix else prefix
    return f"{redacted_prefix}?{_redact_query_string(query, is_purept_scheme, depth)}"
  if "=" in fragment:
    return _redact_query_string(fragment, is_purept_scheme, depth)
  if "/" in fragment:
    return _redact_path(fragment, is_known_tracker_url)
  return fragment


def _split_base_query_fragment(raw_url: str) -> tuple[str, str | None, str | None]:
  first_q = raw_url.find("?")
  first_f = raw_url.find("#")
  if first_q != -1 and first_f != -1:
    if first_q < first_f:
      return raw_url[:first_q], raw_url[first_q + 1 : first_f], raw_url[first_f + 1 :]
    return raw_url[:first_f], None, raw_url[first_f + 1 :]
  if first_q != -1:
    return raw_url[:first_q], raw_url[first_q + 1 :], None
  if first_f != -1:
    return raw_url[:first_f], None, raw_url[first_f + 1 :]
  return raw_url, None, None


def _redact_malformed_or_schemeless_url(
  raw_url: str, is_known_tracker_url: bool, depth: int = 0
) -> str:
  base, query_part, fragment_part = _split_base_query_fragment(raw_url)
  is_purept = base.lower().startswith("purept://")
  output = _redact_base_authority_and_path(base, is_known_tracker_url)
  if query_part is not None:
    output += f"?{_redact_query_string(query_part, is_purept, depth)}"
  if fragment_part is not None:
    output += f"#{_redact_fragment(fragment_part, is_known_tracker_url, is_purept, depth)}"
  return output


def _redact_magnet_uri(raw_uri: str, depth: int = 0) -> str:
  prefix_len = len("magnet:?")
  prefix = raw_uri[:prefix_len]
  rest = raw_uri[prefix_len:]
  hash_idx = rest.find("#")
  query_part = rest if hash_idx == -1 else rest[:hash_idx]
  fragment_part = None if hash_idx == -1 else rest[hash_idx + 1 :]

  pairs: list[str] = []
  for raw_segment in query_part.split("&"):
    eq_idx = raw_segment.find("=")
    if eq_idx == -1:
      pairs.append(raw_segment)
      continue
    name = raw_segment[:eq_idx]
    value = raw_segment[eq_idx + 1 :]
    decoded_name = _decode_percent_safe(name)
    if _is_sensitive_param_name(decoded_name):
      pairs.append(f"{name}={REDACTED}")
      continue
    if _MAGNET_URL_PARAM_RE.match(decoded_name.lower()):
      pairs.append(_redact_nested_url_value(name, value, depth, True))
      continue
    pairs.append(raw_segment)

  output = prefix + "&".join(pairs)
  if fragment_part is not None:
    output += f"#{_redact_fragment(fragment_part, True, False, depth)}"
  return output


def redact_url(raw_url: str, *, is_known_tracker_url: bool = True, _depth: int = 0) -> str:
  """Redact userinfo, passkeys, and secret path/query segments from a URL."""
  text = str(raw_url if raw_url is not None else "")
  trimmed = text.strip()
  if not trimmed:
    return text
  # Trailing whitespace can hide a final path passkey from token checks.
  url = trimmed if is_known_tracker_url else text

  if url.lower().startswith("magnet:?"):
    return _redact_magnet_uri(url, _depth)

  if (
    "://" not in url
    and "/" not in url
    and "?" not in url
    and re.search(r"(?i)%(?:2f|3a|3d|3f|26|40)", url)
  ):
    decoded = _decode_percent_safe(url)
    if decoded != url:
      if _depth >= MAX_NESTED_URL_DEPTH:
        return REDACTED
      redacted = redact_url(
        decoded, is_known_tracker_url=is_known_tracker_url, _depth=_depth + 1
      )
      return urllib.parse.quote(redacted, safe="")

  if "://" in url:
    try:
      parsed = urllib.parse.urlsplit(url)
      _ = parsed.port
      if parsed.netloc:
        redacted_netloc = _redact_userinfo_in_authority(parsed.netloc)
        redacted_path = _redact_path(parsed.path, is_known_tracker_url) if parsed.path else ""
        is_purept = parsed.scheme.lower() == "purept"
        redacted_query = (
          _redact_query_string(parsed.query, is_purept, _depth) if parsed.query else ""
        )
        redacted_frag = (
          _redact_fragment(parsed.fragment, is_known_tracker_url, is_purept, _depth)
          if parsed.fragment
          else ""
        )
        return urllib.parse.urlunsplit(
          (parsed.scheme, redacted_netloc, redacted_path, redacted_query, redacted_frag)
        )
    except ValueError:
      return _redact_malformed_or_schemeless_url(url, is_known_tracker_url, _depth)

  return _redact_malformed_or_schemeless_url(url, is_known_tracker_url, _depth)


def _split_trailing_punctuation(candidate: str) -> tuple[str, str]:
  core = candidate
  trailing = ""
  while core:
    last = core[-1]
    if last in _SIMPLE_TRAILING_PUNCTUATION:
      trailing = last + trailing
      core = core[:-1]
      continue
    if last == ")" and core.count(")") > core.count("("):
      trailing = last + trailing
      core = core[:-1]
      continue
    if last == "]" and core.count("]") > core.count("["):
      trailing = last + trailing
      core = core[:-1]
      continue
    if last == "}" and core.count("}") > core.count("{"):
      trailing = last + trailing
      core = core[:-1]
      continue
    break
  return core, trailing


def _redact_json_kv_pairs(text: str) -> str:
  def repl(match: re.Match[str]) -> str:
    key_quote, key, sep, val_quote, quoted_val, unquoted_val = match.groups()
    if not _is_sensitive_param_name(key):
      return match.group(0)
    if val_quote is not None and quoted_val is not None:
      if not quoted_val or quoted_val.lower() == "redacted":
        return match.group(0)
      return f"{key_quote}{key}{key_quote}{sep}{val_quote}{REDACTED}{val_quote}"
    if unquoted_val is not None:
      if unquoted_val.lower() in {"null", "true", "false", "redacted"}:
        return match.group(0)
      return f"{key_quote}{key}{key_quote}{sep}{REDACTED}"
    return match.group(0)

  return _JSON_KEY_VALUE_RE.sub(repl, text)


def _redact_delimited_kv_pairs(
  text: str, regex: re.Pattern[str], mode: str
) -> str:
  matches: list[re.Match[str]] = []
  pos = 0
  while pos < len(text):
    match = regex.search(text, pos)
    if not match:
      break
    key_idx = 2 if mode == "eq" else 1
    key = match.group(key_idx)
    if key and _is_sensitive_param_name(key):
      matches.append(match)
      pos = max(match.end(), match.start() + 1)
    else:
      advance_end = match.end(1) if mode == "eq" else match.end(key_idx)
      pos = max(advance_end, match.start() + 1)
  if not matches:
    return text

  output = text
  for match in reversed(matches):
    replacement: str | None = None
    if mode == "eq":
      prefix, _key, quote, quoted_val, unquoted_val = match.groups()
      if quote is not None and quoted_val is not None:
        if quoted_val and quoted_val.lower() != "redacted":
          replacement = f"{prefix}{quote}{REDACTED}{quote}"
      elif unquoted_val is not None and unquoted_val.lower() != "redacted":
        replacement = f"{prefix}{REDACTED}"
    else:
      key, sep, quote, quoted_val, unquoted_val = match.groups()
      if quote is not None and quoted_val is not None:
        lower = quoted_val.lower()
        if mode == "colon":
          if lower != "redacted":
            replacement = f"{key}{sep}{quote}{REDACTED}{quote}"
        elif quoted_val and lower != "redacted" and lower not in BENIGN_SECRET_STATUS_WORDS:
          replacement = f"{key}{sep}{quote}{REDACTED}{quote}"
      elif unquoted_val is not None:
        if mode == "colon":
          lower = unquoted_val.lower()
          if lower != "redacted" and lower not in BENIGN_SECRET_STATUS_WORDS:
            replacement = f"{key}{sep}{REDACTED}"
        elif _is_likely_space_delimited_secret_token(unquoted_val):
          replacement = f"{key}{sep}{REDACTED}"
    if replacement is not None:
      output = output[: match.start()] + replacement + output[match.end() :]
  return output


def redact_text(text: str) -> str:
  """Redact passkeys, credentials, cookies, URLs, and Authorization headers from text."""
  result = str(text)
  if not result:
    return ""

  def sub_url(match: re.Match[str]) -> str:
    core, trailing = _split_trailing_punctuation(match.group(0))
    return redact_url(core, is_known_tracker_url=False) + trailing

  def sub_path(match: re.Match[str]) -> str:
    core, trailing = _split_trailing_punctuation(match.group(0))
    return _redact_path(core, is_known_tracker_url=False) + trailing

  def sub_encoded_kv(match: re.Match[str]) -> str:
    sep, key, value = match.groups()
    if not _is_sensitive_param_name(key) or value.lower() == "redacted":
      return match.group(0)
    return f"{sep}{key}%3D{REDACTED}"

  result = _URL_MATCH_RE.sub(sub_url, result)
  result = _SCHEMELESS_USERINFO_URL_RE.sub(sub_url, result)
  result = _SCHEMELESS_HOST_URL_RE.sub(sub_url, result)
  result = _SCHEMELESS_PATH_RE.sub(sub_path, result)
  result = _ENCODED_KEY_VALUE_RE.sub(sub_encoded_kv, result)
  result = _AUTH_HEADER_RE.sub(rf"\1{REDACTED}", result)
  result = _BEARER_TOKEN_RE.sub(rf"\1{REDACTED}", result)
  result = _redact_json_kv_pairs(result)
  result = _redact_delimited_kv_pairs(result, _COLON_KEY_VALUE_RE, "colon")
  result = _redact_delimited_kv_pairs(result, _SPACE_KEY_VALUE_RE, "space")
  result = _redact_delimited_kv_pairs(result, _KEY_VALUE_RE, "eq")
  return result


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


MAX_FILENAME_UTF8_BYTES = 200
MAX_STAGED_FILENAME_UTF8_BYTES = 255
MAX_STAGED_FILENAME_UTF16 = 255
_STAGING_PREFIX_UTF16 = 9
MAX_FILENAME_NFD_UTF16 = MAX_STAGED_FILENAME_UTF16 - _STAGING_PREFIX_UTF16
_TORRENT_SUFFIX = ".torrent"


def _nfd_utf16_len(text: str) -> int:
  return len(unicodedata.normalize("NFD", text).encode("utf-16-le")) // 2


def _truncate_filename_stem(text: str, max_bytes: int, max_utf16: int) -> str:
  if max_bytes <= 0 or max_utf16 <= 0 or not text:
    return ""
  used_bytes = 0
  used_utf16 = 0
  chunks: list[str] = []
  for ch in text:
    ch_bytes = len(ch.encode("utf-8"))
    ch_utf16 = _nfd_utf16_len(ch)
    if used_bytes + ch_bytes > max_bytes or used_utf16 + ch_utf16 > max_utf16:
      break
    chunks.append(ch)
    used_bytes += ch_bytes
    used_utf16 += ch_utf16
  return "".join(chunks)


def sanitize_filename(
  raw_name: str | None,
  max_bytes: int = MAX_FILENAME_UTF8_BYTES,
  max_utf16: int = MAX_FILENAME_NFD_UTF16,
) -> str:
  """Sanitize filename to prevent path traversal, control chars, or NAME_MAX overflow."""
  text = str(raw_name or "").encode("utf-8", errors="ignore").decode("utf-8")
  cleaned = re.sub(r"[\x00-\x1f\x7f]", "", text)
  cleaned = cleaned.replace("/", "_").replace("\\", "_")
  cleaned = re.sub(r"\.\.+", ".", cleaned).strip()
  if not cleaned or cleaned in {".", ".."}:
    cleaned = f"download{_TORRENT_SUFFIX}"
  if not cleaned.lower().endswith(_TORRENT_SUFFIX):
    cleaned = f"{cleaned}{_TORRENT_SUFFIX}"
  suffix_len = len(_TORRENT_SUFFIX)
  effective_max_bytes = max(suffix_len, max_bytes)
  effective_max_utf16 = max(suffix_len, max_utf16)
  if (
    len(cleaned.encode("utf-8")) > effective_max_bytes
    or _nfd_utf16_len(cleaned) > effective_max_utf16
  ):
    stem = cleaned[:-suffix_len]
    truncated = _truncate_filename_stem(
      stem,
      effective_max_bytes - suffix_len,
      effective_max_utf16 - suffix_len,
    )
    cleaned = f"{truncated}{_TORRENT_SUFFIX}"
  return cleaned


def validate_purept_url(raw_url: str) -> str:
  """Validate purept:// URL against #51 strict allowlist."""
  url = str(raw_url or "").strip()
  if (
    not url
    or re.search(r"[\x00-\x1f\x7f-\x9f]", url)
    or re.search(r"[\x00-\x1f\x7f-\x9f]", urllib.parse.unquote(url))
  ):
    raise ValueError("Invalid purept:// URL")
  parsed = urllib.parse.urlsplit(url)
  if parsed.scheme.lower() != "purept":
    raise ValueError("URL scheme must be purept://")

  host = parsed.netloc.lower()
  if host:
    action = host
  else:
    trimmed_path = parsed.path.strip("/").lower()
    action = trimmed_path.split("/", 1)[0] if trimmed_path else ""
  if action in {"", "open", "create", "create-torrent"}:
    return url
  if action != "add":
    raise ValueError("Unsupported purept:// action")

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
  if re.search(r"[\x00-\x1f\x7f-\x9f]", target):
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
      if re.search(r"[\x00-\x1f\x7f-\x9f]", dir_val):
        raise ValueError("Download directory contains control characters")
      if not dir_val.startswith("/") or ".." in dir_val.split("/"):
        raise ValueError("Invalid download directory in purept://add")

  for label_key in ("labels", "label"):
    for label_val in params.get(label_key, []):
      if re.search(r"[\x00-\x1f\x7f-\x9f]", label_val):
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
    prefix = f"{uuid.uuid4().hex[:8]}-"
    max_name_bytes = min(
      MAX_FILENAME_UTF8_BYTES,
      MAX_STAGED_FILENAME_UTF8_BYTES - len(prefix.encode("utf-8")),
    )
    max_name_utf16 = MAX_STAGED_FILENAME_UTF16 - len(prefix.encode("utf-16-le")) // 2
    filename = sanitize_filename(
      request.get("filename"), max_bytes=max_name_bytes, max_utf16=max_name_utf16
    )
    staging = ensure_private_staging_dir(base_tmp)
    unique_name = f"{prefix}{filename}"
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
