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
  assert.equal(out.includes("REDACTED"), true);
  assert.equal(redactSensitiveText(out), out);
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

test("redactor prevents mutual recursion, bounds nesting, and matches v2.3 parity vectors", () => {
  // 1. Malformed URLs must never throw RangeError / stack overflow
  const malformedSamples = [
    ["https://tracker.org:99999/announce?passkey=secret123", ["secret123"]],
    ["http://[::1/announce?torrent_pass=ipv6secret", ["ipv6secret"]],
    [
      "https://user:pw@tracker.org:badport/0123456789abcdef/announce?torrent_pass=tp1",
      [":pw@", "0123456789abcdef", "tp1"],
    ],
    [
      "purept://:99999/add?url=https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dsec1",
      ["sec1"],
    ],
  ];
  for (const [sample, secrets] of malformedSamples) {
    const asUrl = redactUrl(sample);
    const asText = redactSensitiveText(`Error: ${sample}`);
    for (const secret of secrets) {
      assert.equal(asUrl.includes(secret), false, `Leaked ${secret} in ${asUrl}`);
      assert.equal(asText.includes(secret), false, `Leaked ${secret} in ${asText}`);
    }
    assert.equal(redactSensitiveText(asText), asText);
  }

  // 2. Deeply nested purept:// and magnet: URLs stay bounded and fail closed at depth 8/9
  const wrapPurePT = (leaf, layers) => {
    let cur = leaf;
    for (let i = 0; i < layers; i++) {
      cur = `purept://add?url=${encodeURIComponent(cur)}`;
    }
    return cur;
  };
  const wrapMagnet = (leaf, layers) => {
    let cur = leaf;
    for (let i = 0; i < layers; i++) {
      cur = `magnet:?tr=${encodeURIComponent(cur)}`;
    }
    return cur;
  };
  const nestedVectors = [
    [wrapPurePT("https://tracker.example.org/announce?passkey=leafsecret", 20), "leafsecret"],
    [wrapPurePT("tracker.org/0123456789abcdef0123456789abcdef", 9), "0123456789abcdef0123456789abcdef"],
    [wrapPurePT("user:topsecret@tracker.org/announce", 9), "topsecret"],
    [
      wrapPurePT(
        "https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dleafsecret",
        8
      ),
      "leafsecret",
    ],
    [wrapMagnet("tracker.org/0123456789abcdef0123456789abcdef", 9), "0123456789abcdef0123456789abcdef"],
    [wrapMagnet("https://tracker.example.org/announce?passkey=leafsecret", 9), "leafsecret"],
  ];
  for (const [sample, secret] of nestedVectors) {
    const out = redactUrl(sample);
    assert.equal(out.includes(secret), false, `Leaked ${secret} in ${out}`);
    assert.equal(out.includes("REDACTED"), true, `Missing REDACTED in ${out}`);
  }
  const nestedUrn = wrapMagnet("urn:sha1:ABC123DEF456", 9);
  let fullyDecodedUrn = redactUrl(nestedUrn);
  for (let i = 0; i < 10; i++) {
    fullyDecodedUrn = decodeURIComponent(fullyDecodedUrn);
  }
  assert.equal(fullyDecodedUrn.includes("urn:sha1:ABC123DEF456"), true);
  assert.equal(
    redactUrl(wrapMagnet("urn:evil:https%3A%2F%2Ftracker.org%3Fpasskey%3Durnsec", 9)).includes(
      "urnsec"
    ),
    false
  );

  // 3. Sensitive keys: rsskey, dlkey, passhash, downhash, sid, session_id, compound keys
  const freeTextVectors = [
    [
      "rsskey=abc1234567890 dlkey=dk_1 passhash=ph_1 downhash=dh_1 sid=s_1 session_id=sid_1",
      ["abc1234567890", "dk_1", "ph_1", "dh_1", "s_1", "sid_1"],
    ],
    ["user_passkey=up_1 client-api_key=cak_1 pid=p_1 pk=pk_1 sig=sg_1 sign=sn_1", ["up_1", "cak_1", "p_1", "pk_1", "sg_1", "sn_1"]],
    ["Cookie:SID=mysecret12345", ["mysecret12345"]],
    ["Set-Cookie:QBT_SID_8080=mysecret12345", ["mysecret12345"]],
    ["Cookie: SID=mysecret12345; theme=dark", ["mysecret12345"]],
    ["Set-Cookie: QBT_SID_8080=mysecret12345; HttpOnly", ["mysecret12345"]],
    ['cookie="SID=mysecret12345; theme=dark"', ["mysecret12345"]],
    ["cookie=SID=mysecret12345; path=/", ["mysecret12345"]],
    ['{"Cookie":"SID=mysecret12345; path=/"}', ["mysecret12345"]],
    ["X-Transmission-Session-Id: tx_hdr_secret", ["tx_hdr_secret"]],
    ["Invalid passkey: 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]],
    ["Invalid passkey 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]],
    ["purept://user:topsecret@evil.example/foo", ["topsecret"]],
    ["query%3Frsskey%3Denc_rss_secret%26id%3D7", ["enc_rss_secret"]],
  ];
  for (const [raw, secrets] of freeTextVectors) {
    const out = redactSensitiveText(raw);
    for (const secret of secrets) {
      assert.equal(out.includes(secret), false, `Leaked ${secret} in ${out}`);
    }
    assert.equal(out.includes("REDACTED"), true, `Missing REDACTED in ${out}`);
    assert.equal(redactSensitiveText(out), out, `Not idempotent: ${out}`);
  }

  for (const benign of [
    "Invalid passkey provided",
    "Passkey: invalid",
    "Passkey not found",
  ]) {
    assert.equal(redactSensitiveText(benign), benign);
  }

  // 4. Gazelle/MAM 8-23 char non-hex path passkeys, explicit labels, trailing whitespace
  assert.equal(
    redactUrl("https://gazelle.example.org/myPassKey12345/announce"),
    "https://gazelle.example.org/REDACTED/announce"
  );
  assert.equal(
    redactUrl("https://gazelle.example.org/abc12345/announce"),
    "https://gazelle.example.org/REDACTED/announce"
  );
  assert.equal(
    redactUrl("https://tracker.example.org/passkey/short99/announce"),
    "https://tracker.example.org/passkey/REDACTED/announce"
  );
  assert.equal(
    redactUrl("https://tracker.example.org/pid/12345/announce"),
    "https://tracker.example.org/pid/REDACTED/announce"
  );
  assert.equal(
    redactUrl("tracker.org/0123456789abcdef0123456789abcdef "),
    "tracker.org/REDACTED"
  );
  const benignSlugUrl = "https://tracker.example.org/bittorrent-tracker-announce-v2/";
  assert.equal(redactUrl(benignSlugUrl), benignSlugUrl);

  // 5. Magnet tr.N, xs, ws, as, mt parameters
  const encodedXS = encodeURIComponent(
    "https://tracker.example.org/torrent.php?id=42&passkey=xs_secret_1"
  );
  const encodedMT = encodeURIComponent(
    "https://tracker.example.org/manifest?downhash=dh_secret_1&rsskey=rss_secret_1"
  );
  const magnet =
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567" +
    `&xs=${encodedXS}` +
    `&mt=${encodedMT}` +
    "&ws.0=https://cdn.example.org/passkey/ws_path_sec/file.torrent" +
    "&as=https://cdn.example.org/dl?authkey=as_auth_sec" +
    "&tr.0=https://gazelle.example.org/abc12345/announce" +
    "&xs.2=urn:sha1:ABC123DEF456";
  const redactedMagnet = redactUrl(magnet);
  for (const secret of [
    "xs_secret_1",
    "dh_secret_1",
    "rss_secret_1",
    "ws_path_sec",
    "as_auth_sec",
    "abc12345",
  ]) {
    assert.equal(redactedMagnet.includes(secret), false, `Leaked ${secret} in ${redactedMagnet}`);
  }
  assert.equal(
    redactedMagnet.includes("xt=urn:btih:0123456789abcdef0123456789abcdef01234567"),
    true
  );
  assert.equal(redactedMagnet.includes("xs.2=urn:sha1:ABC123DEF456"), true);

  // 6. Malformed percent-encoding and ReDoS safety
  const badPct = "purept://add?url=https%3A%2F%2Ftracker.org%2Fannounce%FF%3Fpasskey%3DSECRET2%2";
  assert.equal(redactUrl(badPct).includes("SECRET2"), false);
  const backslashes = "\\".repeat(40);
  const start = Date.now();
  for (const input of [
    `{"passkey":"${backslashes}`,
    `passkey: "${backslashes}`,
    `passkey "${backslashes}`,
    `passkey="${backslashes}`,
  ]) {
    assert.equal(typeof redactSensitiveText(input), "string");
  }
  assert.equal(Date.now() - start < 250, true);
});
