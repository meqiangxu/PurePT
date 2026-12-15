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

  // Redacts passkey leaked in CLI JSON output or error stderr
  const parsed = await runPurePTCLI("status", [], {
    cliPath: "/fake/purept",
    execFileImpl: (_bin, argv, _opts, cb) => {
      assert.deepEqual(argv, ["status", "--json"]);
      cb(
        null,
        JSON.stringify({
          serverName: "https://tracker.example/announce?passkey=supersecret123",
        }),
        ""
      );
    },
  });
  assert.ok(!JSON.stringify(parsed).includes("supersecret123"));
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
