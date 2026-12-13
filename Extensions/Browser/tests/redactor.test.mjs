import test from "node:test";
import assert from "node:assert/strict";
import { redactSensitiveText, redactUrl } from "../extension/src/redactor.js";

test("redactUrl strips userinfo, passkeys, and hex token path segments", () => {
  const input =
    "https://alice:supersecret@tracker.example.org/announce/0123456789abcdef0123456789abcdef?passkey=mysecret123&id=42";
  const out = redactUrl(input);
  assert.equal(out.includes("alice"), false);
  assert.equal(out.includes("supersecret"), false);
  assert.equal(out.includes("mysecret123"), false);
  assert.equal(out.includes("0123456789abcdef0123456789abcdef"), false);
  assert.equal(out.includes("id=42"), true);
  assert.equal(out.includes("/announce/"), true);
});

test("redactUrl preserves benign path words and redacts magnet tracker passkeys", () => {
  const magnet =
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&tr=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3Dtopsecret";
  const out = redactUrl(magnet);
  assert.equal(out.includes("topsecret"), false);
  assert.equal(out.includes("0123456789abcdef0123456789abcdef01234567"), true);
});

test("redactSensitiveText redacts Authorization headers, key=value, and JSON secrets", () => {
  const raw =
    'Authorization: Basic dXNlcjpwYXNz failed for https://t.example/dl?torrent_pass=abc999 {"password":"pw1"}';
  const out = redactSensitiveText(raw);
  assert.equal(out.includes("dXNlcjpwYXNz"), false);
  assert.equal(out.includes("abc999"), false);
  assert.equal(out.includes("pw1"), false);
  assert.equal(out.includes("[REDACTED]"), true);
});

test("redactSensitiveText redacts raw and percent-encoded purept:// URLs", () => {
  const raw =
    "Failed to open purept://add?url=https://tracker.example.org/get.php?passkey=secret99&dir=/dl";
  const outRaw = redactSensitiveText(raw);
  assert.equal(outRaw.includes("secret99"), false);
  assert.equal(outRaw.includes("REDACTED"), true);

  const encoded =
    "Failed: purept://add?url=https%3A%2F%2Ftracker.example.org%2Fget.php%3Fpasskey%3Dsecret99&dir=%2Fdl";
  const outEncoded = redactSensitiveText(encoded);
  assert.equal(outEncoded.includes("secret99"), false);
  assert.equal(outEncoded.includes("REDACTED"), true);

  const magnetPurept =
    "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A0123456789abcdef0123456789abcdef01234567%26tr%3Dhttps%253A%252F%252Ft.example%252Fann%253Fpasskey%253Dsecret99";
  const outMagnet = redactSensitiveText(magnetPurept);
  assert.equal(outMagnet.includes("secret99"), false);
});
