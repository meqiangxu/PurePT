import test from "node:test";
import assert from "node:assert/strict";
import {
  createContextMenu,
  removeAllContextMenus,
  sendRuntimeMessage,
} from "../extension/src/browser-api.js";

test("sendRuntimeMessage uses 1-arg Promise call on globalThis.browser namespace", async () => {
  const prevBrowser = globalThis.browser;
  const calls = [];
  const safariApi = {
    runtime: {
      sendMessage: async (...args) => {
        calls.push(args);
        return { ok: true, source: "safari" };
      },
    },
  };
  globalThis.browser = safariApi;

  try {
    const res = await sendRuntimeMessage({ type: "sync_settings" });
    assert.equal(res.ok, true);
    assert.equal(res.source, "safari");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].length, 1);
  } finally {
    globalThis.browser = prevBrowser;
  }
});

test("sendRuntimeMessage handles Chrome callback and runtime.lastError", async () => {
  const chromeOk = {
    runtime: {
      lastError: null,
      sendMessage: (payload, cb) => {
        cb({ ok: true, echo: payload.type });
      },
    },
  };
  const resOk = await sendRuntimeMessage({ type: "ping" }, chromeOk);
  assert.equal(resOk.ok, true);
  assert.equal(resOk.echo, "ping");

  const chromeErr = {
    runtime: {
      lastError: { message: "Receiving end does not exist" },
      sendMessage: (_payload, cb) => {
        cb(undefined);
      },
    },
  };
  const resErr = await sendRuntimeMessage({ type: "ping" }, chromeErr);
  assert.equal(resErr.ok, false);
  assert.match(resErr.message, /Receiving end/);
});

test("contextMenus helpers support both Safari Promise and Chrome callback APIs", async () => {
  const prevBrowser = globalThis.browser;
  const safariCalls = [];
  const safariApi = {
    runtime: {},
    contextMenus: {
      removeAll: async (...args) => {
        safariCalls.push(["removeAll", args.length]);
      },
      create: async (...args) => {
        safariCalls.push(["create", args.length]);
      },
    },
  };
  globalThis.browser = safariApi;

  try {
    await removeAllContextMenus();
    await createContextMenu({ id: "m1", title: "Send" });
    assert.deepEqual(safariCalls, [
      ["removeAll", 0],
      ["create", 1],
    ]);
  } finally {
    globalThis.browser = prevBrowser;
  }

  const chromeCalls = [];
  const chromeApi = {
    runtime: { lastError: null },
    contextMenus: {
      removeAll: (cb) => {
        chromeCalls.push("removeAll");
        cb();
      },
      create: (props, cb) => {
        chromeCalls.push(`create:${props.id}`);
        cb();
      },
    },
  };
  await removeAllContextMenus(chromeApi);
  await createContextMenu({ id: "m2", title: "Send" }, chromeApi);
  assert.deepEqual(chromeCalls, ["removeAll", "create:m2"]);
});
