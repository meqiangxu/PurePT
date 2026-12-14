import test from "node:test";
import assert from "node:assert/strict";
import {
  PTSafeModeBlockedError,
  TransmissionRpcClient,
  clearSessionIdCache,
  evaluatePtSafeMode,
  validateRemoteServerUrl,
} from "../extension/src/transmission-rpc.js";

test("validateRemoteServerUrl requires https except for loopback and rejects userinfo", () => {
  assert.equal(
    validateRemoteServerUrl("https://seedbox.example.com:9091/transmission/rpc"),
    "https://seedbox.example.com:9091/transmission/rpc"
  );
  assert.equal(
    validateRemoteServerUrl("http://127.0.0.1:9091/transmission/rpc"),
    "http://127.0.0.1:9091/transmission/rpc"
  );
  assert.equal(
    validateRemoteServerUrl("http://localhost:9091/transmission/rpc"),
    "http://localhost:9091/transmission/rpc"
  );
  assert.throws(() => validateRemoteServerUrl("http://seedbox.example.com/rpc"), /https/);
  assert.throws(() => validateRemoteServerUrl("https://user:pass@seedbox.example.com/rpc"), /userinfo|username/);
});

test("evaluatePtSafeMode is fail-closed across kebab-case, snake_case, and missing fields", () => {
  assert.equal(
    evaluatePtSafeMode({ "dht-enabled": false, "pex-enabled": false, "lpd-enabled": false }).isPtSafe,
    true
  );
  assert.equal(
    evaluatePtSafeMode({ dht_enabled: false, pex_enabled: false, lpd_enabled: false }).isPtSafe,
    true
  );
  assert.equal(evaluatePtSafeMode({ "dht-enabled": false, "pex-enabled": false }).isPtSafe, false);
  assert.equal(
    evaluatePtSafeMode({ "dht-enabled": true, "pex-enabled": false, "lpd-enabled": false }).isPtSafe,
    false
  );
});

test("TransmissionRpcClient handles 409 session-id retry, redirect:error, and PT Safe block", async () => {
  const seenOpts = [];
  let callCount = 0;
  const mockFetch = async (_url, opts) => {
    seenOpts.push(opts);
    callCount += 1;
    if (callCount === 1) {
      return {
        status: 409,
        ok: false,
        headers: new Headers({ "X-Transmission-Session-Id": "sess-123" }),
      };
    }
    const body = JSON.parse(opts.body);
    if (body.method === "session-get") {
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
    }
    if (body.method === "torrent-add") {
      return {
        status: 200,
        ok: true,
        json: async () => ({
          result: "success",
          arguments: { "torrent-added": { id: 1, name: "demo" } },
        }),
      };
    }
    if (body.method === "torrent-get") {
      return {
        status: 200,
        ok: true,
        json: async () => ({
          result: "success",
          arguments: {
            torrents: [{ hashString: "0123456789abcdef0123456789abcdef01234567", status: 6, percentDone: 1 }],
          },
        }),
      };
    }
    throw new Error("Unexpected method");
  };

  const client = new TransmissionRpcClient({
    url: "https://seedbox.example.com/transmission/rpc",
    username: "alice",
    password: "secret",
    fetchImpl: mockFetch,
  });

  const info = await client.testConnection();
  assert.equal(info.version, "4.0.5");
  assert.equal(info.ptSafe.isPtSafe, true);
  assert.equal(seenOpts[0].redirect, "error");
  assert.equal(seenOpts[1].headers["X-Transmission-Session-Id"], "sess-123");

  const added = await client.addTorrent({ metainfoBase64: "AAAA", requirePtSafeMode: true });
  assert.equal(added.duplicate, false);

  const dupes = await client.checkDuplicates(["0123456789ABCDEF0123456789ABCDEF01234567"]);
  assert.equal(dupes["0123456789abcdef0123456789abcdef01234567"].percentDone, 1);
});

test("TransmissionRpcClient blocks unpaused add when PT Safe Mode is violated", async () => {
  const mockFetch = async () => ({
    status: 200,
    ok: true,
    json: async () => ({
      result: "success",
      arguments: { "dht-enabled": true, "pex-enabled": false, "lpd-enabled": false },
    }),
  });

  const client = new TransmissionRpcClient({
    url: "https://seedbox.example.com/transmission/rpc",
    fetchImpl: mockFetch,
  });

  await assert.rejects(
    () => client.addTorrent({ metainfoBase64: "AAAA", paused: false, requirePtSafeMode: true }),
    PTSafeModeBlockedError
  );
});

test("checkDuplicates sends ids filter and reuses cached session ID across client instances", async () => {
  clearSessionIdCache();
  const targetHash = "0123456789abcdef0123456789abcdef01234567";
  const requests = [];
  const mockFetch = async (_url, opts) => {
    const body = JSON.parse(opts.body);
    requests.push({ headers: opts.headers, body });
    if (requests.length === 1) {
      return {
        status: 409,
        ok: false,
        headers: new Headers({ "X-Transmission-Session-Id": "cached-sid-xyz" }),
      };
    }
    return {
      status: 200,
      ok: true,
      headers: new Headers(),
      json: async () => ({
        result: "success",
        arguments: {
          torrents: [{ hashString: targetHash, status: 6, percentDone: 1 }],
        },
      }),
    };
  };

  const client1 = new TransmissionRpcClient({
    url: "https://seedbox.example.com:9091/transmission/rpc",
    fetchImpl: mockFetch,
  });
  const res1 = await client1.checkDuplicates([targetHash, "invalid"]);
  assert.equal(res1[targetHash].percentDone, 1);
  assert.deepEqual(requests[0].body.arguments.ids, [targetHash]);

  // Second instance for same endpoint should immediately send cached session ID (no 409)
  const client2 = new TransmissionRpcClient({
    url: "https://seedbox.example.com:9091/transmission/rpc",
    fetchImpl: mockFetch,
  });
  const res2 = await client2.checkDuplicates([targetHash]);
  assert.equal(res2[targetHash].status, 6);
  assert.equal(requests.length, 3);
  assert.equal(requests[2].headers["X-Transmission-Session-Id"], "cached-sid-xyz");
});
