import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  buildAddTorrentArgs,
  buildCLIArgs,
  buildDiagnosisMarkdown,
  formatAddTorrentHUD,
  formatReannounceHUD,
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
  isDeepLinkableTarget,
} from "../src/purept-url.js";
import { redactSensitiveText, redactTrackerURL } from "../src/redactor.js";

const __dirname = dirname(fileURLToPath(import.meta.url));
const RAYCAST_ROOT = join(__dirname, "..");

test("package.json declares expected Raycast manifest commands, scripts, devDependencies, and icon", () => {
  const pkg = JSON.parse(
    readFileSync(join(RAYCAST_ROOT, "package.json"), "utf8"),
  );
  assert.equal(pkg.name, "purept");
  assert.equal(pkg.title, "PurePT");
  assert.equal(pkg.icon, "command-icon.png");
  assert.deepEqual(pkg.platforms, ["macOS"]);
  for (const cmd of pkg.commands) {
    assert.equal(cmd.subtitle, "PurePT");
  }
  for (const pref of pkg.preferences) {
    assert.ok(
      typeof pref.placeholder === "string" && pref.placeholder.length > 0,
      `Missing placeholder for preference: ${pref.name}`,
    );
  }

  const iconPath = join(RAYCAST_ROOT, "assets", pkg.icon);
  assert.ok(existsSync(iconPath), `Missing Raycast icon asset: ${iconPath}`);
  const iconBytes = readFileSync(iconPath);
  assert.ok(iconBytes.length >= 24);
  assert.deepEqual(
    [...iconBytes.subarray(0, 8)],
    [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a],
  );
  const iconWidth = iconBytes.readUInt32BE(16);
  const iconHeight = iconBytes.readUInt32BE(20);
  assert.equal(iconWidth, 512);
  assert.equal(iconHeight, 512);

  for (const scriptName of ["build", "dev", "lint", "typecheck", "test"]) {
    assert.equal(
      typeof pkg.scripts?.[scriptName],
      "string",
      `Missing script: ${scriptName}`,
    );
  }
  for (const devDep of ["typescript", "@types/react", "@types/node"]) {
    assert.equal(
      typeof pkg.devDependencies?.[devDep],
      "string",
      `Missing devDependency: ${devDep}`,
    );
  }

  const commandNames = pkg.commands.map((c) => c.name);
  assert.deepEqual(commandNames, [
    "status",
    "errors",
    "toggle-turtle",
    "reannounce-errors",
    "add-torrent",
  ]);
  for (const cmd of commandNames) {
    assert.ok(
      existsSync(join(RAYCAST_ROOT, "src", `${cmd}.tsx`)),
      `Missing src/${cmd}.tsx`,
    );
  }
  const prefNames = pkg.preferences.map((p) => p.name);
  assert.deepEqual(prefNames, ["cliPath", "defaultServer"]);
  const cliPathPref = pkg.preferences.find((p) => p.name === "cliPath");
  assert.equal(cliPathPref?.type, "file");
  assert.equal(cliPathPref?.required, false);
});

test("purept-cli builds argument arrays safely without shell interpolation", async () => {
  assert.deepEqual(buildCLIArgs("status"), ["status", "--json"]);
  assert.deepEqual(buildCLIArgs("turtle", ["toggle"], { server: "Seedbox" }), [
    "turtle",
    "toggle",
    "--server=Seedbox",
    "--json",
  ]);
  assert.deepEqual(buildCLIArgs("status", [], { server: "--help" }), [
    "status",
    "--server=--help",
    "--json",
  ]);
  assert.deepEqual(buildCLIArgs("status", [], { server: "-eu" }), [
    "status",
    "--server=-eu",
    "--json",
  ]);
  assert.deepEqual(
    buildCLIArgs(
      "add",
      buildAddTorrentArgs({
        source: "--help",
        dir: "-downloads",
        labels: "-private,4k",
        paused: true,
      }),
      { server: "--json" },
    ),
    [
      "add",
      "--dir=-downloads",
      "--labels=-private,4k",
      "--paused",
      "--server=--json",
      "--json",
      "--",
      "--help",
    ],
  );
  assert.deepEqual(
    buildAddTorrentArgs({ source: "  -sample.torrent  ", dir: "  " }),
    ["--", "-sample.torrent"],
  );
  assert.deepEqual(
    buildCLIArgs("add", ["--dir=/tmp/out", "--", "--help"], {
      server: "Seedbox=1",
    }),
    ["add", "--dir=/tmp/out", "--server=Seedbox=1", "--json", "--", "--help"],
  );
  assert.deepEqual(buildCLIArgs("add", ["--", "-a.torrent"], { json: false }), [
    "add",
    "--",
    "-a.torrent",
  ]);
  assert.throws(() => buildAddTorrentArgs({ source: "   " }));
  assert.equal(
    resolvePurePTCLIPath("/custom/bin/purept"),
    "/custom/bin/purept",
  );
  assert.equal(
    resolvePurePTCLIPath("", {
      candidates: ["/a/purept", "/b/purept"],
      isExecutable: (p) => p === "/b/purept",
    }),
    "/b/purept",
  );
  assert.equal(
    resolvePurePTCLIPath("", {
      candidates: ["/missing"],
      isExecutable: () => false,
    }),
    "purept",
  );

  // Ensure purept-cli source uses execFile and never shell exec()
  const cliSource = readFileSync(
    join(RAYCAST_ROOT, "src/purept-cli.js"),
    "utf8",
  );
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
          engine: "transmission",
          isPTSafe: true,
          unsafeProtocols: [],
          isTurtleModeEnabled: false,
          uploadSpeedBytesPerSecond: 100,
          downloadSpeedBytesPerSecond: 200,
          activeTorrentCount: 1,
          seedingTorrentCount: 1,
          pausedTorrentCount: 0,
          errorTorrentCount: 0,
          protectedHitAndRunCount: 0,
          topHitAndRunTimers: [],
          "https://tracker.example/announce?downhash=keysecret999": "ok",
        }),
        "",
      );
    },
  });
  assert.ok(!JSON.stringify(parsed).includes("supersecret123"));
  assert.ok(!JSON.stringify(parsed).includes("keysecret999"));
  assert.ok(JSON.stringify(parsed).includes("REDACTED"));

  // Missing CLI (ENOENT) surfaces actionable install / preference guidance
  await assert.rejects(
    runPurePTCLI("status", [], {
      cliPath: "/missing/purept",
      execFileImpl: (_bin, _argv, _opts, cb) => {
        const err = Object.assign(new Error("spawn /missing/purept ENOENT"), {
          code: "ENOENT",
        });
        cb(err, "", "");
      },
    }),
    /PurePT CLI not found.*brew install --cask meqiangxu\/tap\/purept.*purept CLI Path/,
  );

  // Empty stderr must not echo Node's full command line (containing torrent source URL/passkey)
  const dlPasskey = "a1b2c3d4e5f60718293a4b5c6d7e8f90";
  const dlURL = `https://tracker.example/download/123/${dlPasskey}`;
  await assert.rejects(
    () =>
      runPurePTCLI("add", buildAddTorrentArgs({ source: dlURL }), {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          const err = Object.assign(
            new Error(`Command failed: /fake/purept add --json -- ${dlURL}`),
            { code: 1 },
          );
          cb(err, "", "");
        },
      }),
    (err) => {
      assert.match(err.message, /exit code 1/);
      assert.ok(!err.message.includes(dlPasskey));
      assert.ok(!err.message.includes(dlURL));
      return true;
    },
  );

  // Killed/timeout without stderr reports signal without leaking command args
  await assert.rejects(
    () =>
      runPurePTCLI("add", buildAddTorrentArgs({ source: dlURL }), {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          const err = Object.assign(
            new Error(`Command failed: /fake/purept add --json -- ${dlURL}`),
            { killed: true, signal: "SIGTERM" },
          );
          cb(err, "", "");
        },
      }),
    (err) => {
      assert.match(err.message, /SIGTERM/);
      assert.ok(!err.message.includes(dlPasskey));
      return true;
    },
  );

  // Non-JSON stderr echoing the download URL still redacts the passkey
  await assert.rejects(
    () =>
      runPurePTCLI("add", buildAddTorrentArgs({ source: dlURL }), {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          const err = Object.assign(new Error("Command failed"), { code: 1 });
          cb(err, "", `Failed to fetch ${dlURL}`);
        },
      }),
    (err) => {
      assert.ok(!err.message.includes(dlPasskey));
      assert.ok(err.message.includes("REDACTED"));
      return true;
    },
  );

  // Empty stdout and malformed shapes reject instead of resolving {}
  for (const [subcmd, stdout] of [
    ["status", ""],
    ["status", "{}"],
    ["status", JSON.stringify({ serverName: "Seedbox" })],
    ["errors", ""],
    ["errors", "{}"],
    ["errors", JSON.stringify({ serverName: "Seedbox", diagnoses: "bad" })],
    ["turtle", "{}"],
    ["reannounce", "{}"],
    ["add", "{}"],
  ]) {
    await assert.rejects(
      runPurePTCLI(subcmd, [], {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          cb(null, stdout, "");
        },
      }),
      stdout
        ? new RegExp(`Unexpected output from purept CLI '${subcmd}'`)
        : new RegExp(`Empty output from purept CLI '${subcmd}'`),
    );
  }

  await assert.rejects(
    () =>
      runPurePTCLI("status", [], {
        cliPath: "/fake/purept",
        execFileImpl: (_bin, _argv, _opts, cb) => {
          cb(
            new Error("Command failed"),
            "",
            JSON.stringify({
              error:
                "RPC failed for https://u:pw@tracker.example/announce/deadbeef1234567890",
            }),
          );
        },
      }),
    (err) => {
      assert.ok(!err.message.includes("deadbeef1234567890"));
      assert.ok(!err.message.includes(":pw@"));
      assert.ok(err.message.includes("REDACTED"));
      return true;
    },
  );
});

test("servers accepts empty and populated arrays of redacted server summaries", async () => {
  const server = {
    id: "7b27c65d-690b-4ca7-9ec6-82899f24257d",
    name: 'Home "passkey=abc123secret" 2026',
    engine: "transmission",
    address: "localhost:9091",
    useHTTPS: false,
    isLocal: true,
    isActive: true,
    fleetMonitoringEnabled: false,
  };
  const readServers = (payload) =>
    runPurePTCLI("servers", [], {
      cliPath: "/fake/purept",
      execFileImpl: (_bin, _argv, _opts, cb) =>
        cb(null, JSON.stringify(payload), ""),
    });

  assert.deepEqual(await readServers([]), []);
  // Quoted key=value text must remain valid after recursive redaction.
  assert.deepEqual(await readServers([server]), [
    { ...server, name: 'Home "passkey=REDACTED" 2026' },
  ]);
  for (const malformed of [
    server,
    [null],
    [server, { ...server, isActive: "yes" }],
  ]) {
    await assert.rejects(
      readServers(malformed),
      /Unexpected output.*'servers'/,
    );
  }
});

for (const command of ["status", "errors"]) {
  test(`${command} hides synchronous CLI errors before usePromise receives them`, async () => {
    await assert.rejects(
      runPurePTCLI(command, [], {
        cliPath: "/fake/purept",
        server: "Home\0 passkey=sample123",
      }),
      (err) => {
        assert.match(err.message, /Could not start PurePT CLI/);
        assert.doesNotMatch(err.stack, /sample123|--server/);
        return true;
      },
    );
  });
}

test("ENOENT in add arguments or diagnostics preserves partial success", async (t) => {
  for (const [source, server, name] of [
    ["ENOENT.torrent", "Home", "Release"],
    ["file.torrent", "ENOENT", "Release"],
    ["file.torrent", "Home", "ENOENT"],
  ]) {
    await t.test(`${source} / ${server} / ${name}`, async () => {
      const message = `Added '${name}' on ${server}, but failed to assign labels: offline`;
      const args = buildAddTorrentArgs({ source, labels: "linux" });
      await assert.rejects(
        runPurePTCLI("add", args, {
          cliPath: "/fake/purept",
          server,
          execFileImpl: (bin, argv, _opts, cb) => {
            const err = new Error(`Command failed: ${bin} ${argv.join(" ")}`);
            cb(
              Object.assign(err, { code: 1 }),
              "",
              JSON.stringify({ error: message }),
            );
          },
        }),
        { message },
      );
    });
  }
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
  assert.throws(() => buildAddTorrentURL({ url: "http://" }));
  assert.throws(() => buildAddTorrentURL({ url: "https://" }));
  assert.throws(() =>
    buildAddTorrentURL({ url: "http:///path/to/file.torrent" }),
  );
  assert.throws(() =>
    buildAddTorrentURL({ url: "http://\\path/to/file.torrent" }),
  );
  assert.throws(() =>
    buildAddTorrentURL({ url: "magnet:?xt=urn:btih:abc", dir: "relative/dir" }),
  );
  assert.throws(() =>
    buildAddTorrentURL({ url: "magnet:?xt=urn:btih:abc", dir: "/data/../etc" }),
  );
  assert.throws(() =>
    buildAddTorrentURL({ url: "magnet:?xt=urn:btih:abc", dir: "/.." }),
  );

  assert.ok(
    buildAddTorrentURL({ url: "http://[::1]:8080/sample.torrent" }).startsWith(
      "purept://add?",
    ),
  );

  assert.equal(isDeepLinkableTarget("magnet:?xt=urn:btih:abc"), true);
  assert.equal(
    isDeepLinkableTarget("  HTTPS://tracker.example/file.torrent "),
    true,
  );
  assert.equal(
    isDeepLinkableTarget("/Users/test/Downloads/file.torrent"),
    false,
  );
  assert.equal(isDeepLinkableTarget("~/Downloads/file.torrent"), false);
  assert.equal(isDeepLinkableTarget(""), false);
});

test("HUD formatters and TSX commands handle duplicate, paused, truncated, diagnosis, and unsafe protocols", () => {
  const dupHud = formatAddTorrentHUD({
    serverName: "Seedbox https://tracker.org/announce?passkey=sec1",
    torrentName: "Linux.ISO",
    isDuplicate: true,
    paused: false,
  });
  assert.ok(dupHud.includes("duplicate"));
  assert.ok(!dupHud.includes("sec1"));

  const pausedHud = formatAddTorrentHUD({
    serverName: "Seedbox",
    torrentName: "Ubuntu.ISO",
    isDuplicate: false,
    paused: true,
  });
  assert.ok(pausedHud.includes("paused"));

  const normalHud = formatAddTorrentHUD({
    serverName: "Seedbox",
    torrentName: "Debian.ISO",
    isDuplicate: false,
    paused: false,
  });
  assert.equal(normalHud, "Added 'Debian.ISO' to Seedbox");

  const reannounceTrunc = formatReannounceHUD({
    serverName: "Seedbox",
    reannouncedIDs: ["a", "b"],
    skippedCooldown: [{ torrentID: "c", retryAfterSeconds: 30 }],
    truncatedCount: 4,
  });
  assert.ok(reannounceTrunc.includes("4 truncated"));

  const errorsSrc = readFileSync(join(RAYCAST_ROOT, "src/errors.tsx"), "utf8");
  assert.ok(errorsSrc.includes("buildDiagnosisMarkdown"));
  assert.ok(errorsSrc.includes("List.Item.Detail"));
  assert.ok(errorsSrc.includes("buildOpenURL"));
  assert.ok(errorsSrc.includes("redactSensitiveText"));

  const statusSrc = readFileSync(join(RAYCAST_ROOT, "src/status.tsx"), "utf8");
  assert.ok(statusSrc.includes("unsafeProtocols"));
  assert.ok(statusSrc.includes("topHitAndRunTimers.map"));
  assert.ok(statusSrc.includes("Action.CopyToClipboard"));
  assert.ok(statusSrc.includes("redactSensitiveText"));

  const addSrc = readFileSync(
    join(RAYCAST_ROOT, "src/add-torrent.tsx"),
    "utf8",
  );
  assert.ok(addSrc.includes("buildAddTorrentArgs"));
  assert.ok(!addSrc.includes('"--dir"'));
  assert.ok(!addSrc.includes('"--labels"'));
  assert.ok(addSrc.includes("isDeepLinkableTarget"));
  assert.ok(addSrc.includes("formatAddTorrentHUD"));

  const injectedMarkdown = buildDiagnosisMarkdown({
    torrentID: "abc",
    torrentName:
      "Linux\n\n![beacon](https://attacker.example/beacon.png) ![x][ref]\n[ref]: https://attacker.example/ref.png <img src=https://attacker.example/h.png> # **bold** \\",
    trackerHosts: ["tracker.example"],
    title: "Err\n[click](https://evil.example) **break** \\",
    redactedErrorMessage:
      "bad ``` error\r\n\r\n![img](https://attacker.example/err.png)\r\n````",
    explanation:
      "1. Step\n2) Next\n= Setext\n- Bullet\n![e](https://attacker.example/e.png)\n<a href='https://evil.example'>x</a>",
    recommendedAction: "Try `cmd` and + item or [link](https://evil.example)",
  });
  const [heading, titleLine] = injectedMarkdown.split("\n\n");
  assert.ok(!heading.includes("\n"));
  assert.ok(
    heading.includes(
      "\\!\\[beacon\\]\\(https://attacker.example/beacon.png\\)",
    ),
  );
  assert.ok(heading.includes("\\<img src"));
  assert.ok(heading.includes("\\#"));
  assert.ok(heading.endsWith("\\\\"));
  assert.ok(!titleLine.includes("\n"));
  assert.ok(titleLine.includes("\\[click\\]\\(https://evil.example\\)"));
  assert.ok(titleLine.includes("\\*\\*break\\*\\*"));
  assert.ok(titleLine.endsWith("\\\\**"));
  assert.ok(!injectedMarkdown.includes("\r"));
  assert.ok(
    injectedMarkdown.includes(
      "`````text\nbad ``` error\n\n![img](https://attacker.example/err.png)\n````\n`````",
    ),
  );
  const tailSections = injectedMarkdown.split("## Explanation\n")[1];
  const [expText, actText] = tailSections.split("\n\n## Recommended Action\n");
  assert.ok(expText.includes("1\\. Step"));
  assert.ok(expText.includes("2\\) Next"));
  assert.ok(expText.includes("\\= Setext"));
  assert.ok(expText.includes("\\- Bullet"));
  assert.ok(expText.includes("\\!\\[e\\]\\(https://attacker.example/e.png\\)"));
  assert.ok(expText.includes("\\<a href='https://evil.example'\\>"));
  assert.ok(actText.includes("\\`cmd\\`"));
  assert.ok(actText.includes("\\+ item"));
  assert.ok(actText.includes("\\[link\\]\\(https://evil.example\\)"));

  const minimalMarkdown = buildDiagnosisMarkdown({
    torrentID: "min",
    torrentName: "Ubuntu-24.04.iso",
    trackerHosts: [],
    redactedErrorMessage: "timeout\n",
  });
  assert.equal(
    minimalMarkdown,
    "# Ubuntu\\-24.04.iso\n\n```text\ntimeout\n```",
  );
  const tildeMarkdown = buildDiagnosisMarkdown({
    torrentID: "tilde",
    torrentName: "Sample",
    trackerHosts: [],
    redactedErrorMessage: "~~~\n![x](https://attacker.example/t.png)",
  });
  assert.equal(
    tildeMarkdown,
    "# Sample\n\n```text\n~~~\n![x](https://attacker.example/t.png)\n```",
  );
  // Regression: many backtick runs must not overflow the call stack via Math.max spread
  const manyBackticks = "`a".repeat(150000);
  const largeMarkdown = buildDiagnosisMarkdown({
    torrentID: "large",
    torrentName: "Large",
    trackerHosts: [],
    redactedErrorMessage: manyBackticks,
  });
  assert.equal(
    largeMarkdown,
    `# Large\n\n\`\`\`text\n${manyBackticks}\n\`\`\``,
  );

  const reannounceSrc = readFileSync(
    join(RAYCAST_ROOT, "src/reannounce-errors.tsx"),
    "utf8",
  );
  assert.ok(reannounceSrc.includes("formatReannounceHUD"));
  assert.ok(reannounceSrc.includes("redactSensitiveText"));

  const turtleSrc = readFileSync(
    join(RAYCAST_ROOT, "src/toggle-turtle.tsx"),
    "utf8",
  );
  assert.ok(turtleSrc.includes("redactSensitiveText"));
});

test("redactor strips passkeys, credentials, and SID tokens", () => {
  const tracker = redactTrackerURL(
    "https://user:secretpass@tracker.example.org/announce/0123456789abcdef0123456789abcdef?passkey=mykey999",
  );
  assert.ok(!tracker.includes("secretpass"));
  assert.ok(!tracker.includes("0123456789abcdef0123456789abcdef"));
  assert.ok(!tracker.includes("mykey999"));
  assert.ok(tracker.includes("REDACTED"));

  const text = redactSensitiveText(
    "Authorization: Basic dXNlcjpwYXNz sid=abc12345 passkey=xyz999",
  );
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
    "https://tracker.example.org/torrent.php?id=42&passkey=xs_secret_1",
  );
  const encodedMT = encodeURIComponent(
    "https://tracker.example.org/manifest?downhash=dh_secret_1&rsskey=rss_secret_1",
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
  for (const secret of [
    "xs_secret_1",
    "dh_secret_1",
    "rss_secret_1",
    "ws_path_sec",
    "as_auth_sec",
    "abc12345",
  ]) {
    assert.ok(
      !redactedMagnet.includes(secret),
      `Leaked ${secret} in ${redactedMagnet}`,
    );
  }
  assert.ok(
    redactedMagnet.includes(
      "xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
    ),
  );
  assert.ok(redactedMagnet.includes("xs.2=urn:sha1:ABC123DEF456"));

  // 4. Short/medium Gazelle path passkeys (8-23 chars) and /passkey/, /pid/ labels vs benign slugs
  assert.equal(
    redactTrackerURL("https://gazelle.example.org/abc12345/announce"),
    "https://gazelle.example.org/REDACTED/announce",
  );
  assert.equal(
    redactTrackerURL("https://gazelle.example.org/myPassKey12345/announce"),
    "https://gazelle.example.org/REDACTED/announce",
  );
  assert.equal(
    redactTrackerURL("https://tracker.example.org/passkey/short99/announce"),
    "https://tracker.example.org/passkey/REDACTED/announce",
  );
  assert.equal(
    redactTrackerURL("https://tracker.example.org/pid/12345/announce"),
    "https://tracker.example.org/pid/REDACTED/announce",
  );
  const benignSlugUrl =
    "https://tracker.example.org/bittorrent-tracker-announce-v2/";
  assert.equal(redactTrackerURL(benignSlugUrl), benignSlugUrl);
  const longBenignSlug =
    "https://tracker.example.org/this-is-a-very-long-benign-documentation-slug/";
  assert.equal(redactTrackerURL(longBenignSlug), longBenignSlug);

  // 5. Free-text keys, compound keys, colon/space-delimited secrets, schemeless URLs & benign prose
  const freeTextSamples = [
    [
      "rsskey=rk_1 dlkey=dk_1 passhash=ph_1 downhash=dh_1",
      ["rk_1", "dk_1", "ph_1", "dh_1"],
    ],
    [
      "session_id=s_1 pid=p_1 pk=pk_1 sig=sg_1 sign=sn_1",
      ["s_1", "p_1", "pk_1", "sg_1", "sn_1"],
    ],
    ["user_passkey=up_1 client-api_key=cak_1", ["up_1", "cak_1"]],
    ["X-Transmission-Session-Id: tx_hdr_secret", ["tx_hdr_secret"]],
    [
      "Invalid passkey: 0123456789abcdef0123456789abcdef",
      ["0123456789abcdef0123456789abcdef"],
    ],
    [
      "Invalid passkey 0123456789abcdef0123456789abcdef",
      ["0123456789abcdef0123456789abcdef"],
    ],
    [
      "Failed tracker.example.org/0123456789abcdef/announce",
      ["0123456789abcdef"],
    ],
  ];
  for (const [raw, secrets] of freeTextSamples) {
    const redacted = redactSensitiveText(raw);
    for (const secret of secrets) {
      assert.ok(!redacted.includes(secret), `Leaked ${secret} in ${redacted}`);
    }
    assert.ok(redacted.includes("REDACTED"));
    assert.equal(redactSensitiveText(redacted), redacted);
  }

  for (const benign of [
    "Invalid passkey provided",
    "Passkey: invalid",
    "Passkey not found",
  ]) {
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
  assert.ok(
    Date.now() - redosStart < 250,
    "Expected linear-time ReDoS-safe execution",
  );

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

  const nonSensitiveThenSecret = redactSensitiveText(
    "next=https://other.org/?passkey=sec2",
  );
  assert.ok(!nonSensitiveThenSecret.includes("sec2"));
  assert.ok(nonSensitiveThenSecret.includes("passkey=REDACTED"));

  // 8. Cookie/Set-Cookie SID/QBT_SID_<port> headers and trailing whitespace on known tracker URLs
  const cookieVectors = [
    ["Cookie:SID=mysecret12345", "Cookie:SID=REDACTED"],
    [
      "Set-Cookie:QBT_SID_8080=mysecret12345",
      "Set-Cookie:QBT_SID_8080=REDACTED",
    ],
    [
      "Cookie: SID=mysecret12345; theme=dark",
      "Cookie: SID=REDACTED; theme=dark",
    ],
    [
      "Set-Cookie: QBT_SID_8080=mysecret12345; HttpOnly",
      "Set-Cookie: QBT_SID_8080=REDACTED; HttpOnly",
    ],
    [
      'cookie="SID=mysecret12345; theme=dark"',
      'cookie="SID=REDACTED; theme=dark"',
    ],
    ["cookie=SID=mysecret12345; path=/", "cookie=SID=REDACTED; path=/"],
    [
      '{"Cookie":"SID=mysecret12345; path=/"}',
      '{"Cookie":"SID=REDACTED; path=/"}',
    ],
    ["PHPSESSID=secretphp123", "PHPSESSID=REDACTED"],
    [
      "Cookie: PHPSESSID=secretphp123; theme=dark",
      "Cookie: PHPSESSID=REDACTED; theme=dark",
    ],
    ["session=secretsess456", "session=REDACTED"],
    [
      "Set-Cookie: session=secretsess456; HttpOnly",
      "Set-Cookie: session=REDACTED; HttpOnly",
    ],
    ["rack.session=secrack789", "rack.session=REDACTED"],
    ["connect.sid=s%3Asecretconnect.sig", "connect.sid=REDACTED"],
    [
      "Cookie: theme=dark; connect.sid=s%3Asecretconnect.sig; PHPSESSID=p1",
      "Cookie: theme=dark; connect.sid=REDACTED; PHPSESSID=REDACTED",
    ],
    ["ASP.NET_SessionId=aspsec123", "ASP.NET_SessionId=REDACTED"],
    [
      '{"PHPSESSID":"s1","connect.sid":"s2","session":"s3"}',
      '{"PHPSESSID":"REDACTED","connect.sid":"REDACTED","session":"REDACTED"}',
    ],
  ];
  for (const [raw, expected] of cookieVectors) {
    const out = redactSensitiveText(raw);
    assert.equal(out, expected);
    assert.equal(redactSensitiveText(out), out);
  }
  // Download-path passkeys are redacted while numeric IDs, .torrent filenames, and release URLs stay intact
  assert.equal(
    redactTrackerURL(
      "https://tracker.example/download/123/a1b2c3d4e5f60718293a4b5c6d7e8f90",
    ),
    "https://tracker.example/download/123/REDACTED",
  );
  assert.equal(
    redactSensitiveText(
      "Failed https://tracker.example/download/123/a1b2c3d4e5f60718293a4b5c6d7e8f90",
    ),
    "Failed https://tracker.example/download/123/REDACTED",
  );
  assert.equal(
    redactTrackerURL(
      "https://tracker.example/download/a1b2c3d4e5f60718293a4b5c6d7e8f90/123.torrent",
    ),
    "https://tracker.example/download/REDACTED/123.torrent",
  );
  assert.equal(
    redactTrackerURL(
      "https://github.com/meqiangxu/PurePT/releases/download/v2.4.0/PurePT-2.4.0.dmg",
    ),
    "https://github.com/meqiangxu/PurePT/releases/download/v2.4.0/PurePT-2.4.0.dmg",
  );
  assert.equal(
    redactTrackerURL("tracker.org/0123456789abcdef0123456789abcdef "),
    "tracker.org/REDACTED",
  );

  // 9. Parity vectors: userinfo purept://, percent-encoded queries, and depth-8/9 fail-closed nesting
  for (const [raw, secret] of [
    ["purept://user:topsecret@evil.example/foo", "topsecret"],
    ["query%3Frsskey%3Denc_rss_secret%26id%3D7", "enc_rss_secret"],
    ["Error: https://tracker.org/announce?a=1%26passkey%3Dsec1%26b=2", "sec1"],
    [
      "Error: https://tracker.org/announce?next=https%3A%2F%2Fother.org%2F%3Fpasskey%3Dsec1%26foo%3Dbar",
      "sec1",
    ],
  ]) {
    const out = redactSensitiveText(raw);
    assert.ok(!out.includes(secret), `Leaked ${secret} in ${out}`);
    assert.ok(out.includes("REDACTED"));
    assert.equal(redactSensitiveText(out), out);
  }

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
  for (const [sample, secret] of [
    [
      wrapPurePT("https://tracker.example.org/announce?passkey=leafsecret", 9),
      "leafsecret",
    ],
    [
      wrapPurePT("tracker.org/0123456789abcdef0123456789abcdef", 9),
      "0123456789abcdef0123456789abcdef",
    ],
    [wrapPurePT("user:topsecret@tracker.org/announce", 9), "topsecret"],
    [
      wrapPurePT(
        "https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dleafsecret",
        8,
      ),
      "leafsecret",
    ],
    [
      wrapMagnet("tracker.org/0123456789abcdef0123456789abcdef", 9),
      "0123456789abcdef0123456789abcdef",
    ],
    [
      wrapMagnet("https://tracker.example.org/announce?passkey=leafsecret", 9),
      "leafsecret",
    ],
  ]) {
    const out = redactTrackerURL(sample);
    assert.ok(!out.includes(secret), `Leaked ${secret} in ${out}`);
    assert.ok(out.includes("REDACTED"));
  }
  let fullyDecodedUrn = redactTrackerURL(
    wrapMagnet("urn:sha1:ABC123DEF456", 9),
  );
  for (let i = 0; i < 10; i++) {
    fullyDecodedUrn = decodeURIComponent(fullyDecodedUrn);
  }
  assert.ok(fullyDecodedUrn.includes("urn:sha1:ABC123DEF456"));
  assert.ok(
    !redactTrackerURL(
      wrapMagnet("urn:evil:https%3A%2F%2Ftracker.org%3Fpasskey%3Durnsec", 9),
    ).includes("urnsec"),
  );

  // 10. add-torrent.tsx redacts toast error messages
  const addTorrentSource = readFileSync(
    join(RAYCAST_ROOT, "src/add-torrent.tsx"),
    "utf8",
  );
  assert.ok(addTorrentSource.includes('from "./redactor.js"'));
  const toastMatches = addTorrentSource.match(/redactSensitiveText\(/g) ?? [];
  assert.ok(toastMatches.length >= 2);
});

test("bilingual READMEs and Raycast README align with manifest, URL routes, CLI, MCP, and Keychain rules", () => {
  const repoRoot = join(RAYCAST_ROOT, "..", "..");
  const pkg = JSON.parse(
    readFileSync(join(RAYCAST_ROOT, "package.json"), "utf8"),
  );
  const commandNames = pkg.commands.map((c) => c.name);
  const prefNames = pkg.preferences.map((p) => p.name);
  const readmeEn = readFileSync(join(repoRoot, "README.md"), "utf8");
  const readmeZh = readFileSync(join(repoRoot, "README.zh-CN.md"), "utf8");
  const readmeRaycast = readFileSync(join(RAYCAST_ROOT, "README.md"), "utf8");
  const mcpServerSrc = readFileSync(
    join(repoRoot, "Sources/PurePTCore/Services/PurePTMCPServer.swift"),
    "utf8",
  );
  const mcpMainSrc = readFileSync(
    join(repoRoot, "Sources/PurePTMCP/PurePTMCPMain.swift"),
    "utf8",
  );

  // Extract authoritative 7 MCP tool names from PurePTMCPServer.toolDefinitions
  const toolCatalogMatch = mcpServerSrc.match(
    /public static let toolDefinitions: \[MCPToolDefinition\] = \[([\s\S]*?)\n  \]/,
  );
  assert.ok(toolCatalogMatch, "Could not locate MCP toolDefinitions");
  const mcpTools = [
    ...toolCatalogMatch[1].matchAll(/name:\s*"(purept_[a-z_]+)"/g),
  ].map((m) => m[1]);
  assert.equal(mcpTools.length, 7, "Expected 7 MCP tools in catalog");

  // Extract authoritative recovery authReq JSON from PurePTMCPMain.swift
  const authReqBlockMatch = mcpMainSrc.match(
    /let authReq =([\s\S]*?)\n\s*print\(/,
  );
  assert.ok(authReqBlockMatch, "Could not locate authReq in PurePTMCPMain");
  const authParts = [
    ...authReqBlockMatch[1].matchAll(/"((?:\\.|[^"\\])*)"/g),
  ].map((m) => JSON.parse(`"${m[1]}"`));
  const authReqJSON = authParts.join("");
  const parsedAuthReq = JSON.parse(authReqJSON);
  assert.equal(parsedAuthReq.jsonrpc, "2.0");
  assert.equal(parsedAuthReq.method, "tools/call");
  assert.equal(parsedAuthReq.params.name, "purept_list_torrents");
  assert.equal(parsedAuthReq.params.arguments.limit, 1);

  const expectedHelperMCP =
    "/Applications/PurePT.app/Contents/Helpers/purept-mcp";

  assert.ok(
    readmeRaycast.split("## Keychain Access")[1]?.includes("`cliPath`"),
    "Raycast recovery must account for a configured CLI executable",
  );
  assert.ok(
    mcpMainSrc.includes("host's command"),
    "MCP help must cover hosts configured with a different executable",
  );

  for (const [label, doc] of [
    ["README.md", readmeEn],
    ["README.zh-CN.md", readmeZh],
    ["Extensions/Raycast/README.md", readmeRaycast],
  ]) {
    for (const cmd of commandNames) {
      assert.ok(
        doc.includes(`\`${cmd}\``),
        `${label} missing command \`${cmd}\``,
      );
    }
    for (const pref of prefNames) {
      assert.ok(
        doc.includes(`\`${pref}\``),
        `${label} missing preference \`${pref}\``,
      );
    }
    assert.ok(
      !/run\s+`(?:PurePT\.app\/Contents\/Helpers\/)?purept status`/i.test(doc),
      `${label} must not tell users to run \`purept status\` for MCP auth`,
    );
    assert.ok(
      /does NOT (?:authorize|grant access to) `purept-mcp`|不会同时授权 `purept-mcp`/.test(
        doc,
      ),
      `${label} must state approving purept does not grant purept-mcp access`,
    );
  }

  // Ensure Raycast search is only mentioned as explicitly absent
  for (const [label, doc] of [
    ["README.md", readmeEn],
    ["README.zh-CN.md", readmeZh],
    ["Extensions/Raycast/README.md", readmeRaycast],
  ]) {
    const raycastLines =
      label === "Extensions/Raycast/README.md"
        ? doc.split("\n")
        : doc
            .split("\n")
            .filter((line) =>
              /raycast|通用种子搜索|搜索种子|torrent search/i.test(line),
            );
    for (const line of raycastLines) {
      const isExplicitNegation =
        /\bno\b(?:\*\*|\s)*general torrent search/i.test(line) ||
        /不包含(?:\*\*|\s)*通用种子搜索/.test(line);
      if (isExplicitNegation) {
        continue;
      }
      assert.ok(
        !/torrent\s+search/i.test(line) && !/搜索种子|种子搜索/.test(line),
        `${label} advertises Raycast torrent search: ${line}`,
      );
    }
  }

  for (const [label, doc] of [
    ["README.md", readmeEn],
    ["README.zh-CN.md", readmeZh],
  ]) {
    for (const route of [
      "purept://open",
      "purept://status",
      "purept://errors",
      "purept://create",
      "purept://add",
    ]) {
      assert.ok(doc.includes(route), `${label} missing route ${route}`);
    }
    const addLine = doc.split("\n").find((line) => line.includes("`add <"));
    assert.ok(
      /PT Safe Mode is enabled.*without `--paused`|启用 PT Safe Mode.*未指定 `--paused`/.test(
        addLine,
      ),
      `${label} must describe both conditions for add verification`,
    );
    assert.ok(
      doc.slice(doc.indexOf("**Ad-hoc")).includes("`cliPath`"),
      `${label} must account for custom helper paths during recovery`,
    );
    for (const cliSub of [
      "servers [--json]",
      "status [--server <name|id>] [--json]",
      "errors [--server <name|id>] [--json]",
      "turtle [status|on|off|toggle] [--server <name|id>] [--json]",
      "add <file.torrent|magnet:?...>",
      "reannounce [<id>...] [--errors] [--server <name|id>] [--json]",
    ]) {
      assert.ok(doc.includes(cliSub), `${label} missing CLI syntax: ${cliSub}`);
    }
    assert.ok(
      /servers[\s\S]{0,160}exit code `2`|servers[\s\S]{0,160}退出码 `2`/.test(
        doc,
      ),
      `${label} missing servers --server exit code 2 note`,
    );
    for (const toolName of mcpTools) {
      assert.ok(
        doc.includes(`\`${toolName}\``),
        `${label} missing ${toolName}`,
      );
    }
    assert.ok(
      doc.includes(`printf '%s\\n' '${authReqJSON}'`),
      `${label} recovery command must match PurePTMCPMain authReq verbatim`,
    );
    assert.ok(
      doc.includes(
        "Extensions/Raycast/README.md#development--offline-verification",
      ),
      `${label} missing Raycast import instructions link`,
    );
    assert.ok(
      doc.includes("claude_desktop_config.json") &&
        doc.includes(".cursor/mcp.json") &&
        doc.includes(".codex/config.toml") &&
        doc.includes(`codex mcp add purept -- ${expectedHelperMCP}`) &&
        doc.includes("keychain-access-groups"),
      `${label} missing host-specific MCP or Keychain entitlement details`,
    );

    // Parse fenced JSON MCP block and assert exact helper path
    const jsonBlocks = [...doc.matchAll(/```json\n([\s\S]*?)\n\s*```/g)];
    assert.ok(jsonBlocks.length >= 1, `${label} missing JSON MCP example`);
    const dedentedJSON = jsonBlocks[0][1].replace(/^ {4}/gm, "");
    const parsedMCP = JSON.parse(dedentedJSON);
    assert.equal(
      parsedMCP?.mcpServers?.purept?.command,
      expectedHelperMCP,
      `${label} JSON MCP command mismatch`,
    );

    // Validate Codex TOML block references the exact helper path
    const tomlBlocks = [...doc.matchAll(/```toml\n([\s\S]*?)\n\s*```/g)];
    assert.ok(tomlBlocks.length >= 1, `${label} missing TOML MCP example`);
    const dedentedTOML = tomlBlocks[0][1].replace(/^ {4}/gm, "");
    assert.ok(
      dedentedTOML.includes("[mcp_servers.purept]") &&
        dedentedTOML.includes(`command = "${expectedHelperMCP}"`),
      `${label} TOML MCP config mismatch`,
    );
  }
});
