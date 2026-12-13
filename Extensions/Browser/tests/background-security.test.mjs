import test from "node:test";
import assert from "node:assert/strict";
import { handleMessage, isExtensionPageSender } from "../extension/src/background.js";
import { DEFAULT_SETTINGS, saveRemotePassword, saveSettings } from "../extension/src/storage.js";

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
  await saveSettings({ ...DEFAULT_SETTINGS, mode: "local", localUseNativeHost: false }, api);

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
