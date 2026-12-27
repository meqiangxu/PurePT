/**
 * Handoff orchestrator for Mode 1 (Local PurePT) and Mode 2 (Remote Transmission RPC).
 */

import { getBrowserApi } from "./browser-api.js";
import {
  MAX_TORRENT_BYTES,
  bytesToBase64,
  computeInfoHashHex,
  parseTorrentMetadata,
} from "./bencode.js";
import {
  classifyTorrentLink,
  extractFilenameFromContentDisposition,
  sanitizeFilename,
} from "./link-detector.js";
import { buildPurePTAddUrl, validateDownloadDir } from "./purept-url.js";
import { redactSensitiveText } from "./redactor.js";
import { loadRemotePassword, originToMatchPattern } from "./storage.js";
import { TransmissionRpcClient, validateRemoteServerUrl } from "./transmission-rpc.js";

export const NATIVE_HOST_NAME = "com.purept.companion";

function filenameFromUrl(rawUrl) {
  try {
    const parsed = new URL(rawUrl);
    const lastSeg = parsed.pathname.split("/").filter(Boolean).pop() || "";
    if (lastSeg) {
      return sanitizeFilename(decodeURIComponent(lastSeg));
    }
  } catch {
    // Fall through to default
  }
  return "download.torrent";
}

/**
 * Fetch a .torrent file inside the browser (preserving tracker cookies),
 * enforce <= 16 MiB, and validate bencode before handoff.
 */
export async function fetchTorrentBytesInBrowser(
  url,
  fetchImpl = null,
  { timeoutMs = 15000 } = {}
) {
  const fetcher = fetchImpl || globalThis.fetch.bind(globalThis);
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error("Invalid torrent download URL");
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error("Torrent download URL must use http:// or https://");
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);

  try {
    const response = await fetcher(parsed.toString(), {
      method: "GET",
      credentials: "include",
      redirect: "follow",
      signal: controller.signal,
    });

    if (!response.ok) {
      throw new Error(`Failed to fetch .torrent (HTTP ${response.status})`);
    }

    const contentLengthHeader = response.headers?.get("Content-Length");
    if (contentLengthHeader) {
      const declared = Number(contentLengthHeader);
      if (Number.isFinite(declared) && declared > MAX_TORRENT_BYTES) {
        throw new Error(`Torrent response exceeds ${MAX_TORRENT_BYTES} bytes`);
      }
    }

    let bytes;
    if (typeof response.body?.getReader === "function") {
      const reader = response.body.getReader();
      const chunks = [];
      let totalBytes = 0;
      while (true) {
        const { done, value } = await reader.read();
        if (done) {
          break;
        }
        if (value) {
          const chunk = value instanceof Uint8Array ? value : new Uint8Array(value);
          totalBytes += chunk.byteLength;
          if (totalBytes > MAX_TORRENT_BYTES) {
            await reader.cancel().catch(() => {});
            controller.abort();
            throw new Error(`Torrent payload exceeds ${MAX_TORRENT_BYTES} bytes`);
          }
          chunks.push(chunk);
        }
      }
      bytes = new Uint8Array(totalBytes);
      let offset = 0;
      for (const chunk of chunks) {
        bytes.set(chunk, offset);
        offset += chunk.byteLength;
      }
    } else {
      const buffer = await response.arrayBuffer();
      bytes = new Uint8Array(buffer);
      if (bytes.byteLength > MAX_TORRENT_BYTES) {
        throw new Error(`Torrent payload exceeds ${MAX_TORRENT_BYTES} bytes`);
      }
    }

    const metadata = parseTorrentMetadata(bytes);
    const infoHash = await computeInfoHashHex(bytes);
    const cdHeader = response.headers?.get("Content-Disposition");
    const fromCd = extractFilenameFromContentDisposition(cdHeader);
    const filename =
      fromCd || (metadata.name ? sanitizeFilename(metadata.name) : filenameFromUrl(url));
    const base64 = bytesToBase64(bytes);

    return { bytes, base64, filename, infoHash };
  } finally {
    clearTimeout(timer);
  }
}

async function hasPermission(api, permObj) {
  if (!api?.permissions?.contains) {
    return false;
  }
  try {
    return Boolean(await api.permissions.contains(permObj));
  } catch {
    return false;
  }
}

export async function sendNativeHostMessage(payload, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (!api?.runtime?.sendNativeMessage) {
    throw new Error("Native Messaging API is unavailable");
  }
  return api.runtime.sendNativeMessage(NATIVE_HOST_NAME, payload);
}

async function openPurePtUrlInBrowser(pureptUrl, api) {
  if (!api?.tabs?.create) {
    throw new Error("tabs.create API unavailable");
  }
  const tab = await api.tabs.create({ url: pureptUrl, active: false });
  if (tab?.id && api.tabs?.remove) {
    setTimeout(() => {
      Promise.resolve(api.tabs.remove(tab.id)).catch(() => {});
    }, 1500);
  }
}

/**
 * Hand off a magnet or .torrent link according to active mode & settings.
 */
export async function handoffLink({
  linkUrl,
  modeOverride = null,
  downloadDir = "",
  paused = null,
  labels = null,
  settings,
  deps = {},
}) {
  const api = getBrowserApi(deps.api || null);
  const fetchImpl = deps.fetchImpl || null;
  const nativeSender = deps.sendNativeMessage || ((msg) => sendNativeHostMessage(msg, api));

  try {
    const classified = classifyTorrentLink(linkUrl);
    if (!classified) {
      return { ok: false, errorCode: "invalid_link", message: "Unsupported or unsafe link" };
    }

    const effectiveMode = modeOverride || settings.mode || "local";
    const effectiveDir = downloadDir
      ? validateDownloadDir(downloadDir) || ""
      : settings.defaultDownloadDir || "";
    const effectivePaused = typeof paused === "boolean" ? paused : Boolean(settings.defaultPaused);
    const effectiveLabels = Array.isArray(labels) ? labels : settings.defaultLabels || [];

    if (effectiveMode === "remote") {
      const endpoint = validateRemoteServerUrl(settings.remote?.url || "");
      const originPattern = originToMatchPattern(endpoint);
      if (originPattern && api?.permissions?.contains) {
        const granted = await hasPermission(api, { origins: [originPattern] });
        if (!granted) {
          return {
            ok: false,
            errorCode: "host_permission_required",
            message: "Remote server host permission not granted in Options",
          };
        }
      }

      const password =
        typeof deps.remotePassword === "string"
          ? deps.remotePassword
          : await loadRemotePassword(api);

      const client = new TransmissionRpcClient({
        url: endpoint,
        username: settings.remote?.username || "",
        password,
        fetchImpl,
      });

      if (classified.kind === "magnet") {
        const res = await client.addTorrent({
          filename: classified.url,
          downloadDir: effectiveDir,
          paused: effectivePaused,
          labels: effectiveLabels,
          requirePtSafeMode: settings.remote?.requirePtSafeMode !== false,
        });
        return {
          ok: true,
          method: "remote_rpc",
          duplicate: res.duplicate,
          message: res.duplicate ? "Torrent already exists on remote" : "Added magnet to remote",
        };
      }

      const fetched = await fetchTorrentBytesInBrowser(classified.url, fetchImpl);
      const res = await client.addTorrent({
        metainfoBase64: fetched.base64,
        downloadDir: effectiveDir,
        paused: effectivePaused,
        labels: effectiveLabels,
        requirePtSafeMode: settings.remote?.requirePtSafeMode !== false,
      });
      return {
        ok: true,
        method: "remote_rpc",
        duplicate: res.duplicate,
        infoHash: fetched.infoHash,
        message: res.duplicate
          ? `Already on remote: ${fetched.filename}`
          : `Sent ${fetched.filename} to remote`,
      };
    }

    // Mode 1: Local PurePT
    const canUseNative =
      settings.localUseNativeHost !== false &&
      (typeof deps.nativeAllowed === "boolean"
        ? deps.nativeAllowed
        : await hasPermission(api, { permissions: ["nativeMessaging"] }));

    if (classified.kind === "magnet") {
      const pureptUrl = buildPurePTAddUrl({
        url: classified.url,
        dir: effectiveDir,
        labels: effectiveLabels,
        paused: effectivePaused,
      });

      if (canUseNative) {
        try {
          const nativeRes = await nativeSender({ action: "open_purept_url", url: pureptUrl });
          if (nativeRes?.ok) {
            return {
              ok: true,
              method: "native_url",
              message: "Opened magnet in PurePT",
            };
          }
        } catch {
          // Fall back to browser URL scheme launch
        }
      }

      await openPurePtUrlInBrowser(pureptUrl, api);
      return {
        ok: true,
        method: "url_scheme",
        message: "Handed off magnet to PurePT",
      };
    }

    // Mode 1: .torrent URL
    let fetched = null;
    let fetchError = null;
    if (canUseNative) {
      try {
        fetched = await fetchTorrentBytesInBrowser(classified.url, fetchImpl);
        const nativeRes = await nativeSender({
          action: "handoff_torrent",
          metainfoBase64: fetched.base64,
          filename: fetched.filename,
        });
        if (nativeRes?.ok) {
          return {
            ok: true,
            method: "native_torrent",
            infoHash: nativeRes.infoHash || fetched.infoHash,
            message: `Sent ${fetched.filename} to PurePT`,
          };
        }
      } catch (err) {
        if (!fetched) {
          fetchError = err;
        }
        // Fall through to configured fallback
      }
    }

    if (settings.localTorrentFallback === "url_scheme") {
      const pureptUrl = buildPurePTAddUrl({
        url: classified.url,
        dir: effectiveDir,
        labels: effectiveLabels,
        paused: effectivePaused,
      });
      await openPurePtUrlInBrowser(pureptUrl, api);
      return {
        ok: true,
        method: "url_scheme_fallback",
        message: "Opened .torrent URL in PurePT",
      };
    }

    // Default fallback: surface prior fetch/parse errors directly, otherwise check Downloads permission.
    if (fetchError) {
      throw fetchError;
    }

    const canDownload =
      typeof deps.downloadsAllowed === "boolean"
        ? deps.downloadsAllowed
        : await hasPermission(api, { permissions: ["downloads"] });
    if (!canDownload || !api?.downloads?.download) {
      return {
        ok: false,
        errorCode: "downloads_permission_required",
        message:
          "Grant the optional 'Downloads' permission (or install the Native Host) in Options to hand off .torrent files",
      };
    }

    if (!fetched) {
      fetched = await fetchTorrentBytesInBrowser(classified.url, fetchImpl);
    }
    const dataUrl = `data:application/x-bittorrent;base64,${fetched.base64}`;
    await api.downloads.download({
      url: dataUrl,
      filename: fetched.filename,
      saveAs: false,
    });
    return {
      ok: true,
      method: "browser_download",
      infoHash: fetched.infoHash,
      message: `Downloaded ${fetched.filename} for PurePT`,
    };
  } catch (error) {
    return {
      ok: false,
      errorCode: "handoff_failed",
      message: redactSensitiveText(error?.message || String(error)),
    };
  }
}

/**
 * Query duplicate/already-seeding status for up to 200 magnet infoHashes.
 * Strictly requires settings.showDuplicateBadges === true.
 */
export async function queryDuplicates({ hashes, settings, deps = {} }) {
  if (!settings?.showDuplicateBadges) {
    return { ok: false, matches: {}, error: "Duplicate badges are disabled" };
  }

  const validHashes = Array.isArray(hashes)
    ? Array.from(
        new Set(
          hashes
            .map((h) => String(h ?? "").trim().toLowerCase())
            .filter((h) => /^[a-f0-9]{40}$/.test(h))
        )
      ).slice(0, 200)
    : [];

  if (validHashes.length === 0) {
    return { ok: true, matches: {} };
  }

  const api = getBrowserApi(deps.api || null);
  const fetchImpl = deps.fetchImpl || null;
  const nativeSender = deps.sendNativeMessage || ((msg) => sendNativeHostMessage(msg, api));

  try {
    if (settings.mode === "remote") {
      const endpoint = validateRemoteServerUrl(settings.remote?.url || "");
      const password =
        typeof deps.remotePassword === "string"
          ? deps.remotePassword
          : await loadRemotePassword(api);
      const client = new TransmissionRpcClient({
        url: endpoint,
        username: settings.remote?.username || "",
        password,
        fetchImpl,
      });
      const matches = await client.checkDuplicates(validHashes);
      return { ok: true, matches };
    }

    const canUseNative =
      settings.localUseNativeHost !== false &&
      (typeof deps.nativeAllowed === "boolean"
        ? deps.nativeAllowed
        : await hasPermission(api, { permissions: ["nativeMessaging"] }));

    if (!canUseNative) {
      return { ok: false, matches: {}, error: "Native Messaging unavailable for duplicate check" };
    }

    const res = await nativeSender({ action: "check_duplicates", hashes: validHashes });
    return {
      ok: Boolean(res?.ok),
      matches: res?.matches && typeof res.matches === "object" ? res.matches : {},
      error: res?.errorCode || undefined,
    };
  } catch (error) {
    return {
      ok: false,
      matches: {},
      error: redactSensitiveText(error?.message || String(error)),
    };
  }
}
