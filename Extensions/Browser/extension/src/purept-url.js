/**
 * Strict purept:// URL builder and validator aligned 1:1 with PurePT #51.
 */

export const MAX_TARGET_URL_LENGTH = 16384;

const CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;
const ALLOWED_ACTIONS = new Set(["open", "create", "create-torrent"]);

export function hasControlChars(value) {
  return CONTROL_CHAR_RE.test(String(value ?? ""));
}

/**
 * Validate optional download directory: must be an absolute POSIX path without '..' segments.
 */
export function validateDownloadDir(dir) {
  if (dir === undefined || dir === null || dir === "") {
    return null;
  }
  const value = String(dir);
  if (hasControlChars(value)) {
    throw new Error("Download directory contains invalid control characters");
  }
  if (!value.startsWith("/")) {
    throw new Error("Download directory must be an absolute POSIX path");
  }
  const segments = value.split("/");
  if (segments.includes("..")) {
    throw new Error("Download directory must not contain '..' path segments");
  }
  return value;
}

/**
 * Validate target URL for purept://add: magnet:?, http://, or https:// only, <= 16384 chars.
 */
export function validateTargetUrl(rawUrl) {
  const value = String(rawUrl ?? "").trim();
  if (!value) {
    throw new Error("Target URL is required");
  }
  if (value.length > MAX_TARGET_URL_LENGTH) {
    throw new Error(`Target URL exceeds maximum length of ${MAX_TARGET_URL_LENGTH}`);
  }
  if (hasControlChars(value)) {
    throw new Error("Target URL contains invalid control characters");
  }
  const lower = value.toLowerCase();
  if (lower.startsWith("magnet:?")) {
    return value;
  }
  if (lower.startsWith("http://") || lower.startsWith("https://")) {
    if (/^https?:\/\/(?:$|[/?#\\])/i.test(value)) {
      throw new Error("Target URL must include a valid host");
    }
    let parsed;
    try {
      parsed = new URL(value);
    } catch {
      throw new Error("Invalid HTTP(S) target URL");
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      throw new Error("Unsupported target URL scheme");
    }
    if (!parsed.hostname) {
      throw new Error("Target URL must include a valid host");
    }
    return value;
  }
  throw new Error("Target URL must use magnet:, http://, or https://");
}

/**
 * Build a validated purept://add?... URL matching #51's contract.
 */
export function buildPurePTAddUrl({ url, dir, labels, paused } = {}) {
  const validUrl = validateTargetUrl(url);
  const validDir = validateDownloadDir(dir);

  const pairs = [["url", validUrl]];

  if (validDir) {
    pairs.push(["dir", validDir]);
  }

  if (Array.isArray(labels) && labels.length > 0) {
    const cleaned = labels
      .map((item) => String(item ?? "").trim())
      .filter((item) => item.length > 0);
    for (const label of cleaned) {
      if (hasControlChars(label)) {
        throw new Error("Label contains invalid control characters");
      }
    }
    if (cleaned.length > 0) {
      pairs.push(["labels", cleaned.join(",")]);
    }
  } else if (typeof labels === "string" && labels.trim().length > 0) {
    if (hasControlChars(labels)) {
      throw new Error("Label contains invalid control characters");
    }
    pairs.push(["labels", labels.trim()]);
  }

  if (typeof paused === "boolean") {
    pairs.push(["paused", paused ? "true" : "false"]);
  }

  const query = pairs
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
    .join("&");

  return `purept://add?${query}`;
}

/**
 * Build a validated purept://open or purept://create URL.
 */
export function buildPurePTActionUrl(action = "open") {
  const normalized = String(action ?? "").trim().toLowerCase();
  if (!ALLOWED_ACTIONS.has(normalized)) {
    throw new Error(`Unsupported purept:// action: ${normalized}`);
  }
  return `purept://${normalized}`;
}
