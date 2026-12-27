import test from "node:test";
import assert from "node:assert/strict";
import {
  MAX_TARGET_URL_LENGTH,
  buildPurePTActionUrl,
  buildPurePTAddUrl,
  validateDownloadDir,
  validateTargetUrl,
} from "../extension/src/purept-url.js";

test("buildPurePTAddUrl builds valid purept://add URL matching #51", () => {
  const built = buildPurePTAddUrl({
    url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Test",
    dir: "/Volumes/Media/Movies",
    labels: ["movies", "hd"],
    paused: true,
  });
  const parsed = new URL(built);
  assert.equal(parsed.protocol, "purept:");
  assert.equal(parsed.host, "add");
  assert.equal(
    parsed.searchParams.get("url"),
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Test"
  );
  assert.equal(parsed.searchParams.get("dir"), "/Volumes/Media/Movies");
  assert.equal(parsed.searchParams.get("labels"), "movies,hd");
  assert.equal(parsed.searchParams.get("paused"), "true");
});

test("validateTargetUrl rejects dangerous schemes, control chars, and > 16384 chars", () => {
  assert.throws(() => validateTargetUrl("file:///etc/passwd"), /magnet:|http/);
  assert.throws(() => validateTargetUrl("javascript:alert(1)"), /magnet:|http/);
  assert.throws(() => validateTargetUrl("data:text/plain,hi"), /magnet:|http/);
  assert.throws(() => validateTargetUrl("https://example.com/\x00test"), /control/);
  const longUrl = `https://example.com/${"a".repeat(MAX_TARGET_URL_LENGTH)}`;
  assert.throws(() => validateTargetUrl(longUrl), /maximum length/);
  for (const emptyHostUrl of [
    "http://",
    "https://",
    "http:///path/to/file.torrent",
    "https:///path/to/file.torrent",
    "http://\\evil.example/file.torrent",
    "http://?query=1",
    "http://#fragment",
  ]) {
    assert.throws(() => validateTargetUrl(emptyHostUrl), /valid host/);
  }
});

test("validateDownloadDir rejects relative paths and '..' traversal", () => {
  assert.equal(validateDownloadDir("/Users/shared/Downloads"), "/Users/shared/Downloads");
  assert.throws(() => validateDownloadDir("relative/path"), /absolute/);
  assert.throws(() => validateDownloadDir("/Users/../etc"), /\.\./);
  assert.throws(() => validateDownloadDir("/tmp/\nfoo"), /control/);
});

test("buildPurePTActionUrl allows only open/create/create-torrent", () => {
  assert.equal(buildPurePTActionUrl("open"), "purept://open");
  assert.equal(buildPurePTActionUrl("create"), "purept://create");
  assert.equal(buildPurePTActionUrl("create-torrent"), "purept://create-torrent");
  assert.throws(() => buildPurePTActionUrl("delete"), /Unsupported/);
});

test("buildPurePTAddUrl encodes spaces as %20 and literal + as %2B (shared #51 golden vectors)", () => {
  const magnetGolden = buildPurePTAddUrl({
    url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=My Movie 4K",
    dir: "/Volumes/My Media/PT Movies",
    labels: ["4K Movies", "pt-hd"],
    paused: true,
  });
  assert.equal(
    magnetGolden,
    "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A0123456789abcdef0123456789abcdef01234567%26dn%3DMy%20Movie%204K&dir=%2FVolumes%2FMy%20Media%2FPT%20Movies&labels=4K%20Movies%2Cpt-hd&paused=true"
  );
  assert.equal(magnetGolden.includes("+"), false);

  const httpGolden = buildPurePTAddUrl({
    url: "https://tracker.example.org/get.php?passkey=abc123&name=My Movie",
    dir: "/Volumes/Movies+TV/Downloads",
    labels: ["HDR10"],
    paused: false,
  });
  assert.equal(
    httpGolden,
    "purept://add?url=https%3A%2F%2Ftracker.example.org%2Fget.php%3Fpasskey%3Dabc123%26name%3DMy%20Movie&dir=%2FVolumes%2FMovies%2BTV%2FDownloads&labels=HDR10&paused=false"
  );
});
