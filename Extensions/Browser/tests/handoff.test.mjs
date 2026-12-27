import test from "node:test";
import assert from "node:assert/strict";
import { fetchTorrentBytesInBrowser, handoffLink, queryDuplicates } from "../extension/src/handoff.js";
import { MAX_TORRENT_BYTES } from "../extension/src/bencode.js";
import { DEFAULT_SETTINGS, saveRemotePassword, saveSettings } from "../extension/src/storage.js";

function makeSampleTorrentBytes() {
  const encodeStr = (s) => {
    const b = Buffer.from(s, "utf8");
    return Buffer.concat([Buffer.from(`${b.length}:`), b]);
  };
  const info = Buffer.concat([
    Buffer.from("d"),
    encodeStr("length"),
    Buffer.from("i512e"),
    encodeStr("name"),
    encodeStr("sample.iso"),
    encodeStr("piece length"),
    Buffer.from("i16384e"),
    encodeStr("pieces"),
    encodeStr("01234567890123456789"),
    Buffer.from("e"),
  ]);
  return new Uint8Array(
    Buffer.concat([Buffer.from("d"), encodeStr("info"), info, Buffer.from("e")])
  );
}

function makeMemoryStorageApi() {
  const local = {};
  const session = {};
  return {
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
    _dump: () => ({ local, session }),
  };
}

test("Mode 1 magnet handoff uses purept://add via tabs.create when native disabled", async () => {
  const openedTabs = [];
  const api = {
    tabs: {
      create: async (opts) => {
        openedTabs.push(opts.url);
        return { id: 1 };
      },
    },
  };
  const res = await handoffLink({
    linkUrl: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Test",
    downloadDir: "/Volumes/Media",
    paused: true,
    labels: ["pt"],
    settings: { ...DEFAULT_SETTINGS, localUseNativeHost: false },
    deps: { api, nativeAllowed: false },
  });
  assert.equal(res.ok, true);
  assert.equal(res.method, "url_scheme");
  assert.equal(openedTabs[0].startsWith("purept://add?"), true);
});

test("Mode 1 .torrent handoff uses Native Host when available and falls back to download", async () => {
  const torrentBytes = makeSampleTorrentBytes();
  const mockFetch = async () => ({
    ok: true,
    status: 200,
    headers: new Headers({ "Content-Disposition": 'attachment; filename="test.torrent"' }),
    arrayBuffer: async () => torrentBytes.buffer.slice(0),
  });

  const nativeCalls = [];
  const resNative = await handoffLink({
    linkUrl: "https://tracker.example/download.php?id=10&passkey=secret",
    settings: { ...DEFAULT_SETTINGS, localUseNativeHost: true },
    deps: {
      fetchImpl: mockFetch,
      nativeAllowed: true,
      sendNativeMessage: async (msg) => {
        nativeCalls.push(msg);
        return { ok: true, infoHash: "abc123" };
      },
    },
  });
  assert.equal(resNative.ok, true);
  assert.equal(resNative.method, "native_torrent");
  assert.equal(nativeCalls[0].action, "handoff_torrent");
  assert.equal(nativeCalls[0].filename, "test.torrent");

  const downloads = [];
  const resDownload = await handoffLink({
    linkUrl: "https://tracker.example/download.php?id=10&passkey=secret",
    settings: { ...DEFAULT_SETTINGS, localUseNativeHost: false, localTorrentFallback: "download" },
    deps: {
      fetchImpl: mockFetch,
      nativeAllowed: false,
      downloadsAllowed: true,
      api: {
        downloads: {
          download: async (opts) => {
            downloads.push(opts);
            return 1;
          },
        },
      },
    },
  });
  assert.equal(resDownload.ok, true);
  assert.equal(resDownload.method, "browser_download");
  assert.equal(downloads[0].filename, "test.torrent");
});

test("Mode 1 enforces zero-credential guarantee in storage", async () => {
  const api = makeMemoryStorageApi();
  await saveSettings({ ...DEFAULT_SETTINGS, mode: "remote", remote: { url: "https://r.example/rpc" } }, api);
  await saveRemotePassword("my-secret-pass", true, api);
  assert.equal(api._dump().local.pureptRemotePassword, "my-secret-pass");

  await saveSettings({ ...DEFAULT_SETTINGS, mode: "local" }, api);
  assert.equal(api._dump().local.pureptRemotePassword, undefined);
  assert.equal(api._dump().session.pureptRemotePassword, undefined);
  await assert.rejects(() => saveRemotePassword("nope", false, api), /Mode 1/);
});

test("queryDuplicates requires opt-in and forwards hashes to Native Host", async () => {
  const disabled = await queryDuplicates({
    hashes: ["0123456789abcdef0123456789abcdef01234567"],
    settings: { ...DEFAULT_SETTINGS, showDuplicateBadges: false },
  });
  assert.equal(disabled.ok, false);

  const enabled = await queryDuplicates({
    hashes: ["0123456789abcdef0123456789abcdef01234567"],
    settings: { ...DEFAULT_SETTINGS, showDuplicateBadges: true },
    deps: {
      nativeAllowed: true,
      sendNativeMessage: async () => ({
        ok: true,
        matches: { "0123456789abcdef0123456789abcdef01234567": { status: 6, percentDone: 1 } },
      }),
    },
  });
  assert.equal(enabled.ok, true);
  assert.equal(enabled.matches["0123456789abcdef0123456789abcdef01234567"].percentDone, 1);
});

test("Mode 2 unchecking rememberPassword or changing origin clears stored password", async () => {
  const api = makeMemoryStorageApi();
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      remote: { url: "https://one.example/rpc", rememberPassword: true },
    },
    api
  );
  await saveRemotePassword("secret-1", true, api);
  assert.equal(api._dump().local.pureptRemotePassword, "secret-1");

  // Unchecking rememberPassword removes disk copy
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      remote: { url: "https://one.example/rpc", rememberPassword: false },
    },
    api
  );
  assert.equal(api._dump().local.pureptRemotePassword, undefined);
  assert.equal(api._dump().session.pureptRemotePassword, "secret-1");

  // Changing origin clears both local and session
  await saveRemotePassword("secret-1", true, api);
  await saveSettings(
    {
      ...DEFAULT_SETTINGS,
      mode: "remote",
      remote: { url: "https://two.example/rpc", rememberPassword: true },
    },
    api
  );
  assert.equal(api._dump().local.pureptRemotePassword, undefined);
  assert.equal(api._dump().session.pureptRemotePassword, undefined);
});

test("Mode 1 .torrent fallback avoids double fetch and falls back to url_scheme on fetch error", async () => {
  const validTorrent = makeSampleTorrentBytes();
  let fetchCount = 0;
  const downloads = [];
  const api = {
    ...makeMemoryStorageApi(),
    tabs: { create: async () => ({ id: 1 }) },
    downloads: {
      download: async (opts) => {
        downloads.push(opts);
        return 1;
      },
    },
  };

  // Native fails after fetch -> browser_download reuses fetched bytes (fetchCount === 1)
  const resDownload = await handoffLink({
    linkUrl: "https://tracker.example.org/download.php?id=99",
    settings: {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: true,
      localTorrentFallback: "browser_download",
    },
    deps: {
      api,
      nativeAllowed: true,
      downloadsAllowed: true,
      sendNativeMessage: async () => ({ ok: false }),
      fetchImpl: async () => {
        fetchCount += 1;
        return new Response(validTorrent, { status: 200 });
      },
    },
  });
  assert.equal(resDownload.ok, true);
  assert.equal(resDownload.method, "browser_download");
  assert.equal(fetchCount, 1);
  assert.equal(downloads.length, 1);

  // Fetch throws with localTorrentFallback: "url_scheme" -> falls back to url_scheme_fallback
  const openedUrls = [];
  api.tabs.create = async (opts) => {
    openedUrls.push(opts.url);
    return { id: 2 };
  };
  const resUrlFallback = await handoffLink({
    linkUrl: "https://tracker.example.org/download.php?id=100",
    settings: {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: true,
      localTorrentFallback: "url_scheme",
    },
    deps: {
      api,
      nativeAllowed: true,
      fetchImpl: async () => {
        throw new Error("network error");
      },
    },
  });
  assert.equal(resUrlFallback.ok, true);
  assert.equal(resUrlFallback.method, "url_scheme_fallback");
  assert.equal(openedUrls.length, 1);
});

test("fetchTorrentBytesInBrowser enforces streaming byte cap and timeout abort", async () => {
  let cancelled = false;
  const oversizedStream = new ReadableStream({
    pull(controller) {
      controller.enqueue(new Uint8Array(MAX_TORRENT_BYTES + 1024));
    },
    cancel() {
      cancelled = true;
    },
  });

  await assert.rejects(
    () =>
      fetchTorrentBytesInBrowser("https://tracker.example.org/big.torrent", async () => ({
        ok: true,
        status: 200,
        headers: new Headers(),
        body: oversizedStream,
      })),
    /exceeds/
  );
  assert.equal(cancelled, true);

  await assert.rejects(
    () =>
      fetchTorrentBytesInBrowser(
        "https://tracker.example.org/slow.torrent",
        (_url, opts) =>
          new Promise((_resolve, reject) => {
            opts.signal.addEventListener("abort", () => reject(new Error("Aborted")));
          }),
        { timeoutMs: 25 }
      ),
    /Aborted/
  );
});

test("Mode 1 .torrent fetch error surfaces directly without downloads permission", async () => {
  const resFetchErr = await handoffLink({
    linkUrl: "https://tracker.example.org/download.php?id=101&passkey=secret999",
    settings: {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: true,
      localTorrentFallback: "download",
    },
    deps: {
      nativeAllowed: true,
      downloadsAllowed: false,
      fetchImpl: async () => ({
        ok: false,
        status: 403,
        headers: new Headers(),
      }),
    },
  });
  assert.equal(resFetchErr.ok, false);
  assert.equal(resFetchErr.errorCode, "handoff_failed");
  assert.match(resFetchErr.message, /HTTP 403/);
  assert.equal(resFetchErr.message.includes("secret999"), false);

  // If fetch succeeded and only Native Host returned non-ok, still ask for downloads permission
  const validTorrent = makeSampleTorrentBytes();
  const resNativeFail = await handoffLink({
    linkUrl: "https://tracker.example.org/download.php?id=102",
    settings: {
      ...DEFAULT_SETTINGS,
      mode: "local",
      localUseNativeHost: true,
      localTorrentFallback: "download",
    },
    deps: {
      nativeAllowed: true,
      downloadsAllowed: false,
      sendNativeMessage: async () => ({ ok: false }),
      fetchImpl: async () => new Response(validTorrent, { status: 200 }),
    },
  });
  assert.equal(resNativeFail.ok, false);
  assert.equal(resNativeFail.errorCode, "downloads_permission_required");
});
