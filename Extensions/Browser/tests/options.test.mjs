import test from "node:test";
import assert from "node:assert/strict";
import { DEFAULT_SETTINGS } from "../extension/src/storage.js";

class FakeElement {
  constructor(tagName, attrs = {}) {
    this.tagName = tagName.toUpperCase();
    this.id = attrs.id || "";
    this.value = attrs.value || "";
    this.checked = Boolean(attrs.checked);
    this.hidden = false;
    this.className = "";
    this.textContent = "";
    this.children = [];
    this.listeners = new Map();
  }

  addEventListener(type, fn) {
    const list = this.listeners.get(type) || [];
    list.push(fn);
    this.listeners.set(type, list);
  }

  async click() {
    for (const fn of this.listeners.get("click") || []) {
      await fn();
    }
  }

  appendChild(child) {
    this.children.push(child);
    return child;
  }

  replaceChildren(...nodes) {
    this.children = [...nodes];
  }
}

function makeFakeDocument(initialMode = "local") {
  const byId = new Map();
  const ids = [
    "localSection",
    "remoteSection",
    "localUseNativeHost",
    "localTorrentFallback",
    "grantNativeBtn",
    "grantDownloadsBtn",
    "testNativeBtn",
    "nativeStatus",
    "remoteUrl",
    "remoteUsername",
    "remotePassword",
    "rememberPassword",
    "requirePtSafeMode",
    "testRemoteBtn",
    "clearPasswordBtn",
    "remoteStatus",
    "defaultDownloadDir",
    "defaultLabels",
    "defaultPaused",
    "presetsList",
    "newPresetLabel",
    "newPresetPath",
    "addPresetBtn",
    "interceptLeftClick",
    "showDuplicateBadges",
    "approvedSitesList",
    "saveStatus",
    "saveBtn",
  ];
  for (const id of ids) {
    byId.set(id, new FakeElement("div", { id }));
  }

  const modeRadios = [
    new FakeElement("input", { value: "local", checked: initialMode === "local" }),
    new FakeElement("input", { value: "remote", checked: initialMode === "remote" }),
  ];

  return {
    byId,
    modeRadios,
    getElementById: (id) => byId.get(id) || null,
    querySelectorAll: (selector) => (selector === 'input[name="mode"]' ? modeRadios : []),
    createElement: (tagName) => new FakeElement(tagName),
  };
}

function makeBrowserMock(initialSettings, initialSession = {}) {
  const local = { pureptSettings: structuredClone(initialSettings) };
  const session = structuredClone(initialSession);
  const storageListeners = [];
  const sentMessages = [];

  const browser = {
    runtime: {
      sendMessage: async (payload) => {
        sentMessages.push(payload);
        return { ok: true };
      },
    },
    permissions: {
      request: async () => true,
    },
    storage: {
      local: {
        get: async (key) => ({ [key]: structuredClone(local[key]) }),
        set: async (obj) => {
          for (const [k, v] of Object.entries(obj)) {
            local[k] = structuredClone(v);
          }
        },
        remove: async (key) => {
          delete local[key];
        },
      },
      session: {
        get: async (key) => ({ [key]: structuredClone(session[key]) }),
        set: async (obj) => {
          for (const [k, v] of Object.entries(obj)) {
            session[k] = structuredClone(v);
          }
        },
        remove: async (key) => {
          delete session[key];
        },
      },
      onChanged: {
        addListener: (fn) => storageListeners.push(fn),
      },
    },
  };

  const emitLocalSettingsChange = (nextSettings) => {
    local.pureptSettings = structuredClone(nextSettings);
    for (const fn of storageListeners) {
      fn({ pureptSettings: { newValue: structuredClone(nextSettings) } }, "local");
    }
  };

  return { browser, local, session, sentMessages, emitLocalSettingsChange };
}

async function flushMicrotasks() {
  for (let i = 0; i < 8; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

let caseCounter = 0;

async function loadOptionsPage(initialSettings, initialSession = {}) {
  caseCounter += 1;
  const doc = makeFakeDocument(initialSettings.mode);
  const mock = makeBrowserMock(initialSettings, initialSession);
  const prevDocument = globalThis.document;
  const prevBrowser = globalThis.browser;
  const prevChrome = globalThis.chrome;

  globalThis.document = doc;
  globalThis.browser = mock.browser;
  delete globalThis.chrome;

  const cleanup = () => {
    globalThis.document = prevDocument;
    globalThis.browser = prevBrowser;
    if (prevChrome !== undefined) {
      globalThis.chrome = prevChrome;
    } else {
      delete globalThis.chrome;
    }
  };

  try {
    await import(`../extension/options/options.js?case=${caseCounter}`);
    await flushMicrotasks();
    return { doc, cleanup, ...mock };
  } catch (err) {
    cleanup();
    throw err;
  }
}

function approvedSiteLabels(doc) {
  const container = doc.byId.get("approvedSitesList");
  return container.children
    .map((row) => (row.children[0] ? row.children[0].textContent : row.textContent))
    .filter(Boolean);
}

test("Options syncs approvedOrigins via storage.onChanged and preserves popup updates on Save", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    approvedOrigins: ["https://one.example.org"],
  };
  const { doc, local, emitLocalSettingsChange, cleanup } = await loadOptionsPage(initialSettings);
  try {
    assert.deepEqual(approvedSiteLabels(doc), ["https://one.example.org"]);

    // Popup approves a second site while Options is open
    emitLocalSettingsChange({
      ...initialSettings,
      approvedOrigins: ["https://one.example.org", "https://two.example.org"],
    });
    assert.deepEqual(approvedSiteLabels(doc), [
      "https://one.example.org",
      "https://two.example.org",
    ]);

    // Simulate another popup write occurring without a listener event before Save
    local.pureptSettings = {
      ...local.pureptSettings,
      approvedOrigins: ["https://three.example.org"],
    };
    doc.byId.get("interceptLeftClick").checked = true;
    await doc.byId.get("saveBtn").click();
    await flushMicrotasks();

    assert.deepEqual(local.pureptSettings.approvedOrigins, ["https://three.example.org"]);
    assert.equal(local.pureptSettings.interceptLeftClick, true);
    assert.deepEqual(approvedSiteLabels(doc), ["https://three.example.org"]);
  } finally {
    cleanup();
  }
});

test("Options migrates existing storage.session password when enabling rememberPassword", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    mode: "remote",
    remote: {
      url: "https://rpc.example.org:9091/transmission/rpc",
      username: "admin",
      rememberPassword: false,
      requirePtSafeMode: true,
    },
  };
  const { doc, local, session, cleanup } = await loadOptionsPage(initialSettings, {
    pureptRemotePassword: "session-only-password",
  });
  try {
    // Enable rememberPassword without retyping into blank password input
    doc.byId.get("remotePassword").value = "";
    doc.byId.get("rememberPassword").checked = true;
    await doc.byId.get("saveBtn").click();
    await flushMicrotasks();

    assert.equal(local.pureptSettings.remote.rememberPassword, true);
    assert.equal(local.pureptRemotePassword, "session-only-password");
    assert.equal(session.pureptRemotePassword, "session-only-password");
  } finally {
    cleanup();
  }
});

test("Options does not migrate old session password when changing remote origin", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    mode: "remote",
    remote: {
      url: "https://old.example.org:9091/transmission/rpc",
      username: "admin",
      rememberPassword: false,
      requirePtSafeMode: true,
    },
  };
  const { doc, local, session, cleanup } = await loadOptionsPage(initialSettings, {
    pureptRemotePassword: "old-origin-password",
  });
  try {
    doc.byId.get("remoteUrl").value = "https://new.example.org:9091/transmission/rpc";
    doc.byId.get("remotePassword").value = "";
    doc.byId.get("rememberPassword").checked = true;
    await doc.byId.get("saveBtn").click();
    await flushMicrotasks();

    assert.equal(local.pureptSettings.remote.url, "https://new.example.org:9091/transmission/rpc");
    assert.equal(local.pureptRemotePassword, undefined);
    assert.equal(session.pureptRemotePassword, undefined);
  } finally {
    cleanup();
  }
});

test("Options does not migrate origin-less or malformed-origin session password to new remote URL", async () => {
  for (const prevUrl of ["", "not-a-valid-url"]) {
    const initialSettings = {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      remote: {
        url: prevUrl,
        username: "admin",
        rememberPassword: false,
        requirePtSafeMode: true,
      },
    };
    const { doc, local, session, cleanup } = await loadOptionsPage(initialSettings, {
      pureptRemotePassword: "stale-originless-password",
    });
    try {
      doc.byId.get("remoteUrl").value = "https://new.example.org:9091/transmission/rpc";
      doc.byId.get("remotePassword").value = "";
      doc.byId.get("rememberPassword").checked = true;
      await doc.byId.get("saveBtn").click();
      await flushMicrotasks();

      assert.equal(
        local.pureptSettings.remote.url,
        "https://new.example.org:9091/transmission/rpc"
      );
      assert.equal(local.pureptRemotePassword, undefined);
      assert.equal(session.pureptRemotePassword, undefined);
    } finally {
      cleanup();
    }
  }
});

test("Options rejects saving a remote password without a remote URL", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    mode: "remote",
    remote: {
      url: "",
      username: "admin",
      rememberPassword: true,
      requirePtSafeMode: true,
    },
  };
  const { doc, local, session, cleanup } = await loadOptionsPage(initialSettings);
  try {
    doc.byId.get("remoteUrl").value = "";
    doc.byId.get("remotePassword").value = "should-not-persist";
    doc.byId.get("rememberPassword").checked = true;
    await doc.byId.get("saveBtn").click();
    await flushMicrotasks();

    assert.equal(local.pureptRemotePassword, undefined);
    assert.equal(session.pureptRemotePassword, undefined);
    assert.match(doc.byId.get("saveStatus").textContent, /Remote server URL is required/);
  } finally {
    cleanup();
  }
});

test("Options Save does not revert Approved Sites updated concurrently by storage.onChanged", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    approvedOrigins: ["https://one.example.org"],
  };
  const { doc, browser, emitLocalSettingsChange, cleanup } = await loadOptionsPage(initialSettings);
  try {
    const origSet = browser.storage.local.set;
    browser.storage.local.set = async (obj) => {
      await origSet(obj);
      if (obj.pureptSettings) {
        emitLocalSettingsChange({
          ...obj.pureptSettings,
          approvedOrigins: ["https://one.example.org", "https://concurrent.example.org"],
        });
      }
    };

    await doc.byId.get("saveBtn").click();
    await flushMicrotasks();

    assert.deepEqual(approvedSiteLabels(doc), [
      "https://one.example.org",
      "https://concurrent.example.org",
    ]);
  } finally {
    cleanup();
  }
});

test("Options manages presets, permissions, native/remote tests, clear password, and site revoke", async () => {
  const initialSettings = {
    ...DEFAULT_SETTINGS,
    mode: "local",
    approvedOrigins: ["https://keep.example.org", "https://drop.example.org"],
    downloadDirPresets: [{ id: "preset-1", label: "Movies", path: "/data/movies" }],
  };
  const { doc, browser, sentMessages, session, cleanup } = await loadOptionsPage(initialSettings, {
    pureptRemotePassword: "saved-pw",
  });
  try {
    // Initially in local mode
    assert.equal(doc.byId.get("localSection").hidden, false);
    assert.equal(doc.byId.get("remoteSection").hidden, true);

    // Preset validation rejects missing fields and invalid path
    doc.byId.get("newPresetLabel").value = "";
    doc.byId.get("newPresetPath").value = "";
    await doc.byId.get("addPresetBtn").click();
    assert.match(doc.byId.get("saveStatus").textContent, /required/);

    doc.byId.get("newPresetLabel").value = "Bad";
    doc.byId.get("newPresetPath").value = "relative/path";
    await doc.byId.get("addPresetBtn").click();
    assert.equal(doc.byId.get("saveStatus").className, "inline-status err");

    // Adding valid preset renders it and clears inputs
    doc.byId.get("newPresetLabel").value = "TV";
    doc.byId.get("newPresetPath").value = "/data/tv";
    await doc.byId.get("addPresetBtn").click();
    assert.equal(doc.byId.get("presetsList").children.length, 2);
    assert.equal(doc.byId.get("newPresetLabel").value, "");

    // Removing the first preset leaves 1 preset
    await doc.byId.get("presetsList").children[0].children[1].click();
    assert.equal(doc.byId.get("presetsList").children.length, 1);

    // Revoking an approved site calls set_site_approval and removes row
    await doc.byId.get("approvedSitesList").children[1].children[1].click();
    await flushMicrotasks();
    assert.ok(
      sentMessages.some(
        (m) =>
          m.type === "set_site_approval" &&
          m.origin === "https://drop.example.org" &&
          m.approved === false
      )
    );
    assert.deepEqual(approvedSiteLabels(doc), ["https://keep.example.org"]);

    // Permission buttons report grant & deny
    let grantFlag = true;
    browser.permissions.request = async () => grantFlag;
    await doc.byId.get("grantNativeBtn").click();
    assert.equal(doc.byId.get("nativeStatus").className, "inline-status ok");
    grantFlag = false;
    await doc.byId.get("grantDownloadsBtn").click();
    assert.equal(doc.byId.get("nativeStatus").className, "inline-status err");

    // Native host test reports success & redacted failure
    browser.runtime.sendMessage = async (payload) => {
      sentMessages.push(payload);
      if (payload.type === "test_native_host") {
        return { ok: true, data: { protocolVersion: 2, appInstalled: true } };
      }
      if (payload.type === "test_remote_rpc") {
        return { ok: true, info: { version: "4.0.6", ptSafe: { isPtSafe: false } } };
      }
      return { ok: true };
    };
    await doc.byId.get("testNativeBtn").click();
    assert.match(doc.byId.get("nativeStatus").textContent, /protocol v2/);

    browser.runtime.sendMessage = async (payload) => {
      if (payload.type === "test_native_host") {
        return { ok: false, message: "Broken passkey=natfail9" };
      }
      if (payload.type === "test_remote_rpc") {
        return { ok: true, info: { version: "4.0.6", ptSafe: { isPtSafe: false } } };
      }
      return { ok: true };
    };
    await doc.byId.get("testNativeBtn").click();
    assert.equal(doc.byId.get("nativeStatus").className, "inline-status err");
    assert.ok(!doc.byId.get("nativeStatus").textContent.includes("natfail9"));

    // Remote test checks host permission denial & unsafe PT Safe warning
    doc.byId.get("remoteUrl").value = "https://rpc.example.org:9091/transmission/rpc";
    grantFlag = false;
    await doc.byId.get("testRemoteBtn").click();
    assert.match(doc.byId.get("remoteStatus").textContent, /denied/);

    grantFlag = true;
    await doc.byId.get("testRemoteBtn").click();
    assert.match(doc.byId.get("remoteStatus").textContent, /WARNING: DHT\/PEX\/LPD enabled/);

    // Clear password empties input and session storage
    doc.byId.get("remotePassword").value = "typed-secret";
    await doc.byId.get("clearPasswordBtn").click();
    assert.equal(doc.byId.get("remotePassword").value, "");
    assert.equal(session.pureptRemotePassword, undefined);

    // Switching mode radio updates section visibility
    doc.modeRadios[0].checked = false;
    doc.modeRadios[1].checked = true;
    for (const fn of doc.modeRadios[1].listeners.get("change") || []) {
      fn();
    }
    assert.equal(doc.byId.get("localSection").hidden, true);
    assert.equal(doc.byId.get("remoteSection").hidden, false);
  } finally {
    cleanup();
  }
});
