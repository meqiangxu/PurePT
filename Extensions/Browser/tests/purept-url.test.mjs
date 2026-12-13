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
