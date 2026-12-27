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

test("sanitizeFilename enforces UTF-8 byte cap on valid scalar boundaries", () => {
  const encoder = new TextEncoder();
  const cjk = sanitizeFilename(`${"中".repeat(90)}.torrent`);
  assert.equal(cjk, `${"中".repeat(64)}.torrent`);
  assert.ok(encoder.encode(cjk).length <= 200);
  assert.ok(encoder.encode(`deadbeef-${cjk}`).length <= 255);

  const cjkOffset = sanitizeFilename(`a${"中".repeat(90)}.torrent`);
  assert.equal(cjkOffset, `a${"中".repeat(63)}.torrent`);
  assert.equal(encoder.encode(cjkOffset).length, 198);

  const emojiExact = sanitizeFilename(`${"😀".repeat(50)}.torrent`);
  assert.equal(emojiExact, `${"😀".repeat(48)}.torrent`);
  assert.equal(encoder.encode(emojiExact).length, 200);
  assert.ok(emojiExact.isWellFormed());

  const emojiBoundary = sanitizeFilename(`a${"😀".repeat(50)}.torrent`);
  assert.equal(emojiBoundary, `a${"😀".repeat(47)}.torrent`);
  assert.equal(encoder.encode(emojiBoundary).length, 197);
  assert.ok(emojiBoundary.isWellFormed());

  const asciiLong = sanitizeFilename(`${"a".repeat(300)}.torrent`);
  assert.equal(asciiLong, `${"a".repeat(192)}.torrent`);
  assert.equal(encoder.encode(asciiLong).length, 200);
  assert.ok(encoder.encode(`deadbeef-${asciiLong}`).length <= 255);

  const loneSurrogate = sanitizeFilename("ok\uD83Dbad.torrent");
  assert.equal(loneSurrogate, "okbad.torrent");
  assert.ok(loneSurrogate.isWellFormed());

  const loneOnly = sanitizeFilename("\uD83D");
  assert.equal(loneOnly, "download.torrent");

  assert.equal(sanitizeFilename(".\x00.\x1f.\x7f"), "download.torrent");
  assert.equal(sanitizeFilename("a...b\n\tc....torrent"), "a.bc.torrent");

  // NFD-expanding characters (HFS+/APFS 255 UTF-16 code unit limit after NFD)
  for (const [ch, count, expectedCount] of [
    ["한", 95, 64],
    ["が", 95, 64],
    ["\u01D8", 96, 79],
    ["\u03B0", 96, 79],
    ["\u1F82", 64, 59],
    ["\u{1D160}", 48, 39],
  ]) {
    const out = sanitizeFilename(`${ch.repeat(count)}.torrent`);
    assert.equal(out, `${ch.repeat(expectedCount)}.torrent`);
    assert.ok(encoder.encode(out).length <= 200);
    assert.ok(`deadbeef-${out}`.normalize("NFD").length <= 255);
  }
});
