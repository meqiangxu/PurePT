"use strict";

/**
 * Shared classic-script + ESM-compatible magnet: and .torrent link detector.
 * Attached to globalThis[Symbol.for("purept.linkDetector")] with no import/export syntax
 * so Chrome MV3 and Safari MV3 can inject it directly into content-script worlds and
 * import it as a side-effect module from service workers and tests.
 */
(() => {
  const DETECTOR_KEY = Symbol.for("purept.linkDetector");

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
  function normalizeBtihToHex(raw) {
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
  function extractMagnetInfoHash(magnetUrl) {
    const raw = String(magnetUrl ?? "").trim();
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
  function classifyTorrentLink(href, baseUrl = undefined) {
    const raw = String(href ?? "");
    const trimmed = raw.trim();
    if (!trimmed) {
      return null;
    }
    const lower = trimmed.toLowerCase();
    for (const scheme of DANGEROUS_SCHEMES) {
      if (lower.startsWith(scheme)) {
        return null;
      }
    }

    if (lower.startsWith("magnet:?")) {
      return {
        kind: "magnet",
        url: trimmed,
        infoHash: extractMagnetInfoHash(trimmed),
      };
    }

    let parsed;
    try {
      // Resolve the original href so Unicode whitespace in paths and queries survives.
      parsed = baseUrl ? new URL(raw, baseUrl) : new URL(trimmed);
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

  globalThis[DETECTOR_KEY] = Object.freeze({
    normalizeBtihToHex,
    extractMagnetInfoHash,
    classifyTorrentLink,
  });
})();
