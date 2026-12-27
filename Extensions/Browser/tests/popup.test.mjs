import test from "node:test";
import assert from "node:assert/strict";
import { DEFAULT_SETTINGS } from "../extension/src/storage.js";

class FakeElement {
  constructor(tagName, attrs = {}) {
    this.tagName = tagName.toUpperCase();
    this.id = attrs.id || "";
    this.value = attrs.value || "";
    this.checked = Boolean(attrs.checked);
    this.disabled = false;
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
}

function makeFakePopupDocument() {
  const byId = new Map();
  const ids = [
    "modeBadge",
    "openOptionsBtn",
    "siteOrigin",
    "toggleSiteBtn",
    "quickUrl",
    "presetSelect",
    "labelsInput",
    "pausedCheck",
    "sendBtn",
    "openAppBtn",
    "createTorrentBtn",
    "statusBar",
  ];
  for (const id of ids) {
    byId.set(id, new FakeElement("div", { id }));
  }
  return {
    byId,
    getElementById: (id) => byId.get(id) || null,
    createElement: (tagName) => new FakeElement(tagName),
  };
}

async function flushMicrotasks() {
  for (let i = 0; i < 8; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

let caseCounter = 0;

async function loadPopupPage({
  settings = DEFAULT_SETTINGS,
  lastStatus = null,
  activeUrl = "https://tracker.example.org/browse.php",
  permissionResult = true,
  sendMessageImpl = async () => ({ ok: true }),
} = {}) {
  caseCounter += 1;
  const doc = makeFakePopupDocument();
  const sentMessages = [];
  let openedOptions = 0;
  const permRequests = [];

  const browser = {
    runtime: {
      sendMessage: async (payload) => {
        sentMessages.push(payload);
        return sendMessageImpl(payload);
      },
      openOptionsPage: () => {
        openedOptions += 1;
      },
    },
    tabs: {
      query: async () => (activeUrl ? [{ url: activeUrl }] : []),
    },
    permissions: {
      request: async (req) => {
        permRequests.push(req);
        return permissionResult;
      },
    },
    storage: {
      local: {
        get: async (key) => {
          if (key === "pureptSettings") {
            return { pureptSettings: structuredClone(settings) };
          }
          return {};
        },
      },
      session: {
        get: async (key) => {
          if (key === "pureptLastStatus") {
            return { pureptLastStatus: lastStatus ? structuredClone(lastStatus) : undefined };
          }
          return {};
        },
      },
    },
  };

  const prevDocument = globalThis.document;
  const prevBrowser = globalThis.browser;
  const prevChrome = globalThis.chrome;

  globalThis.document = doc;
  globalThis.browser = browser;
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
    await import(`../extension/popup/popup.js?case=${caseCounter}`);
    await flushMicrotasks();
    return {
      doc,
      sentMessages,
      permRequests,
      getOpenedOptions: () => openedOptions,
      cleanup,
    };
  } catch (err) {
    cleanup();
    throw err;
  }
}

test("Popup init renders mode, presets, defaults, redacted lastStatus, and active site state", async () => {
  const { doc, sentMessages, cleanup } = await loadPopupPage({
    settings: {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      defaultPaused: true,
      defaultLabels: ["Movies", "4K"],
      downloadDirPresets: [{ id: "p1", label: "Movies", path: "/data/movies" }],
    },
    lastStatus: {
      ok: false,
      summary: "Failed https://tracker.example.org/announce?passkey=secret999",
    },
    activeUrl: "https://tracker.example.org/torrents",
    sendMessageImpl: async (payload) => {
      if (payload.type === "get_site_state") {
        return { ok: true, approved: true };
      }
      return { ok: true };
    },
  });
  try {
    assert.equal(doc.byId.get("modeBadge").textContent, "Mode 2: Remote Transmission RPC");
    assert.equal(doc.byId.get("pausedCheck").checked, true);
    assert.equal(doc.byId.get("labelsInput").value, "Movies, 4K");
    assert.equal(doc.byId.get("presetSelect").children.length, 1);
    assert.equal(doc.byId.get("presetSelect").children[0].value, "/data/movies");
    assert.equal(doc.byId.get("statusBar").hidden, false);
    assert.equal(doc.byId.get("statusBar").className, "status-bar err");
    assert.ok(!doc.byId.get("statusBar").textContent.includes("secret999"));
    assert.ok(doc.byId.get("statusBar").textContent.includes("REDACTED"));
    assert.equal(doc.byId.get("siteOrigin").textContent, "https://tracker.example.org");
    assert.equal(doc.byId.get("toggleSiteBtn").disabled, false);
    assert.equal(doc.byId.get("toggleSiteBtn").textContent, "Disable on Site");
    assert.deepEqual(sentMessages[0], {
      type: "get_site_state",
      origin: "https://tracker.example.org",
    });
  } finally {
    cleanup();
  }
});

test("Popup disables site toggle on unsupported page origins", async () => {
  const { doc, cleanup } = await loadPopupPage({
    activeUrl: "http://tracker.example.org/insecure",
  });
  try {
    assert.equal(doc.byId.get("modeBadge").textContent, "Mode 1: Local PurePT");
    assert.equal(doc.byId.get("siteOrigin").textContent, "Not an HTTPS/loopback page");
    assert.equal(doc.byId.get("toggleSiteBtn").disabled, true);
  } finally {
    cleanup();
  }
});

test("Popup toggleSiteBtn handles permission denial, approval, and revocation errors", async () => {
  const denied = await loadPopupPage({
    permissionResult: false,
    sendMessageImpl: async (payload) =>
      payload.type === "get_site_state" ? { ok: true, approved: false } : { ok: true },
  });
  try {
    await denied.doc.byId.get("toggleSiteBtn").click();
    assert.equal(denied.permRequests.length, 1);
    assert.match(denied.doc.byId.get("statusBar").textContent, /not granted/);
    assert.equal(
      denied.sentMessages.some((m) => m.type === "set_site_approval"),
      false
    );
  } finally {
    denied.cleanup();
  }

  let failApproval = false;
  const flow = await loadPopupPage({
    permissionResult: true,
    sendMessageImpl: async (payload) => {
      if (payload.type === "get_site_state") {
        return { ok: true, approved: false };
      }
      if (payload.type === "set_site_approval") {
        if (failApproval) {
          return { ok: false, message: "Denied sid=leak123" };
        }
        return { ok: true, approved: payload.approved };
      }
      return { ok: true };
    },
  });
  try {
    await flow.doc.byId.get("toggleSiteBtn").click();
    assert.equal(flow.doc.byId.get("toggleSiteBtn").textContent, "Disable on Site");
    assert.match(flow.doc.byId.get("statusBar").textContent, /Enabled on https:\/\/tracker/);

    failApproval = true;
    await flow.doc.byId.get("toggleSiteBtn").click();
    assert.equal(flow.doc.byId.get("statusBar").className, "status-bar err");
    assert.ok(!flow.doc.byId.get("statusBar").textContent.includes("leak123"));
  } finally {
    flow.cleanup();
  }
});

test("Popup sendBtn, action buttons, and options button dispatch messages with redaction", async () => {
  let handoffResponse = { ok: true, message: "Queued passkey=okleak1" };
  let actionResponse = { ok: false, message: "Open failed passkey=openleak2" };
  const { doc, sentMessages, getOpenedOptions, cleanup } = await loadPopupPage({
    sendMessageImpl: async (payload) => {
      if (payload.type === "get_site_state") {
        return { ok: true, approved: false };
      }
      if (payload.type === "handoff_link") {
        return handoffResponse;
      }
      if (payload.type === "open_purept_action") {
        return actionResponse;
      }
      return { ok: true };
    },
  });
  try {
    // Empty URL shows validation error without sending
    doc.byId.get("quickUrl").value = "   ";
    await doc.byId.get("sendBtn").click();
    assert.match(doc.byId.get("statusBar").textContent, /Enter a magnet/);
    assert.equal(
      sentMessages.some((m) => m.type === "handoff_link"),
      false
    );

    // Valid handoff sends trimmed labels/dir/paused and clears input
    doc.byId.get("quickUrl").value = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567";
    doc.byId.get("presetSelect").value = "/data/tv";
    doc.byId.get("labelsInput").value = "TV, HD , ";
    doc.byId.get("pausedCheck").checked = true;
    await doc.byId.get("sendBtn").click();

    const handoffMsg = sentMessages.find((m) => m.type === "handoff_link");
    assert.deepEqual(handoffMsg, {
      type: "handoff_link",
      linkUrl: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
      downloadDir: "/data/tv",
      paused: true,
      labels: ["TV", "HD"],
    });
    assert.equal(doc.byId.get("quickUrl").value, "");
    assert.equal(doc.byId.get("sendBtn").disabled, false);
    assert.ok(!doc.byId.get("statusBar").textContent.includes("okleak1"));

    // Failure preserves input and redacts error
    doc.byId.get("quickUrl").value = "https://tracker.example.org/a.torrent";
    handoffResponse = { ok: false, message: "Bad URL passkey=sendfail3" };
    await doc.byId.get("sendBtn").click();
    assert.equal(doc.byId.get("quickUrl").value, "https://tracker.example.org/a.torrent");
    assert.equal(doc.byId.get("statusBar").className, "status-bar err");
    assert.ok(!doc.byId.get("statusBar").textContent.includes("sendfail3"));

    // Open app & create torrent buttons surface redacted errors
    await doc.byId.get("openAppBtn").click();
    assert.ok(!doc.byId.get("statusBar").textContent.includes("openleak2"));
    actionResponse = { ok: false, message: "Create failed sid=crleak4" };
    await doc.byId.get("createTorrentBtn").click();
    assert.ok(!doc.byId.get("statusBar").textContent.includes("crleak4"));

    await doc.byId.get("openOptionsBtn").click();
    assert.equal(getOpenedOptions(), 1);
  } finally {
    cleanup();
  }
});
