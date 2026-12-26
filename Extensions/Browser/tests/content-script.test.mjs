import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";
import { syncRegisteredContentScripts } from "../extension/src/background.js";
import { normalizeBtihToHex } from "../extension/src/link-detector.js";
import { DEFAULT_SETTINGS } from "../extension/src/storage.js";

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const EXT_DIR = path.resolve(TEST_DIR, "../extension");

const BASE32_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

function hexToBase32(hex) {
  const bytes = Buffer.from(hex, "hex");
  let bits = 0;
  let value = 0;
  let out = "";
  for (const byte of bytes) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out += BASE32_ALPHABET[(value >> bits) & 0x1f];
    }
  }
  return out;
}

function makeHashHex(index) {
  return index.toString(16).padStart(40, "0");
}

function matchesSimpleSelector(el, selector) {
  const trimmed = selector.trim();
  if (trimmed === '[data-purept-badge="1"]') {
    return el.getAttribute("data-purept-badge") === "1";
  }
  if (trimmed === "a[href]") {
    return el.tagName === "A" && el.hasAttribute("href");
  }
  const prefixMatch = /^a\[href\^="([^"]+)"\]$/.exec(trimmed);
  if (prefixMatch) {
    if (el.tagName !== "A" || !el.hasAttribute("href")) {
      return false;
    }
    return String(el.getAttribute("href")).startsWith(prefixMatch[1]);
  }
  throw new Error(`Unsupported test selector: ${selector}`);
}

class FakeElement {
  constructor(tagName, attrs = {}) {
    this.tagName = tagName.toUpperCase();
    this.attrs = new Map(Object.entries(attrs));
    this.children = [];
    this.style = {};
    this.textContent = "";
    this.id = attrs.id || "";
    this.parentNode = null;
  }

  getAttribute(name) {
    return this.attrs.has(name) ? this.attrs.get(name) : null;
  }

  hasAttribute(name) {
    return this.attrs.has(name);
  }

  setAttribute(name, value) {
    this.attrs.set(name, String(value));
    if (name === "id") {
      this.id = String(value);
    }
  }

  appendChild(child) {
    child.parentNode = this;
    this.children.push(child);
    return child;
  }

  remove() {
    if (!this.parentNode) {
      return;
    }
    this.parentNode.children = this.parentNode.children.filter((c) => c !== this);
    this.parentNode = null;
  }

  attachShadow() {
    const shadowRoot = new FakeElement("shadow-root");
    this.shadowRoot = shadowRoot;
    return shadowRoot;
  }

  querySelectorAll(selector) {
    const parts = selector.split(",").map((s) => s.trim());
    const results = [];
    const visit = (node) => {
      for (const child of node.children) {
        if (parts.some((p) => matchesSimpleSelector(child, p))) {
          results.push(child);
        }
        visit(child);
      }
    };
    visit(this);
    return results;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  closest(selector) {
    let cur = this;
    while (cur) {
      if (cur instanceof FakeElement && matchesSimpleSelector(cur, selector)) {
        return cur;
      }
      cur = cur.parentNode;
    }
    return null;
  }
}

class FakeDocument {
  constructor(anchors = []) {
    this.documentElement = new FakeElement("html");
    this.body = new FakeElement("body");
    this.documentElement.appendChild(this.body);
    this.listeners = new Map();
    for (const anchor of anchors) {
      this.body.appendChild(anchor);
    }
  }

  createElement(tagName) {
    return new FakeElement(tagName);
  }

  getElementById(id) {
    const visit = (node) => {
      if (node.id === id) {
        return node;
      }
      for (const child of node.children) {
        const found = visit(child);
        if (found) {
          return found;
        }
      }
      return null;
    };
    return visit(this.documentElement);
  }

  querySelectorAll(selector) {
    return this.documentElement.querySelectorAll(selector);
  }

  querySelector(selector) {
    return this.documentElement.querySelector(selector);
  }

  addEventListener(type, handler, capture = false) {
    const list = this.listeners.get(type) || [];
    list.push({ handler, capture });
    this.listeners.set(type, list);
  }

  dispatchClick(target, overrides = {}) {
    let defaultPrevented = false;
    const event = {
      type: "click",
      target,
      button: 0,
      metaKey: false,
      ctrlKey: false,
      shiftKey: false,
      altKey: false,
      ...overrides,
      get defaultPrevented() {
        return defaultPrevented;
      },
      preventDefault() {
        defaultPrevented = true;
      },
    };
    const list = this.listeners.get("click") || [];
    for (const entry of list) {
      entry.handler(event);
    }
    return event;
  }
}

async function flushMicrotasks() {
  for (let i = 0; i < 6; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

async function captureRegisteredFiles(settings) {
  let registered = [];
  const api = {
    permissions: { contains: async () => true },
    scripting: {
      unregisterContentScripts: async () => {},
      registerContentScripts: async (scripts) => {
        registered = scripts;
      },
    },
  };
  await syncRegisteredContentScripts(settings, api);
  assert.equal(registered.length, 1);
  return registered[0].js;
}

async function runContentScripts({
  anchors,
  settings,
  origin = "https://tracker.example.org",
  href = "https://tracker.example.org/browse.php",
  onMessage = async () => ({ ok: true, matches: {} }),
}) {
  const registeredFiles = await captureRegisteredFiles({
    ...DEFAULT_SETTINGS,
    interceptLeftClick: true,
    showDuplicateBadges: true,
    approvedOrigins: [origin],
  });

  const document = new FakeDocument(anchors);
  const sentMessages = [];
  const browser = {
    storage: {
      local: {
        get: async (key) => ({ [key]: settings }),
      },
    },
    runtime: {
      sendMessage: async (payload) => {
        const cloned = structuredClone(payload);
        sentMessages.push(cloned);
        return onMessage(cloned);
      },
    },
  };

  const context = {
    browser,
    document,
    window: { location: { origin, href } },
    Element: FakeElement,
    URL,
    URLSearchParams,
    Map,
    Set,
    Symbol,
    Object,
    String,
    Array,
    Promise,
    setTimeout: () => 0,
    clearTimeout: () => {},
  };
  context.globalThis = context;
  vm.createContext(context);

  for (const relPath of registeredFiles) {
    const fullPath = path.join(EXT_DIR, relPath);
    const source = fs.readFileSync(fullPath, "utf8");
    vm.runInContext(source, context, { filename: fullPath });
  }

  await flushMicrotasks();
  return { document, sentMessages, registeredFiles };
}

test("mixed-case magnets, hex/base32, and repeated anchors receive duplicate badges", async () => {
  const hash1 = "0123456789abcdef0123456789abcdef01234567";
  const hash1Base32 = hexToBase32(hash1);
  const hash2Base32 = "AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYU";
  const hash2 = normalizeBtihToHex(hash2Base32);

  const aLower = new FakeElement("a", { href: `magnet:?xt=urn:btih:${hash1}&dn=one` });
  const aUpper = new FakeElement("a", { href: `MAGNET:?xt=urn:btih:${hash1.toUpperCase()}` });
  const aMixedBase32 = new FakeElement("a", {
    href: `  MaGnEt:?xt=urn:btih:${hash1Base32}&dn=mixed  `,
  });
  const aRepeat = new FakeElement("a", { href: `magnet:?xt=urn:btih:${hash1}&dn=repeat` });
  const aSecond = new FakeElement("a", { href: `mAgNeT:?xt=urn:btih:${hash2Base32}` });
  const aNoHash = new FakeElement("a", { href: "magnet:?dn=nohash" });
  const aBadHash = new FakeElement("a", { href: "magnet:?xt=urn:btih:bad" });
  const aJs = new FakeElement("a", { href: "javascript:alert(1)" });
  const aVbs = new FakeElement("a", { href: "vbscript:msgbox(1)" });
  const aTorrent = new FakeElement("a", { href: "/files/demo.torrent" });

  const { sentMessages } = await runContentScripts({
    anchors: [
      aLower,
      aUpper,
      aMixedBase32,
      aRepeat,
      aSecond,
      aNoHash,
      aBadHash,
      aJs,
      aVbs,
      aTorrent,
    ],
    settings: {
      ...DEFAULT_SETTINGS,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: false,
      showDuplicateBadges: true,
    },
    onMessage: async (payload) => {
      if (payload.type === "check_duplicates") {
        return {
          ok: true,
          matches: {
            [hash1]: { percentDone: 1 },
            [hash2]: { percentDone: 0.5 },
          },
        };
      }
      return { ok: true };
    },
  });

  const dupCalls = sentMessages.filter((m) => m.type === "check_duplicates");
  assert.equal(dupCalls.length, 1);
  assert.deepEqual(dupCalls[0].hashes, [hash1, hash2]);

  for (const el of [aLower, aUpper, aMixedBase32, aRepeat, aSecond]) {
    assert.equal(el.querySelectorAll('[data-purept-badge="1"]').length, 1);
  }
  assert.equal(aLower.querySelector('[data-purept-badge="1"]').textContent, " [PurePT: Seeding]");
  assert.equal(aSecond.querySelector('[data-purept-badge="1"]').textContent, " [PurePT: Added]");

  for (const el of [aNoHash, aBadHash, aJs, aVbs, aTorrent]) {
    assert.equal(el.querySelectorAll('[data-purept-badge="1"]').length, 0);
  }
});

test("duplicate check enforces 200 unique-hash limit while grouping repeated anchors", async () => {
  const anchors = [];
  for (let i = 1; i <= 205; i += 1) {
    const hex = makeHashHex(i);
    if (i % 3 === 0) {
      anchors.push(new FakeElement("a", { href: `MaGnEt:?xt=urn:btih:${hexToBase32(hex)}` }));
    } else if (i % 2 === 0) {
      anchors.push(new FakeElement("a", { href: `MAGNET:?xt=urn:btih:${hex.toUpperCase()}` }));
    } else {
      anchors.push(new FakeElement("a", { href: `magnet:?xt=urn:btih:${hex}` }));
    }
  }
  const repeatHash1 = new FakeElement("a", { href: `MaGnEt:?xt=urn:btih:${makeHashHex(1)}` });
  anchors.push(repeatHash1);

  const { sentMessages } = await runContentScripts({
    anchors,
    settings: {
      ...DEFAULT_SETTINGS,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: false,
      showDuplicateBadges: true,
    },
    onMessage: async () => ({
      ok: true,
      matches: {
        [makeHashHex(1)]: { percentDone: 1 },
      },
    }),
  });

  const dupCalls = sentMessages.filter((m) => m.type === "check_duplicates");
  assert.equal(dupCalls.length, 1);
  assert.equal(dupCalls[0].hashes.length, 200);
  assert.equal(dupCalls[0].hashes.includes(makeHashHex(200)), true);
  assert.equal(dupCalls[0].hashes.includes(makeHashHex(201)), false);
  assert.equal(dupCalls[0].hashes.includes(makeHashHex(205)), false);

  assert.equal(anchors[0].querySelectorAll('[data-purept-badge="1"]').length, 1);
  assert.equal(repeatHash1.querySelectorAll('[data-purept-badge="1"]').length, 1);
});

test("unapproved origin triggers neither check_duplicates nor click interception", async () => {
  const hash = makeHashHex(7);
  const aMag = new FakeElement("a", { href: `MaGnEt:?xt=urn:btih:${hash}` });
  const { document, sentMessages } = await runContentScripts({
    anchors: [aMag],
    origin: "https://unapproved.example.org",
    href: "https://unapproved.example.org/list",
    settings: {
      ...DEFAULT_SETTINGS,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: true,
      showDuplicateBadges: true,
    },
  });

  assert.equal(sentMessages.length, 0);
  const event = document.dispatchClick(aMag);
  assert.equal(event.defaultPrevented, false);
  assert.equal(sentMessages.length, 0);
});

test("left-click handoff intercepts mixed-case magnet and relative .torrent only", async () => {
  const mixedMag = `MaGnEt:?xt=urn:btih:${makeHashHex(9)}&dn=Demo`;
  const aMag = new FakeElement("a", { href: `  ${mixedMag}  ` });
  const aTorrent = new FakeElement("a", { href: "/files/ubuntu.torrent" });
  const aVbs = new FakeElement("a", { href: "vbscript:msgbox(1)" });
  const aPage = new FakeElement("a", { href: "/about.html" });

  const { document, sentMessages } = await runContentScripts({
    anchors: [aMag, aTorrent, aVbs, aPage],
    settings: {
      ...DEFAULT_SETTINGS,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: true,
      showDuplicateBadges: false,
    },
    onMessage: async () => ({ ok: true, message: "Sent to PurePT" }),
  });

  const magEvent = document.dispatchClick(aMag);
  assert.equal(magEvent.defaultPrevented, true);

  const torEvent = document.dispatchClick(aTorrent);
  assert.equal(torEvent.defaultPrevented, true);

  const vbsEvent = document.dispatchClick(aVbs);
  assert.equal(vbsEvent.defaultPrevented, false);

  const pageEvent = document.dispatchClick(aPage);
  assert.equal(pageEvent.defaultPrevented, false);

  for (const mod of [
    { metaKey: true },
    { ctrlKey: true },
    { shiftKey: true },
    { altKey: true },
    { button: 1 },
    { button: 2 },
  ]) {
    const ignored = document.dispatchClick(aMag, mod);
    assert.equal(ignored.defaultPrevented, false);
  }

  await flushMicrotasks();
  assert.deepEqual(sentMessages, [
    { type: "handoff_link", linkUrl: mixedMag },
    { type: "handoff_link", linkUrl: "https://tracker.example.org/files/ubuntu.torrent" },
  ]);
});

test("relative torrent handoff preserves Unicode whitespace in paths and queries", async () => {
  const filename = new FakeElement("a", { href: "\u3000demo.torrent" });
  const query = new FakeElement("a", { href: "demo.torrent?name=demo\u00a0" });
  const { document, sentMessages } = await runContentScripts({
    anchors: [filename, query],
    href: "https://tracker.example.org/browse/list",
    settings: {
      ...DEFAULT_SETTINGS,
      approvedOrigins: ["https://tracker.example.org"],
      interceptLeftClick: true,
      showDuplicateBadges: false,
    },
  });

  assert.equal(document.dispatchClick(filename).defaultPrevented, true);
  assert.equal(document.dispatchClick(query).defaultPrevented, true);
  await flushMicrotasks();
  assert.deepEqual(sentMessages, [
    { type: "handoff_link", linkUrl: "https://tracker.example.org/browse/%E3%80%80demo.torrent" },
    {
      type: "handoff_link",
      linkUrl: "https://tracker.example.org/browse/demo.torrent?name=demo%C2%A0",
    },
  ]);
});
