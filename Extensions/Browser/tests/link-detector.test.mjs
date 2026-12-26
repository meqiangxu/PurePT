import test from "node:test";
import assert from "node:assert/strict";
import {
  classifyTorrentLink,
  extractFilenameFromContentDisposition,
  extractMagnetInfoHash,
  normalizeBtihToHex,
  sanitizeFilename,
} from "../extension/src/link-detector.js";

test("normalizeBtihToHex converts both hex and 32-char base32 to lowercase hex", () => {
  const hex = "0123456789ABCDEF0123456789ABCDEF01234567";
  assert.equal(normalizeBtihToHex(hex), hex.toLowerCase());

  // 32-char base32 for 20 bytes of 0x00..0x13 (or known vector)
  const base32 = "AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYU";
  const converted = normalizeBtihToHex(base32);
  assert.match(converted, /^[a-f0-9]{40}$/);
  assert.equal(normalizeBtihToHex("invalid"), null);
});

test("classifyTorrentLink detects magnet, .torrent, and generic download links", () => {
  const mag = classifyTorrentLink(
    "magnet:?xt=urn:btih:AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYU&dn=Demo"
  );
  assert.equal(mag.kind, "magnet");
  assert.match(mag.infoHash, /^[a-f0-9]{40}$/);

  const tor = classifyTorrentLink("/files/ubuntu.torrent", "https://mirror.example.org/page");
  assert.equal(tor.kind, "torrent");
  assert.equal(tor.url, "https://mirror.example.org/files/ubuntu.torrent");

  const dlPhp = classifyTorrentLink("https://tracker.example.org/download.php?id=991");
  assert.equal(dlPhp.kind, "torrent");

  assert.equal(classifyTorrentLink("javascript:alert(1)"), null);
  assert.equal(classifyTorrentLink("vbscript:msgbox(1)"), null);
  assert.equal(classifyTorrentLink("about:blank"), null);
  assert.equal(classifyTorrentLink("file:///tmp/test.torrent"), null);
  assert.equal(classifyTorrentLink("https://example.com/about.html"), null);
});

test("extractMagnetInfoHash and classifyTorrentLink handle mixed-case and whitespace", () => {
  const hex = "0123456789abcdef0123456789abcdef01234567";
  for (const variant of [
    `magnet:?xt=urn:btih:${hex}`,
    `MAGNET:?xt=urn:btih:${hex.toUpperCase()}`,
    `  MaGnEt:?xt=urn:btih:${hex}&dn=Demo  `,
  ]) {
    assert.equal(extractMagnetInfoHash(variant), hex);
    const classified = classifyTorrentLink(variant);
    assert.equal(classified.kind, "magnet");
    assert.equal(classified.infoHash, hex);
    assert.equal(classified.url, variant.trim());
  }
});

test("sanitizeFilename and Content-Disposition extraction prevent traversal", () => {
  assert.equal(sanitizeFilename("../../etc/passwd"), ".._.._etc_passwd".replace(/\.\.+/g, ".") + ".torrent");
  assert.equal(
    extractFilenameFromContentDisposition('attachment; filename="Ubuntu 24.04.torrent"'),
    "Ubuntu 24.04.torrent"
  );
  assert.equal(
    extractFilenameFromContentDisposition("attachment; filename*=UTF-8''Movie%20Name.torrent"),
    "Movie Name.torrent"
  );
});
