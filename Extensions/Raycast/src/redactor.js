/**
 * Client-side defense-in-depth passkey, credential, and tracker URL redactor.
 */

const SENSITIVE_KEYS = new Set([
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
  "key",
  "pid",
  "pk",
  "pwd",
  "sid",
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
  "redacted",
]);

const REDACTED = "REDACTED";

function isSensitiveKey(rawKey) {
  const normalized = String(rawKey ?? "").trim().toLowerCase();
  if (!normalized) {
    return false;
  }
  if (SENSITIVE_KEYS.has(normalized)) {
    return true;
  }
  for (const stem of SENSITIVE_KEYS) {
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
  if (BENIGN_PATH_WORDS.has(lower) || lower.endsWith(".torrent")) {
    return false;
  }
  return /^[a-f0-9]{16,}$/i.test(segment) || /^[a-z0-9_-]{24,}$/i.test(segment);
}

/**
 * Redacts userinfo, passkeys, and secret path/query segments from a URL string.
 * @param {string} rawUrl
 * @returns {string}
 */
export function redactTrackerURL(rawUrl) {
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

  if (parsed.protocol === "magnet:") {
    const params = new URLSearchParams(parsed.search);
    const out = [];
    for (const [k, v] of params.entries()) {
      if (k.toLowerCase() === "tr" || k.toLowerCase().startsWith("tr.")) {
        out.push(`${encodeURIComponent(k)}=${encodeURIComponent(redactTrackerURL(v))}`);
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
    parsed.pathname = parsed.pathname
      .split("/")
      .map((seg) => (isSecretPathSegment(seg) ? REDACTED : seg))
      .join("/");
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
 * Redacts embedded tracker URLs, Authorization headers, and key=value secrets in free text.
 * @param {string} rawText
 * @returns {string}
 */
export function redactSensitiveText(rawText) {
  let text = String(rawText ?? "");
  if (!text) {
    return "";
  }

  text = text.replace(/\b(?:https?|wss?|udp|ftp|purept):\/\/[^\s"'<>]+/gi, (m) =>
    redactTrackerURL(m)
  );
  text = text.replace(/\bmagnet:\?[^\s"'<>]+/gi, (m) => redactTrackerURL(m));
  text = text.replace(
    /(Authorization\s*:\s*(?:Basic|Bearer|Token)\s+)[^\s,;]+/gi,
    `$1${REDACTED}`
  );
  text = text.replace(
    /\b(passkey|torrent_pass|authkey|api_key|apikey|password|passwd|secret|token|pwd|sid)=([^\s&;"']+)/gi,
    `$1=${REDACTED}`
  );
  text = text.replace(
    /"(password|passwd|passkey|torrent_pass|authkey|api_key|apikey|secret|token|sid)"\s*:\s*"[^"]*"/gi,
    `"$1":"${REDACTED}"`
  );

  return text;
}
