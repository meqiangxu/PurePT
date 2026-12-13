/**
 * Generic magnet: and .torrent link detector, btih normalizer, and filename sanitizer.
 */

const DANGEROUS_SCHEMES = new Set([
  "javascript:",
  "data:",
  "file:",
  "blob:",
  "vbscript:",
  "about:",
]);

const BASE32_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/**
 * Normalize a 40-char hex or 32-char RFC 4648 base32 btih to lowercase 40-char hex.
 */
export function normalizeBtihToHex(raw) {
  const trimmed = String(raw ?? "").trim();
  if (/^[a-fA-F0-9]{40}$/.test(trimmed)) {
    return trimmed.toLowerCase();
  }
  if (/^[A-Za-z2-7]{32}$/.test(trimmed)) {
    const upper = trimmed.toUpperCase();
    let bits = 0;
    let value = 0;
    let hex = "";
    for (let i = 0; i < upper.length; i += 1) {
      const idx = BASE32_ALPHABET.indexOf(upper[i]);
      if (idx === -1) {
        return null;
      }
      value = (value << 5) | idx;
      bits += 5;
      while (bits >= 4) {
        bits -= 4;
        hex += ((value >> bits) & 0x0f).toString(16);
      }
    }
    return hex.length === 40 ? hex : null;
  }
  return null;
}

/**
 * Extract normalized lowercase 40-char hex infoHash from a magnet:? URI if present.
 */
export function extractMagnetInfoHash(magnetUrl) {
  const raw = String(magnetUrl ?? "");
  if (!raw.toLowerCase().startsWith("magnet:?")) {
    return null;
  }
  let params;
  try {
    params = new URLSearchParams(raw.slice("magnet:?".length));
  } catch {
    return null;
  }
  for (const xt of params.getAll("xt")) {
    const match = /^urn:btih:([a-zA-Z0-9]+)$/i.exec(xt.trim());
    if (match) {
      const hex = normalizeBtihToHex(match[1]);
      if (hex) {
        return hex;
      }
    }
  }
  return null;
}

/**
 * Classify a link href as magnet or torrent download candidate, or null if unrelated/unsafe.
 */
export function classifyTorrentLink(href, baseUrl = undefined) {
  const raw = String(href ?? "").trim();
  if (!raw) {
    return null;
  }
  const lower = raw.toLowerCase();
  for (const scheme of DANGEROUS_SCHEMES) {
    if (lower.startsWith(scheme)) {
      return null;
    }
  }

  if (lower.startsWith("magnet:?")) {
    return {
      kind: "magnet",
      url: raw,
      infoHash: extractMagnetInfoHash(raw),
    };
  }

  let parsed;
  try {
    parsed = baseUrl ? new URL(raw, baseUrl) : new URL(raw);
  } catch {
    return null;
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return null;
  }

  const pathnameLower = parsed.pathname.toLowerCase();
  const searchLower = parsed.search.toLowerCase();

  const isTorrentPath = pathnameLower.endsWith(".torrent");
  const isGenericDownloadPhp =
    pathnameLower.endsWith("/download.php") &&
    (parsed.searchParams.has("id") || parsed.searchParams.has("torrent"));
  const isActionDownload =
    (pathnameLower.endsWith("/torrents.php") || pathnameLower.endsWith("/details.php")) &&
    parsed.searchParams.get("action") === "download";
  const isTorrentDownloadPath =
    pathnameLower.includes("/download/") &&
    (searchLower.includes("torrent") || pathnameLower.includes("torrent"));

  if (isTorrentPath || isGenericDownloadPhp || isActionDownload || isTorrentDownloadPath) {
    return {
      kind: "torrent",
      url: parsed.toString(),
      infoHash: null,
    };
  }

  return null;
}

/**
 * Sanitize a torrent filename, stripping path separators, '..', and control characters.
 */
export function sanitizeFilename(raw, fallback = "download.torrent") {
  let name = String(raw ?? "")
    .replace(/[\x00-\x1f\x7f]/g, "")
    .replace(/[/\\]/g, "_")
    .replace(/\.\.+/g, ".")
    .trim();

  if (!name || name === "." || name === "..") {
    name = fallback;
  }
  if (!name.toLowerCase().endsWith(".torrent")) {
    name = `${name}.torrent`;
  }
  if (name.length > 200) {
    name = `${name.slice(0, 192)}.torrent`;
  }
  return name;
}

/**
 * Extract filename from Content-Disposition header (supports RFC 5987 filename* and filename).
 */
export function extractFilenameFromContentDisposition(header) {
  const raw = String(header ?? "");
  if (!raw) {
    return null;
  }
  const extMatch = /filename\*\s*=\s*UTF-8''([^;\r\n]+)/i.exec(raw);
  if (extMatch) {
    try {
      return sanitizeFilename(decodeURIComponent(extMatch[1].trim()));
    } catch {
      return sanitizeFilename(extMatch[1].trim());
    }
  }
  const basicMatch = /filename\s*=\s*"([^"]+)"|filename\s*=\s*([^;\r\n]+)/i.exec(raw);
  if (basicMatch) {
    const captured = (basicMatch[1] || basicMatch[2] || "").trim();
    if (captured) {
      return sanitizeFilename(captured);
    }
  }
  return null;
}
