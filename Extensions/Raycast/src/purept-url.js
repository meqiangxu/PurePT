/**
 * PurePT custom URL scheme builder aligned with PurePTURLRouter.
 */

const CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;
const MAX_TARGET_URL_LENGTH = 16384;

function assertNoControlChars(value, fieldName) {
  if (CONTROL_CHAR_RE.test(value)) {
    throw new Error(`${fieldName} contains invalid control characters`);
  }
}

/** @returns {string} */
export function buildOpenURL() {
  return "purept://open";
}

/** @returns {string} */
export function buildErrorsURL() {
  return "purept://errors";
}

/** @returns {string} */
export function buildStatusURL() {
  return "purept://status";
}

/** @returns {string} */
export function buildCreateURL() {
  return "purept://create";
}

/**
 * Builds a validated `purept://add?...` deep link.
 * @param {{ url?: string, dir?: string, labels?: string[] | string, paused?: boolean }} options
 * @returns {string}
 */
export function buildAddTorrentURL(options = {}) {
  const rawUrl = String(options.url ?? "").trim();
  if (!rawUrl) {
    throw new Error("Target URL is required");
  }
  if (rawUrl.length > MAX_TARGET_URL_LENGTH) {
    throw new Error(`Target URL exceeds maximum length of ${MAX_TARGET_URL_LENGTH}`);
  }
  assertNoControlChars(rawUrl, "Target URL");

  const lower = rawUrl.toLowerCase();
  if (
    !lower.startsWith("magnet:?") &&
    !lower.startsWith("http://") &&
    !lower.startsWith("https://")
  ) {
    throw new Error("Target URL must use magnet:?, http://, or https://");
  }

  const pairs = [["url", rawUrl]];
  if (options.dir !== undefined && options.dir !== null && String(options.dir).trim() !== "") {
    const dir = String(options.dir).trim();
    assertNoControlChars(dir, "Download directory");
    if (!dir.startsWith("/")) {
      throw new Error("Download directory must be an absolute POSIX path");
    }
    pairs.push(["dir", dir]);
  }

  if (Array.isArray(options.labels) && options.labels.length > 0) {
    const cleaned = options.labels.map((s) => String(s).trim()).filter(Boolean);
    for (const label of cleaned) {
      assertNoControlChars(label, "Label");
    }
    if (cleaned.length > 0) {
      pairs.push(["labels", cleaned.join(",")]);
    }
  } else if (typeof options.labels === "string" && options.labels.trim() !== "") {
    assertNoControlChars(options.labels, "Labels");
    pairs.push(["labels", options.labels.trim()]);
  }

  if (typeof options.paused === "boolean") {
    pairs.push(["paused", options.paused ? "true" : "false"]);
  }

  const query = pairs.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join("&");
  return `purept://add?${query}`;
}
