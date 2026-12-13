import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  MAX_BENCODE_DEPTH,
  MAX_TORRENT_BYTES,
  base64ToBytes,
  bytesToBase64,
  computeInfoHashHex,
  parseTorrentMetadata,
} from "../extension/src/bencode.js";

function encodeBytes(str) {
  const buf = Buffer.from(str, "utf8");
  return Buffer.concat([Buffer.from(`${buf.length}:`, "ascii"), buf]);
}

function makeSingleFileTorrent({ name = "ubuntu.iso", length = 1024, isPrivate = true } = {}) {
  const info = Buffer.concat([
    Buffer.from("d"),
    encodeBytes("length"),
    Buffer.from(`i${length}e`),
    encodeBytes("name"),
    encodeBytes(name),
    encodeBytes("piece length"),
    Buffer.from("i16384e"),
    encodeBytes("pieces"),
    encodeBytes("01234567890123456789"),
    ...(isPrivate ? [encodeBytes("private"), Buffer.from("i1e")] : []),
    Buffer.from("e"),
  ]);
  const root = Buffer.concat([
    Buffer.from("d"),
    encodeBytes("announce"),
    encodeBytes("https://tracker.example/announce?passkey=secret"),
    encodeBytes("info"),
    info,
    Buffer.from("e"),
  ]);
  return { root: new Uint8Array(root), info };
}

test("parseTorrentMetadata and computeInfoHashHex handle single-file torrent", async () => {
  const { root, info } = makeSingleFileTorrent();
  const meta = parseTorrentMetadata(root);
  assert.equal(meta.name, "ubuntu.iso");
  assert.equal(meta.isPrivate, true);
  assert.equal(meta.totalLength, 1024);

  const expectedHash = createHash("sha1").update(info).digest("hex");
  const actualHash = await computeInfoHashHex(root);
  assert.equal(actualHash, expectedHash);
});

test("parseTorrentMetadata handles multi-file torrent", () => {
  const info = Buffer.concat([
    Buffer.from("d"),
    encodeBytes("files"),
    Buffer.from("ld"),
    encodeBytes("length"),
    Buffer.from("i500e"),
    encodeBytes("path"),
    Buffer.from("l"),
    encodeBytes("a.bin"),
    Buffer.from("ee"),
    Buffer.from("d"),
    encodeBytes("length"),
    Buffer.from("i700e"),
    encodeBytes("path"),
    Buffer.from("l"),
    encodeBytes("b.bin"),
    Buffer.from("ee"),
    Buffer.from("e"),
    encodeBytes("name"),
    encodeBytes("bundle"),
    encodeBytes("piece length"),
    Buffer.from("i16384e"),
    encodeBytes("pieces"),
    encodeBytes("01234567890123456789"),
    Buffer.from("e"),
  ]);
  const root = new Uint8Array(
    Buffer.concat([Buffer.from("d"), encodeBytes("info"), info, Buffer.from("e")])
  );
  const meta = parseTorrentMetadata(root);
  assert.equal(meta.name, "bundle");
  assert.equal(meta.totalLength, 1200);
});

test("parseTorrentMetadata rejects HTML login pages and corrupt bencode", () => {
  const html = new TextEncoder().encode("<!DOCTYPE html><html><body>Login</body></html>");
  assert.throws(() => parseTorrentMetadata(html), /HTML/);
  assert.throws(() => parseTorrentMetadata(new Uint8Array([0x69, 0x31, 0x65])), /dictionary/);
  assert.throws(() => parseTorrentMetadata(new Uint8Array(0)), /Empty/);
});

test("parseTorrentMetadata rejects nesting deeper than MAX_BENCODE_DEPTH", () => {
  const depth = MAX_BENCODE_DEPTH + 2;
  const nested = new Uint8Array(
    Buffer.concat([
      Buffer.from("d4:info"),
      Buffer.from("l".repeat(depth)),
      Buffer.from("e".repeat(depth)),
      Buffer.from("e"),
    ])
  );
  assert.throws(() => parseTorrentMetadata(nested), /depth/);
});

test("parseTorrentMetadata rejects oversized payloads", () => {
  const huge = new Uint8Array(MAX_TORRENT_BYTES + 1);
  huge[0] = 0x64;
  assert.throws(() => parseTorrentMetadata(huge), /exceeds/);
});

test("bytesToBase64 and base64ToBytes round-trip cleanly", () => {
  const { root } = makeSingleFileTorrent();
  const b64 = bytesToBase64(root);
  const decoded = base64ToBytes(b64);
  assert.deepEqual(decoded, root);
});
