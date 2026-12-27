import test from "node:test";
import assert from "node:assert/strict";
import { handleMessage, rebuildContextMenus } from "../extension/src/background.js";
import { DEFAULT_SETTINGS, saveSettings } from "../extension/src/storage.js";

function makeMockApi() {
  const local = {};
  const session = {};
  const createdMenus = [];
  const removedPermissions = [];
  const createdTabs = [];
  const events = [];

  const api = {
    runtime: {
      id: "ext-bg-test",
      getURL: (p = "") => `chrome-extension://ext-bg-test/${p}`,
      sendNativeMessage: async (_host, payload) => {
        if (payload.action === "ping") {
          return { ok: true, protocolVersion: 1, appInstalled: true };
        }
        return { ok: true };
      },
    },
    contextMenus: {
      removeAll: (cb) => {
        events.push("removeAll");
        createdMenus.length = 0;
        cb?.();
      },
      create: (item, cb) => {
        events.push(`create:${item.id}`);
        createdMenus.push(item);
        cb?.();
      },
    },
    permissions: {
      contains: async () => true,
      remove: async (req) => {
        removedPermissions.push(req);
        return true;
      },
    },
    scripting: {
      unregisterContentScripts: async () => {},
      registerContentScripts: async () => {},
    },
    tabs: {
      create: async (opts) => {
        createdTabs.push(opts);
        return { id: 99 };
      },
      remove: async () => {},
    },
    storage: {
      local: {
        get: async (k) => ({ [k]: structuredClone(local[k]) }),
        set: async (obj) => {
          for (const [k, v] of Object.entries(obj)) {
            local[k] = structuredClone(v);
          }
        },
        remove: async (k) => {
          delete local[k];
        },
      },
      session: {
        get: async (k) => ({ [k]: structuredClone(session[k]) }),
        set: async (obj) => {
          for (const [k, v] of Object.entries(obj)) {
            session[k] = structuredClone(v);
          }
        },
        remove: async (k) => {
          delete session[k];
        },
      },
    },
  };

  return { api, local, createdMenus, removedPermissions, createdTabs, events };
}

const extSender = {
  id: "ext-bg-test",
  url: "chrome-extension://ext-bg-test/popup/popup.html",
};

test("rebuildContextMenus creates single item without presets and submenu with presets", async () => {
  const { api, createdMenus } = makeMockApi();
  await saveSettings({ ...DEFAULT_SETTINGS, downloadDirPresets: [] }, api);
  await rebuildContextMenus(api);
  assert.equal(createdMenus.length, 1);
  assert.equal(createdMenus[0].id, "purept-send");

  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      downloadDirPresets: [
        { id: "movies", label: "Movies", path: "/data/movies" },
        { id: "tv", label: "TV", path: "/data/tv" },
      ],
    },
    api
  );
  await Promise.all([rebuildContextMenus(api), rebuildContextMenus(api)]);
  assert.equal(createdMenus.length, 4);
  assert.deepEqual(
    createdMenus.map((m) => m.id),
    ["purept-send", "purept-send-default", "purept-preset:movies", "purept-preset:tv"]
  );
});

test("handleMessage covers open_purept_action, test_native_host, site approval, and unknown type", async () => {
  const { api, local, removedPermissions, createdTabs } = makeMockApi();
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: true,
      approvedOrigins: ["https://approved.example.org"],
    },
    api
  );

  // open_purept_action succeeds via native host first
  const nativeOpen = await handleMessage({ type: "open_purept_action", action: "open" }, extSender, api);
  assert.deepEqual(nativeOpen, { ok: true });
  assert.equal(createdTabs.length, 0);

  // open_purept_action falls back to tabs.create when native host fails
  api.runtime.sendNativeMessage = async () => {
    throw new Error("Host unavailable");
  };
  const fallbackOpen = await handleMessage(
    { type: "open_purept_action", action: "create" },
    extSender,
    api
  );
  assert.deepEqual(fallbackOpen, { ok: true });
  assert.equal(createdTabs.length, 1);
  assert.equal(createdTabs[0].url, "purept://create");

  // test_native_host surfaces redacted failure
  api.runtime.sendNativeMessage = async () => {
    throw new Error("Native error passkey=natleak777");
  };
  const nativeFail = await handleMessage({ type: "test_native_host" }, extSender, api);
  assert.equal(nativeFail.ok, false);
  assert.ok(!nativeFail.message.includes("natleak777"));

  // get_site_state handles unsupported, approved+permitted, and approved-without-permission
  const unsupported = await handleMessage(
    { type: "get_site_state", origin: "http://insecure.example.org" },
    extSender,
    api
  );
  assert.deepEqual(unsupported, { ok: false, supported: false });

  const approvedState = await handleMessage(
    { type: "get_site_state", origin: "https://approved.example.org/page" },
    extSender,
    api
  );
  assert.deepEqual(approvedState, {
    ok: true,
    supported: true,
    origin: "https://approved.example.org",
    approved: true,
  });

  api.permissions.contains = async () => false;
  const revokedPermState = await handleMessage(
    { type: "get_site_state", origin: "https://approved.example.org" },
    extSender,
    api
  );
  assert.equal(revokedPermState.approved, false);

  // set_site_approval rejects insecure origins, approves valid, and revokes permission on disable
  const invalidApprove = await handleMessage(
    { type: "set_site_approval", origin: "http://insecure.example.org", approved: true },
    extSender,
    api
  );
  assert.equal(invalidApprove.ok, false);

  const approveOk = await handleMessage(
    { type: "set_site_approval", origin: "https://second.example.org", approved: true },
    extSender,
    api
  );
  assert.deepEqual(approveOk, { ok: true, approved: true });
  assert.ok(local.pureptSettings.approvedOrigins.includes("https://second.example.org"));

  const revokeOk = await handleMessage(
    { type: "set_site_approval", origin: "https://second.example.org", approved: false },
    extSender,
    api
  );
  assert.deepEqual(revokeOk, { ok: true, approved: false });
  assert.equal(local.pureptSettings.approvedOrigins.includes("https://second.example.org"), false);
  assert.equal(removedPermissions.length, 1);

  // sync_settings and unknown message type
  const syncRes = await handleMessage({ type: "sync_settings" }, extSender, api);
  assert.deepEqual(syncRes, { ok: true });

  const unknownRes = await handleMessage({ type: "does_not_exist" }, extSender, api);
  assert.equal(unknownRes.ok, false);
  assert.equal(unknownRes.errorCode, "unknown_message");
});
