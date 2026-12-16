import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  buildCLIArgs,
  formatSpeed,
  resolvePurePTCLIPath,
  runPurePTCLI,
} from "../src/purept-cli.js";
import {
  buildAddTorrentURL,
  buildCreateURL,
  buildErrorsURL,
  buildOpenURL,
  buildStatusURL,
} from "../src/purept-url.js";
import { redactSensitiveText, redactTrackerURL } from "../src/redactor.js";

const __dirname = dirname(fileURLToPath(import.meta.url));
const RAYCAST_ROOT = join(__dirname, "..");

test("package.json declares expected Raycast manifest commands and preferences", () => {
  const pkg = JSON.parse(readFileSync(join(RAYCAST_ROOT, "package.json"), "utf8"));
  assert.equal(pkg.name, "purept");
  assert.equal(pkg.title, "PurePT");
  const commandNames = pkg.commands.map((c) => c.name);
  assert.deepEqual(commandNames, [
    "status",
    "errors",
    "toggle-turtle",
    "reannounce-errors",
    "add-torrent",
  ]);
  const prefNames = pkg.preferences.map((p) => p.name);
  assert.deepEqual(prefNames, ["cliPath", "defaultServer"]);
});

test("purept-cli builds argument arrays safely without shell interpolation", async () => {
  assert.deepEqual(buildCLIArgs("status"), ["status", "--json"]);
  assert.deepEqual(buildCLIArgs("turtle", ["toggle"], { server: "Seedbox" }), [
    "turtle",
    "toggle",
    "--server",
    "Seedbox",
    "--json",
  ]);
  assert.equal(
    resolvePurePTCLIPath("/custom/bin/purept"),
    "/custom/bin/purept"
  );
  assert.equal(
    resolvePurePTCLIPath("", {
      candidates: ["/a/purept", "/b/purept"],
      isExecutable: (p) => p === "/b/purept",
    }),
    "/b/purept"
  );
  assert.equal(
    resolvePurePTCLIPath("", { candidates: ["/missing"], isExecutable: () => false }),
    "purept"
  );

  // Ensure purept-cli source uses execFile and never shell exec()
  const cliSource = readFileSync(join(RAYCAST_ROOT, "src/purept-cli.js"), "utf8");
  assert.ok(cliSource.includes("execFile"));
  assert.ok(!/\bexec\s*\(/.test(cliSource));
  assert.ok(!/shell\s*:\s*true/.test(cliSource));

  // Redacts passkey leaked in CLI JSON output (values and dynamic keys) or error stderr
  const parsed = await runPurePTCLI("status", [], {
    cliPath: "/fake/purept",
    execFileImpl: (_bin, argv, _opts, cb) => {
      assert.deepEqual(argv, ["status", "--json"]);
      cb(
        null,
        JSON.stringify({
          serverName: "https://tracker.example/announce?passkey=supersecret123",
          "https://tracker.example/announce?downhash=keysecret999": "ok",
        }),
        ""
      );
    },
  });
  assert.ok(!JSON.stringify(parsed).includes("supersecret123"));
  assert.ok(!JSON.stringify(parsed).includes("keysecret999"));
  assert.ok(JSON.stringify(parsed).includes("REDACTED"));

  // Regression: escaped quotes adjacent to sensitive key=value must remain valid JSON
  const quotedEscapeParsed = await runPurePTCLI("status", [], {
    cliPath: "/fake/purept",
    execFileImpl: (_bin, _argv, _opts, cb) => {
      cb(null, JSON.stringify({ torrentName: 'Release "passkey=abc123secret" 2026' }), "");
    },
  });
  assert.equal(quotedEscapeParsed.torrentName, 'Release "passkey=REDACTED" 2026');

  await assert.rejects(
    () =>
      runPurePTCLI("status", [], {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          cb(
            new Error("Command failed"),
            "",
            JSON.stringify({
              error: "RPC failed for https://u:pw@tracker.example/announce/deadbeef1234567890",
            })
          );
        },
      }),
    (err) => {
      assert.ok(!err.message.includes("deadbeef1234567890"));
      assert.ok(!err.message.includes(":pw@"));
      assert.ok(err.message.includes("REDACTED"));
      return true;
    }
  );
});

test("purept-url builds and validates deep links", () => {
  assert.equal(buildOpenURL(), "purept://open");
  assert.equal(buildErrorsURL(), "purept://errors");
  assert.equal(buildStatusURL(), "purept://status");
  assert.equal(buildCreateURL(), "purept://create");

  const addUrl = buildAddTorrentURL({
    url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
    dir: "/data/downloads",
    labels: ["Movies", "4K"],
    paused: true,
  });
  assert.ok(addUrl.startsWith("purept://add?"));
  assert.ok(addUrl.includes("dir=%2Fdata%2Fdownloads"));
  assert.ok(addUrl.includes("labels=Movies%2C4K"));
  assert.ok(addUrl.includes("paused=true"));

  assert.throws(() => buildAddTorrentURL({ url: "file:///etc/passwd" }));
  assert.throws(() => buildAddTorrentURL({ url: "magnet:?xt=urn:btih:abc", dir: "relative/dir" }));
});

test("redactor strips passkeys, credentials, and SID tokens", () => {
  const tracker = redactTrackerURL(
    "https://user:secretpass@tracker.example.org/announce/0123456789abcdef0123456789abcdef?passkey=mykey999"
  );
  assert.ok(!tracker.includes("secretpass"));
  assert.ok(!tracker.includes("0123456789abcdef0123456789abcdef"));
  assert.ok(!tracker.includes("mykey999"));
  assert.ok(tracker.includes("REDACTED"));

  const text = redactSensitiveText("Authorization: Basic dXNlcjpwYXNz sid=abc12345 passkey=xyz999");
  assert.ok(!text.includes("dXNlcjpwYXNz"));
  assert.ok(!text.includes("abc12345"));
  assert.ok(!text.includes("xyz999"));
  assert.equal(formatSpeed(1536), "1.5 KB/s");
});

test("redactor handles malformed URLs without stack overflow and matches SensitiveTextRedactor parity", () => {
  // 1. Malformed URLs must never throw RangeError / stack overflow
  const malformedSamples = [
    "https://tracker.org:99999/announce?passkey=secret123",
    "http://[::1/announce?torrent_pass=ipv6secret",
    "https://user:pw@tracker.org:badport/0123456789abcdef/announce?torrent_pass=tp1",
    "purept://:99999/add?url=https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dsec1",
  ];
  for (const sample of malformedSamples) {
    const asUrl = redactTrackerURL(sample);
    const asText = redactSensitiveText(`Failed calling ${sample}`);
    assert.ok(!asUrl.includes("secret123"));
    assert.ok(!asUrl.includes("ipv6secret"));
    assert.ok(!asUrl.includes(":pw@"));
    assert.ok(!asUrl.includes("0123456789abcdef"));
    assert.ok(!asUrl.includes("tp1"));
    assert.ok(!asUrl.includes("sec1"));
    assert.ok(!asText.includes("secret123"));
    assert.ok(!asText.includes("ipv6secret"));
    assert.ok(!asText.includes("sec1"));
  }

  // 2. purept:// deep links redact nested url/uri/magnet parameters (encoded and unencoded)
  const encodedPurePT =
    "purept://add?url=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3DSECRET_DEEP_1&paused=true";
  const redactedPurePT = redactTrackerURL(encodedPurePT);
  assert.ok(!redactedPurePT.includes("SECRET_DEEP_1"));
  assert.ok(redactedPurePT.includes("REDACTED"));
  assert.ok(redactedPurePT.includes("paused=true"));

  const unencodedPurePT =
    "purept://add?url=https://tracker.example.org/announce?passkey=SECRET_DEEP_2";
  assert.ok(!redactSensitiveText(unencodedPurePT).includes("SECRET_DEEP_2"));
  assert.ok(redactSensitiveText(unencodedPurePT).includes("passkey=REDACTED"));

  // 3. magnet: links redact xs, ws, as, mt, tr (indexed and percent-encoded) while keeping non-URL URNs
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
  const redactedMagnet = redactTrackerURL(magnet);
  for (const secret of ["xs_secret_1", "dh_secret_1", "rss_secret_1", "ws_path_sec", "as_auth_sec", "abc12345"]) {
    assert.ok(!redactedMagnet.includes(secret), `Leaked ${secret} in ${redactedMagnet}`);
  }
  assert.ok(redactedMagnet.includes("xt=urn:btih:0123456789abcdef0123456789abcdef01234567"));
  assert.ok(redactedMagnet.includes("xs.2=urn:sha1:ABC123DEF456"));

  // 4. Short/medium Gazelle path passkeys (8-23 chars) and /passkey/, /pid/ labels vs benign slugs
  assert.equal(
    redactTrackerURL("https://gazelle.example.org/abc12345/announce"),
    "https://gazelle.example.org/REDACTED/announce"
  );
  assert.equal(
    redactTrackerURL("https://gazelle.example.org/myPassKey12345/announce"),
    "https://gazelle.example.org/REDACTED/announce"
  );
  assert.equal(
    redactTrackerURL("https://tracker.example.org/passkey/short99/announce"),
    "https://tracker.example.org/passkey/REDACTED/announce"
  );
  assert.equal(
    redactTrackerURL("https://tracker.example.org/pid/12345/announce"),
    "https://tracker.example.org/pid/REDACTED/announce"
  );
  const benignSlugUrl = "https://tracker.example.org/bittorrent-tracker-announce-v2/";
  assert.equal(redactTrackerURL(benignSlugUrl), benignSlugUrl);
  const longBenignSlug =
    "https://tracker.example.org/this-is-a-very-long-benign-documentation-slug/";
  assert.equal(redactTrackerURL(longBenignSlug), longBenignSlug);

  // 5. Free-text keys, compound keys, colon/space-delimited secrets, schemeless URLs & benign prose
  const freeTextSamples = [
    ["rsskey=rk_1 dlkey=dk_1 passhash=ph_1 downhash=dh_1", ["rk_1", "dk_1", "ph_1", "dh_1"]],
    ["session_id=s_1 pid=p_1 pk=pk_1 sig=sg_1 sign=sn_1", ["s_1", "p_1", "pk_1", "sg_1", "sn_1"]],
    ["user_passkey=up_1 client-api_key=cak_1", ["up_1", "cak_1"]],
    ["X-Transmission-Session-Id: tx_hdr_secret", ["tx_hdr_secret"]],
    ["Invalid passkey: 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]],
    ["Invalid passkey 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]],
    ["Failed tracker.example.org/0123456789abcdef/announce", ["0123456789abcdef"]],
  ];
  for (const [raw, secrets] of freeTextSamples) {
    const redacted = redactSensitiveText(raw);
    for (const secret of secrets) {
      assert.ok(!redacted.includes(secret), `Leaked ${secret} in ${redacted}`);
    }
    assert.ok(redacted.includes("REDACTED"));
    assert.equal(redactSensitiveText(redacted), redacted);
  }

  for (const benign of ["Invalid passkey provided", "Passkey: invalid", "Passkey not found"]) {
    assert.equal(redactSensitiveText(benign), benign);
  }

  // 6. ReDoS resistance on unclosed quotes with repeated backslashes
  const backslashes = "\\".repeat(40);
  const redosInputs = [
    `{"passkey":"${backslashes}`,
    `passkey: "${backslashes}`,
    `passkey "${backslashes}`,
    `passkey="${backslashes}`,
  ];
  const redosStart = Date.now();
  for (const input of redosInputs) {
    assert.equal(typeof redactSensitiveText(input), "string");
  }
  assert.ok(Date.now() - redosStart < 250, "Expected linear-time ReDoS-safe execution");

  // 7. Malformed percent-encoding in nested URLs and non-sensitive key=value skip edge cases
  const malformedPctPurePT =
    "purept://add?url=https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3DSECRET%ZZ";
  const redactedMalformedPctPurePT = redactTrackerURL(malformedPctPurePT);
  assert.ok(!redactedMalformedPctPurePT.includes("SECRET"));
  assert.ok(redactedMalformedPctPurePT.includes("REDACTED"));

  const invalidUtf8Adjacent =
    "purept://add?url=https%3A%2F%2Ftracker.org%2Fannounce%FF%3Fpasskey%3DSECRET2%2";
  const redactedInvalidUtf8 = redactTrackerURL(invalidUtf8Adjacent);
  assert.ok(!redactedInvalidUtf8.includes("SECRET2"));
  assert.ok(redactedInvalidUtf8.includes("REDACTED"));

  const malformedPctMagnet =
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567" +
    "&xs=https%3A%2F%2Ftracker.org%2Ft%3Fpasskey%3DXS_SECRET%ZZ";
  const redactedMalformedMagnet = redactTrackerURL(malformedPctMagnet);
  assert.ok(!redactedMalformedMagnet.includes("XS_SECRET"));
  assert.ok(redactedMalformedMagnet.includes("REDACTED"));

  const nonSensitiveThenSecret = redactSensitiveText("next=https://other.org/?passkey=sec2");
  assert.ok(!nonSensitiveThenSecret.includes("sec2"));
  assert.ok(nonSensitiveThenSecret.includes("passkey=REDACTED"));

  // 8. add-torrent.tsx redacts toast error messages
  const addTorrentSource = readFileSync(join(RAYCAST_ROOT, "src/add-torrent.tsx"), "utf8");
  assert.ok(addTorrentSource.includes('from "./redactor.js"'));
  const toastMatches = addTorrentSource.match(/redactSensitiveText\(/g) ?? [];
  assert.ok(toastMatches.length >= 2);
});
