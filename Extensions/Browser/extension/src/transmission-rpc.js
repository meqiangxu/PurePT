/**
 * Mode 2 HTTPS Transmission JSON-RPC client with 409 session-id retry,
 * redirect:"error" credential safety, and fail-closed PT Safe Mode verification.
 */

import { redactSensitiveText } from "./redactor.js";
import { hasControlChars } from "./purept-url.js";

const DEFAULT_TIMEOUT_MS = 10000;
const MAX_SESSION_CACHE_ENTRIES = 32;
const sessionIdCache = new Map();

export function clearSessionIdCache() {
  sessionIdCache.clear();
}

function setCachedSessionId(endpoint, sessionId) {
  if (!endpoint || !sessionId) {
    return;
  }
  sessionIdCache.delete(endpoint);
  sessionIdCache.set(endpoint, sessionId);
  if (sessionIdCache.size > MAX_SESSION_CACHE_ENTRIES) {
    const oldestKey = sessionIdCache.keys().next().value;
    if (oldestKey !== undefined) {
      sessionIdCache.delete(oldestKey);
    }
  }
}

export class PTSafeModeBlockedError extends Error {
  constructor(message) {
    super(message);
    this.name = "PTSafeModeBlockedError";
  }
}

function isLoopbackHostname(hostname) {
  const lower = String(hostname || "").toLowerCase();
  return lower === "localhost" || lower === "127.0.0.1" || lower === "[::1]" || lower === "::1";
}

/**
 * Validate remote Transmission RPC URL:
 * - https:// required for all non-loopback hosts
 * - http:// permitted ONLY for localhost / 127.0.0.1 / [::1]
 * - rejects embedded userinfo or control chars
 */
export function validateRemoteServerUrl(rawUrl) {
  const input = String(rawUrl ?? "").trim();
  if (!input) {
    throw new Error("Remote Transmission RPC URL is required");
  }
  if (hasControlChars(input)) {
    throw new Error("Remote URL contains invalid control characters");
  }
  let parsed;
  try {
    parsed = new URL(input);
  } catch {
    throw new Error("Invalid remote Transmission RPC URL");
  }
  if (parsed.username || parsed.password) {
    throw new Error("Remote URL must not embed username or password");
  }
  if (parsed.protocol === "https:") {
    return parsed.toString();
  }
  if (parsed.protocol === "http:" && isLoopbackHostname(parsed.hostname)) {
    return parsed.toString();
  }
  throw new Error("Remote Transmission RPC requires https:// (http:// is allowed only for loopback)");
}

/**
 * Fail-closed PT Safe Mode check.
 * Supports both kebab-case and snake_case keys; missing/non-boolean defaults to true (unsafe).
 */
export function evaluatePtSafeMode(sessionArgs) {
  const args = sessionArgs && typeof sessionArgs === "object" ? sessionArgs : {};

  function readFlag(kebabKey, snakeKey) {
    const raw = Object.prototype.hasOwnProperty.call(args, kebabKey)
      ? args[kebabKey]
      : args[snakeKey];
    return typeof raw === "boolean" ? raw : true;
  }

  const dhtEnabled = readFlag("dht-enabled", "dht_enabled");
  const pexEnabled = readFlag("pex-enabled", "pex_enabled");
  const lpdEnabled = readFlag("lpd-enabled", "lpd_enabled");

  return {
    isPtSafe: !dhtEnabled && !pexEnabled && !lpdEnabled,
    dhtEnabled,
    pexEnabled,
    lpdEnabled,
  };
}

function encodeUtf8BasicAuth(username, password) {
  const raw = `${username}:${password}`;
  const bytes = new TextEncoder().encode(raw);
  let binary = "";
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i]);
  }
  return `Basic ${btoa(binary)}`;
}

export class TransmissionRpcClient {
  constructor({ url, username = "", password = "", fetchImpl = null, timeoutMs = DEFAULT_TIMEOUT_MS }) {
    this.endpoint = validateRemoteServerUrl(url);
    this.username = String(username ?? "");
    this.password = String(password ?? "");
    this.fetchImpl = fetchImpl || globalThis.fetch.bind(globalThis);
    this.timeoutMs = timeoutMs;
    this.sessionId = sessionIdCache.get(this.endpoint) || "";
  }

  async request(method, args = {}) {
    const payload = JSON.stringify({ method, arguments: args });
    let retried409 = false;

    while (true) {
      const headers = {
        "Content-Type": "application/json",
      };
      if (this.sessionId) {
        headers["X-Transmission-Session-Id"] = this.sessionId;
      }
      if (this.username || this.password) {
        headers.Authorization = encodeUtf8BasicAuth(this.username, this.password);
      }

      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), this.timeoutMs);

      let response;
      try {
        response = await this.fetchImpl(this.endpoint, {
          method: "POST",
          headers,
          body: payload,
          redirect: "error",
          signal: controller.signal,
        });
      } catch (error) {
        clearTimeout(timer);
        throw new Error(redactSensitiveText(`RPC request failed: ${error?.message || error}`));
      }
      clearTimeout(timer);

      if (response.status === 409 && !retried409) {
        const nextSessionId = response.headers?.get("X-Transmission-Session-Id");
        if (!nextSessionId) {
          throw new Error("RPC returned HTTP 409 without X-Transmission-Session-Id");
        }
        this.sessionId = nextSessionId;
        setCachedSessionId(this.endpoint, nextSessionId);
        retried409 = true;
        continue;
      }

      if (response.status === 401 || response.status === 403) {
        throw new Error(`RPC authentication failed (HTTP ${response.status})`);
      }

      if (!response.ok) {
        throw new Error(`RPC HTTP error ${response.status}`);
      }

      let body;
      try {
        body = await response.json();
      } catch {
        throw new Error("RPC returned invalid JSON");
      }

      if (!body || body.result !== "success") {
        throw new Error(redactSensitiveText(`RPC error: ${body?.result || "unknown error"}`));
      }

      return body.arguments || {};
    }
  }

  async testConnection() {
    const args = await this.request("session-get", {
      fields: ["version", "download-dir", "dht-enabled", "pex-enabled", "lpd-enabled"],
    });
    const ptSafe = evaluatePtSafeMode(args);
    return {
      version: typeof args.version === "string" ? args.version : "unknown",
      downloadDir: typeof args["download-dir"] === "string" ? args["download-dir"] : "",
      ptSafe,
    };
  }

  async addTorrent({
    metainfoBase64 = "",
    filename = "",
    downloadDir = "",
    paused = false,
    labels = [],
    requirePtSafeMode = true,
  }) {
    if (requirePtSafeMode && !paused) {
      const sessionArgs = await this.request("session-get", {
        fields: ["dht-enabled", "pex-enabled", "lpd-enabled"],
      });
      const ptSafe = evaluatePtSafeMode(sessionArgs);
      if (!ptSafe.isPtSafe) {
        throw new PTSafeModeBlockedError(
          "Blocked by PT Safe Mode: remote daemon has DHT, PEX, or LPD enabled"
        );
      }
    }

    const rpcArgs = {
      paused: Boolean(paused),
    };
    if (metainfoBase64) {
      rpcArgs.metainfo = metainfoBase64;
    } else if (filename) {
      rpcArgs.filename = filename;
    } else {
      throw new Error("Either metainfoBase64 or filename is required");
    }

    if (downloadDir) {
      rpcArgs["download-dir"] = downloadDir;
    }
    if (Array.isArray(labels) && labels.length > 0) {
      rpcArgs.labels = labels;
    }

    const result = await this.request("torrent-add", rpcArgs);
    if (result["torrent-duplicate"]) {
      return {
        duplicate: true,
        torrent: result["torrent-duplicate"],
      };
    }
    return {
      duplicate: false,
      torrent: result["torrent-added"] || null,
    };
  }

  async checkDuplicates(hashes) {
    const validHashes = Array.isArray(hashes)
      ? hashes
          .map((h) => String(h ?? "").trim().toLowerCase())
          .filter((h) => /^[a-f0-9]{40}$/.test(h))
          .slice(0, 200)
      : [];

    if (validHashes.length === 0) {
      return {};
    }

    const wanted = new Set(validHashes);
    const args = await this.request("torrent-get", {
      ids: validHashes,
      fields: ["hashString", "status", "percentDone"],
    });
    const matches = {};
    const torrents = Array.isArray(args.torrents) ? args.torrents : [];
    for (const torrent of torrents) {
      const hash = String(torrent?.hashString ?? "").trim().toLowerCase();
      if (wanted.has(hash)) {
        matches[hash] = {
          status: typeof torrent.status === "number" ? torrent.status : 0,
          percentDone: typeof torrent.percentDone === "number" ? torrent.percentDone : 0,
        };
      }
    }
    return matches;
  }
}
