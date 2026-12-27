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

const MAX_FILENAME_UTF8_BYTES = 200;
const MAX_STAGED_FILENAME_UTF16 = 255;
const STAGING_PREFIX_UTF16 = 9;
const MAX_FILENAME_NFD_UTF16 = MAX_STAGED_FILENAME_UTF16 - STAGING_PREFIX_UTF16;
const TORRENT_SUFFIX = ".torrent";
const MAX_STEM_UTF8_BYTES = MAX_FILENAME_UTF8_BYTES - TORRENT_SUFFIX.length;
const MAX_STEM_NFD_UTF16 = MAX_FILENAME_NFD_UTF16 - TORRENT_SUFFIX.length;

function stripLoneSurrogates(text) {
  let out = "";
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    if (cp >= 0xd800 && cp <= 0xdfff) {
      continue;
    }
    out += ch;
  }
  return out;
}

function utf8ByteLength(text) {
  let bytes = 0;
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    bytes += cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
  }
  return bytes;
}

function nfdUtf16Length(text) {
  return text.normalize("NFD").length;
}

function truncateFilenameStem(text, maxUtf8Bytes, maxNfdUtf16) {
  if (maxUtf8Bytes <= 0 || maxNfdUtf16 <= 0 || !text) {
    return "";
  }
  let bytes = 0;
  let utf16Units = 0;
  let out = "";
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    const chBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
    const chUtf16 = ch.normalize("NFD").length;
    if (bytes + chBytes > maxUtf8Bytes || utf16Units + chUtf16 > maxNfdUtf16) {
      break;
    }
    out += ch;
    bytes += chBytes;
    utf16Units += chUtf16;
  }
  return out;
}

/**
 * Sanitize a torrent filename, stripping path separators, '..', and control characters,
 * and capping NFC UTF-8 bytes and NFD UTF-16 code units for macOS NAME_MAX safety.
 */
export function sanitizeFilename(raw, fallback = "download.torrent") {
  let name = stripLoneSurrogates(String(raw ?? ""))
    .replace(/[\x00-\x1f\x7f]/g, "")
    .replace(/[/\\]/g, "_")
    .replace(/\.\.+/g, ".")
    .trim();

  if (!name || name === "." || name === "..") {
    name = stripLoneSurrogates(String(fallback ?? ""));
  }
  if (!name.toLowerCase().endsWith(TORRENT_SUFFIX)) {
    name = `${name}${TORRENT_SUFFIX}`;
  }
  if (
    utf8ByteLength(name) > MAX_FILENAME_UTF8_BYTES ||
    nfdUtf16Length(name) > MAX_FILENAME_NFD_UTF16
  ) {
    const stem = name.slice(0, -TORRENT_SUFFIX.length);
    const truncated = truncateFilenameStem(stem, MAX_STEM_UTF8_BYTES, MAX_STEM_NFD_UTF16);
    name = `${truncated}${TORRENT_SUFFIX}`;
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
