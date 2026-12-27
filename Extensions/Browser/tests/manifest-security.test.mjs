import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url));
const BROWSER_DIR = path.resolve(TESTS_DIR, "..");
const EXT_DIR = path.join(BROWSER_DIR, "extension");

const FORBIDDEN_PERMS = new Set(["<all_urls>", "cookies", "webRequest", "history", "tabs"]);

function validateManifest(manifestPath) {
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.content_scripts, undefined);
  assert.equal(manifest.host_permissions, undefined);

  for (const perm of manifest.permissions || []) {
    assert.equal(FORBIDDEN_PERMS.has(perm), false, `Forbidden permission: ${perm}`);
  }
  for (const iconPath of Object.values(manifest.icons || {})) {
    assert.equal(fs.existsSync(path.join(EXT_DIR, iconPath)), true, `Missing icon: ${iconPath}`);
  }
  assert.equal(
    fs.existsSync(path.join(EXT_DIR, manifest.background.service_worker)),
    true,
    "Missing background service_worker"
  );
  assert.equal(
    manifest.content_security_policy?.extension_pages?.includes("'unsafe-eval'"),
    false
  );
}

test("Chrome and Safari MV3 manifests enforce least-privilege permissions and valid paths", () => {
  const chromePath = path.join(EXT_DIR, "manifest.json");
  const safariPath = path.join(BROWSER_DIR, "safari", "manifest.safari.json");
  validateManifest(chromePath);
  validateManifest(safariPath);

  for (const manifestPath of [chromePath, safariPath]) {
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
    const optionalHosts = manifest.optional_host_permissions || [];
    for (const expected of [
      "https://*/*",
      "http://localhost/*",
      "http://127.0.0.1/*",
      "http://[::1]/*",
    ]) {
      assert.equal(
        optionalHosts.includes(expected),
        true,
        `${path.basename(manifestPath)} missing ${expected}`
      );
    }
  }
});

test("Extension JS/HTML files contain zero innerHTML/outerHTML/eval usage", () => {
  const files = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (/\.(js|mjs|html)$/.test(entry.name)) {
        files.push(full);
      }
    }
  }
  walk(EXT_DIR);
  for (const file of files) {
    const content = fs.readFileSync(file, "utf8");
    assert.equal(/\binnerHTML\b/.test(content), false, `innerHTML found in ${file}`);
    assert.equal(/\bouterHTML\b/.test(content), false, `outerHTML found in ${file}`);
    assert.equal(/\binsertAdjacentHTML\b/.test(content), false, `insertAdjacentHTML in ${file}`);
    assert.equal(/\beval\s*\(/.test(content), false, `eval() found in ${file}`);
  }
});
