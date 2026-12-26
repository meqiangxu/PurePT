/**
 * Generic magnet: and .torrent link detector, btih normalizer, and filename sanitizer.
 */

import "./link-detector-core.js";

const detector = globalThis[Symbol.for("purept.linkDetector")];

/**
 * Normalize a 40-char hex or 32-char RFC 4648 base32 btih to lowercase 40-char hex.
 */
export const normalizeBtihToHex = detector.normalizeBtihToHex;

/**
 * Extract normalized lowercase 40-char hex infoHash from a magnet:? URI if present.
 */
export const extractMagnetInfoHash = detector.extractMagnetInfoHash;

/**
 * Classify a link href as magnet or torrent download candidate, or null if unrelated/unsafe.
 */
export const classifyTorrentLink = detector.classifyTorrentLink;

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
