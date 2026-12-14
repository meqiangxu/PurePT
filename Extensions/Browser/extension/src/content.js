/**
 * Per-site content script, injected ONLY on user-approved origins.
 * Provides optional left-click magnet/.torrent interception and optional magnet duplicate badges.
 * Uses textContent and DOM element creation only.
 */

(() => {
  const api =
    typeof globalThis.browser !== "undefined" && globalThis.browser?.runtime
      ? globalThis.browser
      : typeof globalThis.chrome !== "undefined" && globalThis.chrome?.runtime
        ? globalThis.chrome
        : null;

  if (!api?.storage?.local || !api?.runtime?.sendMessage) {
    return;
  }

  function sendRuntimeMessage(payload) {
    const isPromiseNs = typeof globalThis.browser !== "undefined" && api === globalThis.browser;
    if (isPromiseNs) {
      return Promise.resolve(api.runtime.sendMessage(payload)).then(
        (response) => response || { ok: false, message: "No response" },
        (error) => ({ ok: false, message: error?.message || String(error) })
      );
    }
    return new Promise((resolve) => {
      let settled = false;
      const finish = (value) => {
        if (settled) {
          return;
        }
        settled = true;
        resolve(value);
      };
      try {
        const maybePromise = api.runtime.sendMessage(payload, (response) => {
          if (api.runtime?.lastError) {
            finish({ ok: false, message: api.runtime.lastError.message || "Extension error" });
            return;
          }
          finish(response || { ok: false, message: "No response" });
        });
        if (maybePromise && typeof maybePromise.then === "function") {
          maybePromise.then(
            (response) => finish(response || { ok: false, message: "No response" }),
            (error) => finish({ ok: false, message: error?.message || String(error) })
          );
        }
      } catch (error) {
        finish({ ok: false, message: error?.message || String(error) });
      }
    });
  }

  const BASE32_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

  function normalizeBtih(raw) {
    const trimmed = String(raw || "").trim();
    if (/^[a-fA-F0-9]{40}$/.test(trimmed)) {
      return trimmed.toLowerCase();
    }
    if (/^[A-Za-z2-7]{32}$/.test(trimmed)) {
      const upper = trimmed.toUpperCase();
      let bits = 0;
      let value = 0;
      let hex = "";
      for (let i = 0; i < upper.length; i += 1) {
        const idx = BASE32_ALPHABET.indexOf(upper[i]);
        if (idx === -1) {
          return null;
        }
        value = (value << 5) | idx;
        bits += 5;
        while (bits >= 4) {
          bits -= 4;
          hex += ((value >> bits) & 0x0f).toString(16);
        }
      }
      return hex.length === 40 ? hex : null;
    }
    return null;
  }

  function extractMagnetHash(href) {
    const raw = String(href || "");
    if (!raw.toLowerCase().startsWith("magnet:?")) {
      return null;
    }
    try {
      const params = new URLSearchParams(raw.slice("magnet:?".length));
      for (const xt of params.getAll("xt")) {
        const m = /^urn:btih:([a-zA-Z0-9]+)$/i.exec(xt.trim());
        if (m) {
          const hex = normalizeBtih(m[1]);
          if (hex) {
            return hex;
          }
        }
      }
    } catch {
      return null;
    }
    return null;
  }

  function isCandidateLink(rawHref) {
    const raw = String(rawHref || "").trim();
    if (!raw) {
      return false;
    }
    const lower = raw.toLowerCase();
    if (
      lower.startsWith("javascript:") ||
      lower.startsWith("data:") ||
      lower.startsWith("file:") ||
      lower.startsWith("blob:")
    ) {
      return false;
    }
    if (lower.startsWith("magnet:?")) {
      return true;
    }
    try {
      const parsed = new URL(raw, window.location.href);
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
        return false;
      }
      const p = parsed.pathname.toLowerCase();
      if (p.endsWith(".torrent")) {
        return true;
      }
      if (p.endsWith("/download.php") && (parsed.searchParams.has("id") || parsed.searchParams.has("torrent"))) {
        return true;
      }
      if (
        (p.endsWith("/torrents.php") || p.endsWith("/details.php")) &&
        parsed.searchParams.get("action") === "download"
      ) {
        return true;
      }
      if (p.includes("/download/") && (p.includes("torrent") || parsed.search.toLowerCase().includes("torrent"))) {
        return true;
      }
    } catch {
      return false;
    }
    return false;
  }

  function showToast(message, isError = false) {
    const existing = document.getElementById("purept-companion-toast-host");
    if (existing) {
      existing.remove();
    }
    const host = document.createElement("div");
    host.id = "purept-companion-toast-host";
    host.style.position = "fixed";
    host.style.right = "16px";
    host.style.bottom = "16px";
    host.style.zIndex = "2147483647";

    const shadow = host.attachShadow({ mode: "closed" });
    const box = document.createElement("div");
    box.textContent = message;
    box.style.padding = "10px 14px";
    box.style.borderRadius = "8px";
    box.style.fontFamily = "-apple-system, BlinkMacSystemFont, sans-serif";
    box.style.fontSize = "12px";
    box.style.fontWeight = "500";
    box.style.color = "#ffffff";
    box.style.background = isError ? "#c9342d" : "#1d6fe8";
    box.style.boxShadow = "0 4px 16px rgba(0, 0, 0, 0.28)";
    shadow.appendChild(box);
    document.documentElement.appendChild(host);

    setTimeout(() => {
      host.remove();
    }, 3200);
  }

  function appendBadge(anchor, info) {
    if (anchor.querySelector('[data-purept-badge="1"]')) {
      return;
    }
    const badge = document.createElement("span");
    badge.setAttribute("data-purept-badge", "1");
    badge.textContent = info.percentDone >= 1 ? " [PurePT: Seeding]" : " [PurePT: Added]";
    badge.style.marginLeft = "4px";
    badge.style.padding = "1px 5px";
    badge.style.borderRadius = "4px";
    badge.style.fontSize = "11px";
    badge.style.fontWeight = "600";
    badge.style.background = "#1d6fe8";
    badge.style.color = "#ffffff";
    anchor.appendChild(badge);
  }

  function applyDuplicateBadges(matches, anchorsByHash) {
    if (anchorsByHash instanceof Map) {
      for (const [hash, info] of Object.entries(matches)) {
        const matchedAnchors = anchorsByHash.get(hash);
        if (!matchedAnchors) {
          continue;
        }
        for (const anchor of matchedAnchors) {
          appendBadge(anchor, info);
        }
      }
      return;
    }

    const anchors = document.querySelectorAll('a[href^="magnet:"], a[href^="MAGNET:"]');
    for (const anchor of anchors) {
      if (anchor.querySelector('[data-purept-badge="1"]')) {
        continue;
      }
      const hash = extractMagnetHash(anchor.getAttribute("href"));
      if (!hash || !matches[hash]) {
        continue;
      }
      appendBadge(anchor, matches[hash]);
    }
  }

  async function init() {
    const data = await api.storage.local.get("pureptSettings");
    const settings = data?.pureptSettings;
    if (!settings || !Array.isArray(settings.approvedOrigins)) {
      return;
    }
    if (!settings.approvedOrigins.includes(window.location.origin)) {
      return;
    }

    if (settings.interceptLeftClick) {
      document.addEventListener(
        "click",
        (event) => {
          if (event.defaultPrevented || event.button !== 0) {
            return;
          }
          if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
            return;
          }
          const target = event.target instanceof Element ? event.target.closest("a[href]") : null;
          if (!target) {
            return;
          }
          const rawHref = target.getAttribute("href");
          if (!isCandidateLink(rawHref)) {
            return;
          }
          event.preventDefault();
          const resolvedUrl = rawHref.toLowerCase().startsWith("magnet:?")
            ? rawHref
            : new URL(rawHref, window.location.href).toString();

          void sendRuntimeMessage({ type: "handoff_link", linkUrl: resolvedUrl }).then((res) => {
            if (res?.ok) {
              showToast(res.message || "Sent to PurePT", false);
            } else {
              showToast(res?.message || "PurePT handoff failed", true);
            }
          });
        },
        true
      );
    }

    if (settings.showDuplicateBadges) {
      const anchors = document.querySelectorAll('a[href^="magnet:"], a[href^="MAGNET:"]');
      const hashes = [];
      const anchorsByHash = new Map();
      for (const anchor of anchors) {
        if (anchor.querySelector('[data-purept-badge="1"]')) {
          continue;
        }
        const hash = extractMagnetHash(anchor.getAttribute("href"));
        if (!hash) {
          continue;
        }
        let group = anchorsByHash.get(hash);
        if (!group) {
          if (hashes.length >= 200) {
            continue;
          }
          group = [];
          anchorsByHash.set(hash, group);
          hashes.push(hash);
        }
        group.push(anchor);
      }
      if (hashes.length > 0) {
        void sendRuntimeMessage({ type: "check_duplicates", hashes }).then((res) => {
          if (res?.ok && res.matches) {
            applyDuplicateBadges(res.matches, anchorsByHash);
          }
        });
      }
    }
  }

  void init();
})();
