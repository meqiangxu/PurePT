import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const BROWSER_DIR = path.resolve(TEST_DIR, "..");
const INSTALL_SCRIPT = path.join(BROWSER_DIR, "native-host/install_native_host.sh");
const CONVERT_SCRIPT = path.join(BROWSER_DIR, "safari/convert_to_safari.sh");
const PACKAGE_SCRIPT = path.join(BROWSER_DIR, "scripts/package_extension.sh");

const VALID_EXT_ID = "abcdefghijklmnopabcdefghijklmnop";

function withTempDir(fn) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "purept-browser-scripts-"));
  try {
    return fn(dir);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test("install_native_host.sh rejects missing flag values and missing explicit browser dirs", () => {
  withTempDir((fakeHome) => {
    const env = { ...process.env, HOME: fakeHome };

    const missingExt = spawnSync("bash", [INSTALL_SCRIPT, "--extension-id"], {
      env,
      encoding: "utf8",
    });
    assert.notEqual(missingExt.status, 0);
    assert.match(missingExt.stderr, /--extension-id requires a value/);

    const missingBrowser = spawnSync("bash", [INSTALL_SCRIPT, "--browser"], {
      env,
      encoding: "utf8",
    });
    assert.notEqual(missingBrowser.status, 0);
    assert.match(missingBrowser.stderr, /--browser requires a value/);

    const missingExplicitDir = spawnSync(
      "bash",
      [INSTALL_SCRIPT, "--extension-id", VALID_EXT_ID, "--browser", "brave"],
      { env, encoding: "utf8" }
    );
    assert.notEqual(missingExplicitDir.status, 0);
    assert.match(missingExplicitDir.stderr, /Browser directory not found for brave/);
    const shimPath = path.join(fakeHome, ".local/share/purept/purept-native-host");
    assert.equal(fs.existsSync(shimPath), false);

    // Invalid extension ID and unknown browser fail non-zero.
    const badId = spawnSync(
      "bash",
      [INSTALL_SCRIPT, "--extension-id", "not-valid-id"],
      { env, encoding: "utf8" }
    );
    assert.notEqual(badId.status, 0);

    const badBrowser = spawnSync(
      "bash",
      [INSTALL_SCRIPT, "--extension-id", VALID_EXT_ID, "--browser", "netscape"],
      { env, encoding: "utf8" }
    );
    assert.notEqual(badBrowser.status, 0);

    // When explicit browser parent directory exists, install and uninstall succeed.
    const braveParent = path.join(fakeHome, "Library/Application Support/BraveSoftware/Brave-Browser");
    fs.mkdirSync(braveParent, { recursive: true });
    const installed = spawnSync(
      "bash",
      [INSTALL_SCRIPT, "--extension-id", VALID_EXT_ID, "--browser", "brave"],
      { env, encoding: "utf8" }
    );
    assert.equal(installed.status, 0, installed.stderr);
    const manifestPath = path.join(braveParent, "NativeMessagingHosts/com.purept.companion.json");
    assert.equal(fs.existsSync(manifestPath), true);
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
    assert.deepEqual(manifest.allowed_origins, [`chrome-extension://${VALID_EXT_ID}/`]);

    const uninstalled = spawnSync(
      "bash",
      [INSTALL_SCRIPT, "--uninstall", "--browser", "brave"],
      { env, encoding: "utf8" }
    );
    assert.equal(uninstalled.status, 0, uninstalled.stderr);
    assert.equal(fs.existsSync(manifestPath), false);
  });
});

test("package_extension.sh guards missing --output-dir value and packages zip + safari stage", () => {
  withTempDir((tmpDir) => {
    const missingVal = spawnSync("bash", [PACKAGE_SCRIPT, "--output-dir"], {
      encoding: "utf8",
    });
    assert.notEqual(missingVal.status, 0);
    assert.match(missingVal.stderr, /--output-dir requires a value/);

    const emptyVal = spawnSync("bash", [PACKAGE_SCRIPT, "--output-dir", ""], {
      encoding: "utf8",
    });
    assert.notEqual(emptyVal.status, 0);

    const unknownArg = spawnSync("bash", [PACKAGE_SCRIPT, "--bogus"], {
      encoding: "utf8",
    });
    assert.notEqual(unknownArg.status, 0);

    const ok = spawnSync("bash", [PACKAGE_SCRIPT, "--output-dir", tmpDir], {
      encoding: "utf8",
    });
    assert.equal(ok.status, 0, ok.stderr);
    assert.equal(fs.existsSync(path.join(tmpDir, "purept-companion-chrome-mv3.zip")), true);
    assert.equal(fs.existsSync(path.join(tmpDir, "safari-staged/manifest.json")), true);
  });
});

test("convert_to_safari.sh fails non-zero when converter omits SafariWebExtensionHandler.swift", () => {
  withTempDir((tmpDir) => {
    const binDir = path.join(tmpDir, "bin");
    fs.mkdirSync(binDir, { recursive: true });
    const fakeXcrun = path.join(binDir, "xcrun");

    // 1. Converter missing -> non-zero after staging.
    fs.writeFileSync(fakeXcrun, "#!/usr/bin/env bash\nexit 1\n", { mode: 0o755 });
    const outMissing = path.join(tmpDir, "out-missing");
    const missingRes = spawnSync("bash", [CONVERT_SCRIPT, outMissing], {
      env: { ...process.env, PATH: `${binDir}:${process.env.PATH}` },
      encoding: "utf8",
    });
    assert.notEqual(missingRes.status, 0);
    assert.equal(fs.existsSync(path.join(outMissing, "staged-extension/manifest.json")), true);

    // 2. Converter succeeds without creating SafariWebExtensionHandler.swift -> must exit non-zero.
    fs.writeFileSync(
      fakeXcrun,
      [
        "#!/usr/bin/env bash",
        'if [[ "$1" == "--find" ]]; then echo /usr/bin/true; exit 0; fi',
        "exit 0",
        "",
      ].join("\n"),
      { mode: 0o755 }
    );
    const outNoHandler = path.join(tmpDir, "out-no-handler");
    const noHandlerRes = spawnSync("bash", [CONVERT_SCRIPT, outNoHandler], {
      env: { ...process.env, PATH: `${binDir}:${process.env.PATH}` },
      encoding: "utf8",
    });
    assert.notEqual(noHandlerRes.status, 0);
    assert.match(noHandlerRes.stderr, /SafariWebExtensionHandler\.swift not found/);

    // 3. Converter creates SafariWebExtensionHandler.swift -> replaced with custom handler, exit 0.
    const outOk = path.join(tmpDir, "out-ok");
    fs.writeFileSync(
      fakeXcrun,
      [
        "#!/usr/bin/env bash",
        'if [[ "$1" == "--find" ]]; then echo /usr/bin/true; exit 0; fi',
        `mkdir -p "${outOk}/App"`,
        `echo "// placeholder" > "${outOk}/App/SafariWebExtensionHandler.swift"`,
        "exit 0",
        "",
      ].join("\n"),
      { mode: 0o755 }
    );
    const okRes = spawnSync("bash", [CONVERT_SCRIPT, outOk], {
      env: { ...process.env, PATH: `${binDir}:${process.env.PATH}` },
      encoding: "utf8",
    });
    assert.equal(okRes.status, 0, okRes.stderr);
    const copied = fs.readFileSync(path.join(outOk, "App/SafariWebExtensionHandler.swift"), "utf8");
    const template = fs.readFileSync(
      path.join(BROWSER_DIR, "safari/Shared/SafariWebExtensionHandler.swift"),
      "utf8"
    );
    assert.equal(copied, template);
  });
});
