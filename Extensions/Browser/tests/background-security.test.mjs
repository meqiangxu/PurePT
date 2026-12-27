import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  CONTENT_SCRIPT_FILES,
  handleMessage,
  isExtensionPageSender,
  syncRegisteredContentScripts,
} from "../extension/src/background.js";
import { DEFAULT_SETTINGS, saveRemotePassword, saveSettings } from "../extension/src/storage.js";

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const EXT_DIR = path.resolve(TEST_DIR, "../extension");

function makeMockApi() {
  const local = {};
  const session = {};
  return {
    runtime: {
      id: "ext-id-123",
      getURL: (p = "") => `chrome-extension://ext-id-123/${p}`,
    },
    tabs: {
      create: async () => ({ id: 1 }),
    },
    storage: {
      local: {
        get: async (k) => ({ [k]: local[k] }),
        set: async (obj) => Object.assign(local, obj),
        remove: async (k) => {
          delete local[k];
        },
      },
      session: {
        get: async (k) => ({ [k]: session[k] }),
        set: async (obj) => Object.assign(session, obj),
        remove: async (k) => {
          delete session[k];
        },
      },
    },
  };
}

test("test_remote_rpc never reuses stored password for a different origin", async () => {
  const api = makeMockApi();
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      remote: { url: "https://saved.example.com:9091/transmission/rpc", username: "alice" },
    },
    api
  );
  await saveRemotePassword("super-secret-pw", true, api);

  const seenHeaders = [];
  const mockFetch = async (_url, opts) => {
    seenHeaders.push(opts.headers);
    return {
      status: 200,
      ok: true,
      json: async () => ({
        result: "success",
        arguments: {
          version: "4.0.5",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        },
      }),
    };
  };

  const extSender = { id: "ext-id-123", url: "chrome-extension://ext-id-123/options/options.html" };

  // Different origin -> must NOT receive stored password or saved username
  const diffRes = await handleMessage(
    { type: "test_remote_rpc", url: "https://other.example.com:9091/transmission/rpc" },
    extSender,
    api,
    { fetchImpl: mockFetch }
  );
  assert.equal(diffRes.ok, true);
  assert.equal(seenHeaders[0].Authorization, undefined);

  // Same origin -> uses stored password
  const sameRes = await handleMessage(
    { type: "test_remote_rpc", url: "https://saved.example.com:9091/transmission/rpc" },
    extSender,
    api,
    { fetchImpl: mockFetch }
  );
  assert.equal(sameRes.ok, true);
  assert.match(seenHeaders[1].Authorization, /^Basic /);
});

test("handleMessage rejects privileged actions from content-script senders", async () => {
  const api = makeMockApi();
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: false,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: true,
    },
    api
  );

  const contentSender = {
    id: "ext-id-123",
    tab: { id: 99 },
    url: "https://tracker.example.org/browse.php",
  };
  const extSender = {
    id: "ext-id-123",
    url: "chrome-extension://ext-id-123/popup/popup.html",
  };

  assert.equal(isExtensionPageSender(contentSender, api), false);
  assert.equal(isExtensionPageSender(extSender, api), true);

  for (const privilegedType of [
    "test_remote_rpc",
    "set_site_approval",
    "sync_settings",
    "open_purept_action",
    "test_native_host",
  ]) {
    const res = await handleMessage({ type: privilegedType }, contentSender, api);
    assert.equal(res.ok, false);
    assert.equal(res.errorCode, "unauthorized_sender");
  }

  // Content script handoff_link is allowed, but privileged overrides (modeOverride/downloadDir) are stripped
  const openedUrls = [];
  api.tabs.create = async (opts) => {
    openedUrls.push(opts.url);
    return { id: 1 };
  };
  const handoffRes = await handleMessage(
    {
      type: "handoff_link",
      linkUrl: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
      modeOverride: "remote",
      downloadDir: "/etc/evil",
      paused: true,
    },
    contentSender,
    api,
    { nativeAllowed: false }
  );
  assert.equal(handoffRes.ok, true);
  assert.equal(handoffRes.method, "url_scheme");
  assert.equal(openedUrls[0].includes("evil"), false);
});

test("Options page tab sender with sender.tab is accepted for privileged actions", async () => {
  const api = makeMockApi();
  await saveSettings({ ...DEFAULT_SETTINGS, mode: "local", localUseNativeHost: false }, api);

  const optionsSenderWithTabUrl = {
    id: "ext-id-123",
    url: "chrome-extension://ext-id-123/options/options.html",
    frameId: 0,
    tab: { id: 42, url: "chrome-extension://ext-id-123/options/options.html" },
  };
  const optionsSenderOmittedTabUrl = {
    id: "ext-id-123",
    url: "chrome-extension://ext-id-123/options/options.html",
    frameId: 0,
    tab: { id: 43 },
  };

  assert.equal(isExtensionPageSender(optionsSenderWithTabUrl, api), true);
  assert.equal(isExtensionPageSender(optionsSenderOmittedTabUrl, api), true);

  for (const actionType of ["test_native_host", "set_site_approval", "sync_settings"]) {
    const payload =
      actionType === "set_site_approval"
        ? { type: actionType, origin: "https://tracker.example.org", approved: true }
        : { type: actionType };
    const res1 = await handleMessage(payload, optionsSenderWithTabUrl, api);
    assert.notEqual(res1.errorCode, "unauthorized_sender");
    const res2 = await handleMessage(payload, optionsSenderOmittedTabUrl, api);
    assert.notEqual(res2.errorCode, "unauthorized_sender");
  }

  const remoteRes = await handleMessage(
    { type: "test_remote_rpc", url: "https://remote.example.com/rpc" },
    optionsSenderWithTabUrl,
    api,
    {
      fetchImpl: async () => ({
        status: 200,
        ok: true,
        json: async () => ({
          result: "success",
          arguments: {
            version: "4.0.5",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
          },
        }),
      }),
    }
  );
  assert.equal(remoteRes.ok, true);

  // Reject subframe and mismatched tab.url
  const subframeSender = {
    id: "ext-id-123",
    url: "chrome-extension://ext-id-123/options/options.html",
    frameId: 2,
    tab: { id: 44 },
  };
  const mismatchedTabUrlSender = {
    id: "ext-id-123",
    url: "chrome-extension://ext-id-123/options/options.html",
    frameId: 0,
    tab: { id: 45, url: "https://evil.example.com/" },
  };
  assert.equal(isExtensionPageSender(subframeSender, api), false);
  assert.equal(isExtensionPageSender(mismatchedTabUrlSender, api), false);
  const subRes = await handleMessage({ type: "sync_settings" }, subframeSender, api);
  assert.equal(subRes.errorCode, "unauthorized_sender");
  const misRes = await handleMessage({ type: "sync_settings" }, mismatchedTabUrlSender, api);
  assert.equal(misRes.errorCode, "unauthorized_sender");
});

test("syncRegisteredContentScripts serializes concurrent calls without overlapping", async () => {
  const api = makeMockApi();
  const events = [];
  api.permissions = {
    contains: async () => true,
  };
  const registered = [];
  api.scripting = {
    unregisterContentScripts: async () => {
      events.push("unregister:start");
      await new Promise((r) => setTimeout(r, 15));
      events.push("unregister:end");
    },
    registerContentScripts: async (scripts) => {
      events.push("register:start");
      registered.push(scripts);
      await new Promise((r) => setTimeout(r, 10));
      events.push("register:end");
    },
  };

  const settings = {
    ...DEFAULT_SETTINGS,
    interceptLeftClick: true,
    approvedOrigins: ["https://tracker.example.org"],
  };
  await Promise.all([
    syncRegisteredContentScripts(settings, api),
    syncRegisteredContentScripts(settings, api),
  ]);

  assert.deepEqual(events, [
    "unregister:start",
    "unregister:end",
    "register:start",
    "register:end",
    "unregister:start",
    "unregister:end",
    "register:start",
    "register:end",
  ]);
  assert.deepEqual(CONTENT_SCRIPT_FILES, ["src/link-detector-core.js", "src/content.js"]);
  assert.deepEqual(registered[0][0].js, ["src/link-detector-core.js", "src/content.js"]);
  for (const relPath of CONTENT_SCRIPT_FILES) {
    assert.equal(fs.existsSync(path.join(EXT_DIR, relPath)), true, `${relPath} must exist`);
  }
});

test("handleMessage enforces approvedOrigins, host permission, and interceptLeftClick on content scripts", async () => {
  const api = makeMockApi();
  let hostPermGranted = true;
  api.permissions = {
    contains: async () => hostPermGranted,
  };
  api.tabs.create = async () => ({ id: 1 });

  const approvedSender = {
    id: "ext-id-123",
    tab: { id: 10 },
    url: "https://tracker.example.org/browse.php",
    origin: "https://tracker.example.org",
  };
  const magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567";

  // Revoked / unapproved origin -> rejected for both handoff_link and check_duplicates
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: false,
      approvedOrigins: [],
      interceptLeftClick: true,
      showDuplicateBadges: true,
    },
    api
  );
  const unapprovedHandoff = await handleMessage(
    { type: "handoff_link", linkUrl: magnet },
    approvedSender,
    api,
    { nativeAllowed: false }
  );
  assert.equal(unapprovedHandoff.ok, false);
  assert.equal(unapprovedHandoff.errorCode, "unauthorized_sender");

  const unapprovedDup = await handleMessage(
    { type: "check_duplicates", hashes: ["0123456789abcdef0123456789abcdef01234567"] },
    approvedSender,
    api,
    { nativeAllowed: false }
  );
  assert.equal(unapprovedDup.ok, false);
  assert.equal(unapprovedDup.errorCode, "unauthorized_sender");

  // Missing/invalid sender.url or mismatched sender.origin -> rejected
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: false,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: true,
    },
    api
  );
  for (const badSender of [
    { id: "ext-id-123", tab: { id: 11 } },
    { id: "ext-id-123", tab: { id: 12 }, url: "http://tracker.example.org/browse.php" },
    {
      id: "ext-id-123",
      tab: { id: 13 },
      url: "https://tracker.example.org/browse.php",
      origin: "null",
    },
  ]) {
    const res = await handleMessage({ type: "handoff_link", linkUrl: magnet }, badSender, api, {
      nativeAllowed: false,
    });
    assert.equal(res.ok, false);
    assert.equal(res.errorCode, "unauthorized_sender");
  }

  // Host permission revoked -> rejected even if origin remains in approvedOrigins
  hostPermGranted = false;
  const noPermRes = await handleMessage(
    { type: "handoff_link", linkUrl: magnet },
    approvedSender,
    api,
    { nativeAllowed: false }
  );
  assert.equal(noPermRes.ok, false);
  assert.equal(noPermRes.errorCode, "unauthorized_sender");
  hostPermGranted = true;

  // interceptLeftClick disabled -> rejected for content script handoff_link
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: false,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: false,
    },
    api
  );
  const disabledRes = await handleMessage(
    { type: "handoff_link", linkUrl: magnet },
    approvedSender,
    api,
    { nativeAllowed: false }
  );
  assert.equal(disabledRes.ok, false);
  assert.equal(disabledRes.errorCode, "left_click_disabled");
});
