/**
 * Settings schema, Mode 1 zero-credential enforcement, and storage.local / storage.session helpers.
 * Never uses storage.sync and never stores handed-off URLs or passkeys.
 */

import { getBrowserApi } from "./browser-api.js";
import { validateDownloadDir } from "./purept-url.js";

const SETTINGS_KEY = "pureptSettings";
const REMOTE_PASSWORD_KEY = "pureptRemotePassword";
const LAST_STATUS_KEY = "pureptLastStatus";

export const DEFAULT_SETTINGS = Object.freeze({
  mode: "local",
  localUseNativeHost: true,
  localTorrentFallback: "download",
  remote: {
    url: "",
    username: "",
    rememberPassword: false,
    requirePtSafeMode: true,
  },
  downloadDirPresets: [],
  defaultDownloadDir: "",
  defaultPaused: false,
  defaultLabels: [],
  approvedOrigins: [],
  interceptLeftClick: false,
  showDuplicateBadges: false,
});

function isLoopbackHost(hostname) {
  const lower = String(hostname || "").toLowerCase();
  return lower === "localhost" || lower === "127.0.0.1" || lower === "[::1]" || lower === "::1";
}

export function normalizeOrigin(rawOrigin) {
  const raw = String(rawOrigin ?? "").trim();
  if (!raw) {
    return null;
  }
  let parsed;
  try {
    parsed = new URL(raw);
  } catch {
    return null;
  }
  if (parsed.protocol === "https:") {
    return parsed.origin;
  }
  if (parsed.protocol === "http:" && isLoopbackHost(parsed.hostname)) {
    return parsed.origin;
  }
  return null;
}

export function originToMatchPattern(origin) {
  const normalized = normalizeOrigin(origin);
  return normalized ? `${normalized}/*` : null;
}

export function sanitizePresets(rawPresets) {
  if (!Array.isArray(rawPresets)) {
    return [];
  }
  const out = [];
  const seen = new Set();
  for (const item of rawPresets) {
    if (!item || typeof item !== "object") {
      continue;
    }
    const label = String(item.label ?? "").trim();
    const path = String(item.path ?? "").trim();
    if (!label || !path) {
      continue;
    }
    try {
      const validPath = validateDownloadDir(path);
      if (!validPath) {
        continue;
      }
      const id = String(item.id || `preset-${out.length + 1}`);
      if (seen.has(id)) {
        continue;
      }
      seen.add(id);
      out.push({ id, label: label.slice(0, 64), path: validPath });
    } catch {
      continue;
    }
  }
  return out;
}

export function sanitizeSettings(raw) {
  const src = raw && typeof raw === "object" ? raw : {};
  const mode = src.mode === "remote" ? "remote" : "local";
  const localUseNativeHost = src.localUseNativeHost !== false;
  const localTorrentFallback =
    src.localTorrentFallback === "url_scheme" ? "url_scheme" : "download";

  const rawRemote = src.remote && typeof src.remote === "object" ? src.remote : {};
  const remote = {
    url: typeof rawRemote.url === "string" ? rawRemote.url.trim() : "",
    username: typeof rawRemote.username === "string" ? rawRemote.username.trim() : "",
    rememberPassword: Boolean(rawRemote.rememberPassword),
    requirePtSafeMode: rawRemote.requirePtSafeMode !== false,
  };

  let defaultDownloadDir = "";
  if (typeof src.defaultDownloadDir === "string" && src.defaultDownloadDir.trim()) {
    try {
      defaultDownloadDir = validateDownloadDir(src.defaultDownloadDir.trim()) || "";
    } catch {
      defaultDownloadDir = "";
    }
  }

  const defaultLabels = Array.isArray(src.defaultLabels)
    ? src.defaultLabels
        .map((x) => String(x ?? "").trim())
        .filter((x) => x.length > 0 && !/[\x00-\x1f\x7f]/.test(x))
        .slice(0, 20)
    : [];

  const approvedOrigins = Array.isArray(src.approvedOrigins)
    ? Array.from(
        new Set(
          src.approvedOrigins
            .map((item) => normalizeOrigin(item))
            .filter((item) => Boolean(item))
        )
      )
    : [];

  return {
    mode,
    localUseNativeHost,
    localTorrentFallback,
    remote,
    downloadDirPresets: sanitizePresets(src.downloadDirPresets),
    defaultDownloadDir,
    defaultPaused: Boolean(src.defaultPaused),
    defaultLabels,
    approvedOrigins,
    interceptLeftClick: Boolean(src.interceptLeftClick),
    showDuplicateBadges: Boolean(src.showDuplicateBadges),
  };
}

export async function loadSettings(apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (!api?.storage?.local) {
    return sanitizeSettings(DEFAULT_SETTINGS);
  }
  const result = await api.storage.local.get(SETTINGS_KEY);
  return sanitizeSettings(result?.[SETTINGS_KEY]);
}

export async function clearRemotePassword(apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (api?.storage?.session) {
    await api.storage.session.remove(REMOTE_PASSWORD_KEY);
  }
  if (api?.storage?.local) {
    await api.storage.local.remove(REMOTE_PASSWORD_KEY);
  }
}

function extractOrigin(rawUrl) {
  const input = String(rawUrl ?? "").trim();
  if (!input) {
    return "";
  }
  try {
    return new URL(input).origin;
  } catch {
    return "";
  }
}

export async function saveSettings(nextSettings, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  const prevSettings = await loadSettings(api);
  const sanitized = sanitizeSettings(nextSettings);
  const prevOrigin = extractOrigin(prevSettings?.remote?.url);
  const nextOrigin = extractOrigin(sanitized?.remote?.url);

  if (sanitized.mode === "local" || (prevOrigin && prevOrigin !== nextOrigin)) {
    await clearRemotePassword(api);
  } else if (!sanitized.remote.rememberPassword && api?.storage?.local) {
    await api.storage.local.remove(REMOTE_PASSWORD_KEY);
  }

  if (api?.storage?.local) {
    await api.storage.local.set({ [SETTINGS_KEY]: sanitized });
  }
  return sanitized;
}

export async function loadRemotePassword(apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  const settings = await loadSettings(api);
  if (settings.mode !== "remote") {
    return "";
  }
  if (api?.storage?.session) {
    const sessionRes = await api.storage.session.get(REMOTE_PASSWORD_KEY);
    if (typeof sessionRes?.[REMOTE_PASSWORD_KEY] === "string" && sessionRes[REMOTE_PASSWORD_KEY]) {
      return sessionRes[REMOTE_PASSWORD_KEY];
    }
  }
  if (settings.remote.rememberPassword && api?.storage?.local) {
    const localRes = await api.storage.local.get(REMOTE_PASSWORD_KEY);
    if (typeof localRes?.[REMOTE_PASSWORD_KEY] === "string") {
      return localRes[REMOTE_PASSWORD_KEY];
    }
  }
  return "";
}

export async function saveRemotePassword(password, remember = false, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  const settings = await loadSettings(api);
  if (settings.mode !== "remote") {
    await clearRemotePassword(api);
    throw new Error("Remote credentials cannot be stored while Mode 1 (Local) is active");
  }
  const value = String(password ?? "");
  if (!value) {
    await clearRemotePassword(api);
    return;
  }
  if (api?.storage?.session) {
    await api.storage.session.set({ [REMOTE_PASSWORD_KEY]: value });
  }
  if (api?.storage?.local) {
    if (remember) {
      await api.storage.local.set({ [REMOTE_PASSWORD_KEY]: value });
    } else {
      await api.storage.local.remove(REMOTE_PASSWORD_KEY);
    }
  }
}

export async function saveLastStatus(status, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (!api?.storage?.session) {
    return;
  }
  await api.storage.session.set({
    [LAST_STATUS_KEY]: {
      ok: Boolean(status?.ok),
      summary: String(status?.summary ?? ""),
      timestamp: Date.now(),
    },
  });
}

export async function loadLastStatus(apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (!api?.storage?.session) {
    return null;
  }
  const res = await api.storage.session.get(LAST_STATUS_KEY);
  return res?.[LAST_STATUS_KEY] || null;
}
