/**
 * MV3 Service Worker: serialized contextMenus, dynamic per-site content scripts,
 * and runtime message routing.
 */

import { createContextMenu, getBrowserApi, removeAllContextMenus } from "./browser-api.js";
import { handoffLink, queryDuplicates, sendNativeHostMessage } from "./handoff.js";
import { buildPurePTActionUrl } from "./purept-url.js";
import { redactSensitiveText } from "./redactor.js";
import {
  loadRemotePassword,
  loadSettings,
  normalizeOrigin,
  originToMatchPattern,
  saveLastStatus,
  saveSettings,
} from "./storage.js";
import { TransmissionRpcClient, validateRemoteServerUrl } from "./transmission-rpc.js";

const CONTENT_SCRIPT_ID = "purept-site-companion";
export const CONTENT_SCRIPT_FILES = ["src/link-detector-core.js", "src/content.js"];
const MENU_PARENT_ID = "purept-send";
const MENU_DEFAULT_DIR_ID = "purept-send-default";
const MENU_PRESET_PREFIX = "purept-preset:";

let menuRebuildQueue = Promise.resolve();
let contentScriptSyncQueue = Promise.resolve();

/**
 * Rebuild context menus under a promise-chain mutex to avoid duplicate ID races.
 */
export function rebuildContextMenus(apiOverride = null) {
  menuRebuildQueue = menuRebuildQueue
    .then(async () => {
      const api = getBrowserApi(apiOverride);
      if (!api?.contextMenus) {
        return;
      }
      const settings = await loadSettings(api);
      await removeAllContextMenus(api);

      const presets = settings.downloadDirPresets || [];
      if (presets.length === 0) {
        await createContextMenu(
          {
            id: MENU_PARENT_ID,
            title: "Send to PurePT",
            contexts: ["link"],
          },
          api
        );
        return;
      }

      await createContextMenu(
        {
          id: MENU_PARENT_ID,
          title: "Send to PurePT",
          contexts: ["link"],
        },
        api
      );
      await createContextMenu(
        {
          id: MENU_DEFAULT_DIR_ID,
          parentId: MENU_PARENT_ID,
          title: "Default Directory",
          contexts: ["link"],
        },
        api
      );
      for (const preset of presets) {
        await createContextMenu(
          {
            id: `${MENU_PRESET_PREFIX}${preset.id}`,
            parentId: MENU_PARENT_ID,
            title: preset.label,
            contexts: ["link"],
          },
          api
        );
      }
    })
    .catch((err) => {
      console.warn(redactSensitiveText(`rebuildContextMenus error: ${err?.message || err}`));
    });

  return menuRebuildQueue;
}

/**
 * Register or unregister content.js strictly for user-approved origins with granted permissions.
 */
export function syncRegisteredContentScripts(settingsArg = null, apiOverride = null) {
  const run = contentScriptSyncQueue.then(async () => {
    const api = getBrowserApi(apiOverride);
    if (!api?.scripting) {
      return;
    }
    const settings = settingsArg || (await loadSettings(api));

    try {
      await api.scripting.unregisterContentScripts({ ids: [CONTENT_SCRIPT_ID] });
    } catch {
      // Ignore when not registered
    }

    if (!settings.interceptLeftClick && !settings.showDuplicateBadges) {
      return;
    }

    const permittedMatches = [];
    for (const origin of settings.approvedOrigins || []) {
      const pattern = originToMatchPattern(origin);
      if (!pattern) {
        continue;
      }
      try {
        const granted = await api.permissions.contains({ origins: [pattern] });
        if (granted) {
          permittedMatches.push(pattern);
        }
      } catch {
        continue;
      }
    }

    if (permittedMatches.length === 0) {
      return;
    }

    await api.scripting.registerContentScripts([
      {
        id: CONTENT_SCRIPT_ID,
        js: [...CONTENT_SCRIPT_FILES],
        matches: permittedMatches,
        runAt: "document_idle",
        persistAcrossSessions: true,
      },
    ]);
  });

  contentScriptSyncQueue = run.catch(() => {});
  return run;
}

async function handleContextMenuClick(info, api) {
  if (!info?.linkUrl) {
    return;
  }
  const settings = await loadSettings(api);
  let downloadDir = "";
  if (typeof info.menuItemId === "string" && info.menuItemId.startsWith(MENU_PRESET_PREFIX)) {
    const presetId = info.menuItemId.slice(MENU_PRESET_PREFIX.length);
    const preset = (settings.downloadDirPresets || []).find((p) => p.id === presetId);
    if (preset) {
      downloadDir = preset.path;
    }
  }

  const result = await handoffLink({
    linkUrl: info.linkUrl,
    downloadDir,
    settings,
    deps: { api },
  });

  await saveLastStatus(
    {
      ok: result.ok,
      summary: redactSensitiveText(result.message || (result.ok ? "Sent" : "Failed")),
    },
    api
  );
}

async function openPurePtAction(action, api) {
  const url = buildPurePTActionUrl(action);
  const settings = await loadSettings(api);
  if (settings.localUseNativeHost !== false && api?.permissions?.contains) {
    try {
      const granted = await api.permissions.contains({ permissions: ["nativeMessaging"] });
      if (granted) {
        const res = await sendNativeHostMessage({ action: "open_purept_url", url }, api);
        if (res?.ok) {
          return { ok: true };
        }
      }
    } catch {
      // Fall back to tabs.create
    }
  }
  const tab = await api.tabs.create({ url, active: false });
  if (tab?.id && api.tabs?.remove) {
    setTimeout(() => {
      Promise.resolve(api.tabs.remove(tab.id)).catch(() => {});
    }, 1500);
  }
  return { ok: true };
}

export function isExtensionPageSender(sender, api) {
  if (!sender || !api?.runtime?.getURL) {
    return false;
  }
  if (api.runtime.id && sender.id !== api.runtime.id) {
    return false;
  }
  if (sender.frameId !== undefined && sender.frameId !== 0) {
    return false;
  }
  const extOriginPrefix = api.runtime.getURL("");
  if (typeof sender.url !== "string" || !sender.url.startsWith(extOriginPrefix)) {
    return false;
  }
  if (sender.tab && typeof sender.tab.url === "string") {
    return sender.tab.url.startsWith(extOriginPrefix);
  }
  return true;
}

export async function handleMessage(message, sender, api, deps = {}) {
  if (sender?.id && api?.runtime?.id && sender.id !== api.runtime.id) {
    return { ok: false, errorCode: "unauthorized_sender", message: "Unauthorized sender" };
  }

  const fromExtensionPage = isExtensionPageSender(sender, api);
  const type = message?.type;

  if (!fromExtensionPage && type !== "handoff_link" && type !== "check_duplicates") {
    return {
      ok: false,
      errorCode: "unauthorized_sender",
      message: "Privileged action requires an extension page sender",
    };
  }

  const settings = await loadSettings(api);

  if (!fromExtensionPage) {
    const senderOrigin = normalizeOrigin(sender?.url);
    if (
      !senderOrigin ||
      (sender?.origin !== undefined && normalizeOrigin(sender.origin) !== senderOrigin) ||
      !settings.approvedOrigins.includes(senderOrigin)
    ) {
      return {
        ok: false,
        errorCode: "unauthorized_sender",
        message: "Site is not approved for PurePT Companion",
      };
    }
    if (api?.permissions?.contains) {
      const pattern = originToMatchPattern(senderOrigin);
      const granted = pattern
        ? await api.permissions.contains({ origins: [pattern] }).catch(() => false)
        : false;
      if (!granted) {
        return {
          ok: false,
          errorCode: "unauthorized_sender",
          message: "Site host permission is not granted",
        };
      }
    }
    if (type === "handoff_link" && !settings.interceptLeftClick) {
      return {
        ok: false,
        errorCode: "left_click_disabled",
        message: "Left-click interception is disabled",
      };
    }
  }

  switch (type) {
    case "handoff_link": {
      const res = await handoffLink({
        linkUrl: message.linkUrl,
        modeOverride: fromExtensionPage ? message.modeOverride || null : null,
        downloadDir: fromExtensionPage ? message.downloadDir || "" : "",
        paused: fromExtensionPage && typeof message.paused === "boolean" ? message.paused : null,
        labels: fromExtensionPage && Array.isArray(message.labels) ? message.labels : null,
        settings,
        deps: { api, ...deps },
      });
      await saveLastStatus(
        {
          ok: res.ok,
          summary: redactSensitiveText(res.message || (res.ok ? "Sent" : "Failed")),
        },
        api
      );
      return res;
    }

    case "open_purept_action": {
      try {
        return await openPurePtAction(message.action || "open", api);
      } catch (err) {
        return { ok: false, message: redactSensitiveText(err?.message || String(err)) };
      }
    }

    case "check_duplicates": {
      return queryDuplicates({
        hashes: message.hashes,
        settings,
        deps: { api, ...deps },
      });
    }

    case "test_native_host": {
      try {
        const res = await sendNativeHostMessage({ action: "ping" }, api);
        return { ok: Boolean(res?.ok), data: res };
      } catch (err) {
        return { ok: false, message: redactSensitiveText(err?.message || String(err)) };
      }
    }

    case "test_remote_rpc": {
      try {
        const targetUrl = validateRemoteServerUrl(message.url || settings.remote.url);
        let sameOriginAsSaved = false;
        if (settings.remote.url) {
          try {
            const savedUrl = validateRemoteServerUrl(settings.remote.url);
            sameOriginAsSaved = new URL(targetUrl).origin === new URL(savedUrl).origin;
          } catch {
            sameOriginAsSaved = false;
          }
        }
        let password = typeof message.password === "string" ? message.password : "";
        if (!password && sameOriginAsSaved) {
          password = await loadRemotePassword(api);
        }
        const client = new TransmissionRpcClient({
          url: targetUrl,
          username: message.username ?? (sameOriginAsSaved ? settings.remote.username : ""),
          password,
          fetchImpl: deps.fetchImpl || null,
        });
        const info = await client.testConnection();
        return { ok: true, info };
      } catch (err) {
        return { ok: false, message: redactSensitiveText(err?.message || String(err)) };
      }
    }

    case "get_site_state": {
      const origin = normalizeOrigin(message.origin);
      if (!origin) {
        return { ok: false, supported: false };
      }
      const pattern = originToMatchPattern(origin);
      const hasHostPerm = pattern
        ? await api.permissions.contains({ origins: [pattern] }).catch(() => false)
        : false;
      return {
        ok: true,
        supported: true,
        origin,
        approved: settings.approvedOrigins.includes(origin) && hasHostPerm,
      };
    }

    case "set_site_approval": {
      const origin = normalizeOrigin(message.origin);
      if (!origin) {
        return { ok: false, message: "Only HTTPS (or loopback HTTP) sites can be approved" };
      }
      const approved = Boolean(message.approved);
      const nextOrigins = new Set(settings.approvedOrigins);
      if (approved) {
        nextOrigins.add(origin);
      } else {
        nextOrigins.delete(origin);
        const pattern = originToMatchPattern(origin);
        if (pattern && api.permissions?.remove) {
          await api.permissions.remove({ origins: [pattern] }).catch(() => {});
        }
      }
      const updated = await saveSettings(
        { ...settings, approvedOrigins: Array.from(nextOrigins) },
        api
      );
      await syncRegisteredContentScripts(updated, api);
      return { ok: true, approved };
    }

    case "sync_settings": {
      await rebuildContextMenus(api);
      await syncRegisteredContentScripts(settings, api);
      return { ok: true };
    }

    default:
      return { ok: false, errorCode: "unknown_message", message: "Unknown message type" };
  }
}

const api = getBrowserApi();
if (api?.runtime) {
  api.runtime.onInstalled?.addListener(() => {
    void rebuildContextMenus(api);
    void syncRegisteredContentScripts(null, api);
  });

  api.runtime.onStartup?.addListener(() => {
    void rebuildContextMenus(api);
    void syncRegisteredContentScripts(null, api);
  });

  api.storage?.onChanged?.addListener((changes, areaName) => {
    if (areaName === "local" && changes?.pureptSettings) {
      void rebuildContextMenus(api);
      void syncRegisteredContentScripts(null, api);
    }
  });

  api.contextMenus?.onClicked?.addListener((info) => {
    void handleContextMenuClick(info, api);
  });

  api.runtime.onMessage?.addListener((message, sender, sendResponse) => {
    handleMessage(message, sender, api)
      .then((res) => sendResponse(res))
      .catch((err) => {
        sendResponse({
          ok: false,
          message: redactSensitiveText(err?.message || String(err)),
        });
      });
    return true;
  });
}
