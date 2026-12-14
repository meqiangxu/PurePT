/**
 * Centralized redaction for tracker URLs, passkeys, credentials, and auth headers.
 * Mirrors PurePT's SensitiveTextRedactor behavior.
 */

const SENSITIVE_QUERY_KEYS = new Set([
  "passkey",
  "torrent_pass",
  "authkey",
  "api_key",
  "apikey",
  "password",
  "passwd",
  "secret",
  "token",
  "auth",
  "key",
  "pid",
  "pk",
  "pwd",
  "sig",
  "sign",
  "pass",
]);

const BENIGN_PATH_WORDS = new Set([
  "tracker",
  "announce",
  "download",
  "torrent",
  "torrents",
  "scrape",
  "index",
  "php",
  "details",
]);

const REDACTED = "[REDACTED]";

function isSensitiveKey(rawKey) {
  const normalized = String(rawKey || "").trim().toLowerCase();
  if (!normalized) {
    return false;
  }
  if (SENSITIVE_QUERY_KEYS.has(normalized)) {
    return true;
  }
  for (const stem of SENSITIVE_QUERY_KEYS) {
    if (normalized.endsWith(`_${stem}`) || normalized.endsWith(`-${stem}`)) {
      return true;
    }
  }
  return false;
}

function isSecretPathSegment(segment) {
  if (!segment || segment.length < 16) {
    return false;
  }
  const lower = segment.toLowerCase();
  if (BENIGN_PATH_WORDS.has(lower)) {
    return false;
  }
  // 16+ hex or high-entropy token segment (excluding common filenames ending in .torrent)
  if (lower.endsWith(".torrent")) {
    return false;
  }
  return /^[a-f0-9]{16,}$/i.test(segment) || /^[a-z0-9_-]{24,}$/i.test(segment);
}

/**
 * Redact userinfo, sensitive query parameters, and token-like path segments from a URL.
 */
export function redactUrl(rawUrl) {
  const input = String(rawUrl ?? "");
  if (!input) {
    return "";
  }
  let parsed;
  try {
    parsed = new URL(input);
  } catch {
    return redactSensitiveText(input);
  }

  if (parsed.protocol === "purept:") {
    const out = [];
    const params = new URLSearchParams(parsed.search);
    for (const [k, v] of params.entries()) {
      const lowerKey = k.toLowerCase();
      if (lowerKey === "url" || lowerKey === "uri" || lowerKey === "magnet") {
        out.push(`${encodeURIComponent(k)}=${encodeURIComponent(redactUrl(v))}`);
      } else if (isSensitiveKey(k)) {
        out.push(`${encodeURIComponent(k)}=${REDACTED}`);
      } else {
        out.push(`${encodeURIComponent(k)}=${encodeURIComponent(v)}`);
      }
    }
    const query = out.length ? `?${out.join("&")}` : "";
    return `purept://${parsed.host}${parsed.pathname}${query}`;
  }

  if (parsed.protocol === "magnet:") {
    const params = new URLSearchParams(parsed.search);
    const out = [];
    for (const [k, v] of params.entries()) {
      if (k.toLowerCase() === "tr") {
        out.push(`${encodeURIComponent(k)}=${encodeURIComponent(redactUrl(v))}`);
      } else if (isSensitiveKey(k)) {
        out.push(`${encodeURIComponent(k)}=${REDACTED}`);
      } else {
        out.push(`${encodeURIComponent(k)}=${encodeURIComponent(v)}`);
      }
    }
    return `magnet:?${out.join("&")}`;
  }

  if (parsed.username || parsed.password) {
    parsed.username = parsed.username ? REDACTED : "";
    parsed.password = parsed.password ? REDACTED : "";
  }

  if (parsed.pathname) {
    const segments = parsed.pathname.split("/").map((seg) =>
      isSecretPathSegment(seg) ? REDACTED : seg
    );
    parsed.pathname = segments.join("/");
  }

  if (parsed.search) {
    const params = new URLSearchParams(parsed.search);
    const redactedParams = [];
    for (const [k, v] of params.entries()) {
      if (isSensitiveKey(k)) {
        redactedParams.push(`${encodeURIComponent(k)}=${REDACTED}`);
      } else {
        redactedParams.push(`${encodeURIComponent(k)}=${encodeURIComponent(v)}`);
      }
    }
    parsed.search = redactedParams.length ? `?${redactedParams.join("&")}` : "";
  }

  if (parsed.hash) {
    parsed.hash = "";
  }

  return parsed.toString();
}

/**
 * Redact embedded URLs, Authorization headers, key=value secrets, and JSON credential fields.
 */
export function redactSensitiveText(rawText) {
  let text = String(rawText ?? "");
  if (!text) {
    return "";
  }

  // Redact embedded http(s), magnet, and purept URLs
  text = text.replace(/\b(?:https?|magnet|purept):\/\/[^\s"'<>]+/gi, (match) => redactUrl(match));
  text = text.replace(/\bmagnet:\?[^\s"'<>]+/gi, (match) => redactUrl(match));

  // Redact percent-encoded sensitive query parameters as defense-in-depth
  text = text.replace(
    /(%3F|%26)(passkey|torrent_pass|authkey|api_key|apikey|password|passwd|secret|token|auth|key|pid|pk|pwd|sig|sign|pass)%3D([^%\s&;"']+|(?:%[0-9a-f]{2}|[^%\s&;"'])+?)(?=%26|%23|&|#|\s|"|'|$)/gi,
    `$1$2%3D${REDACTED}`
  );

  // Redact Authorization headers
  text = text.replace(
    /(Authorization\s*:\s*(?:Basic|Bearer|Token)\s+)[^\s,;]+/gi,
    `$1${REDACTED}`
  );

  // Redact key=value secret pairs
  text = text.replace(
    /\b(passkey|torrent_pass|authkey|api_key|apikey|password|passwd|secret|token|pwd)=([^\s&;"']+)/gi,
    `$1=${REDACTED}`
  );

  // Redact JSON secret fields
  text = text.replace(
    /"(password|passwd|passkey|torrent_pass|authkey|api_key|apikey|secret|token)"\s*:\s*"[^"]*"/gi,
    `"$1":"${REDACTED}"`
  );

  return text;
}
