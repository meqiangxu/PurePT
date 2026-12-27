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

  const detector = globalThis[Symbol.for("purept.linkDetector")];

  if (!api?.storage?.local || !api?.runtime?.sendMessage || !detector) {
    return;
  }

  const MAX_DUPLICATE_CHECK_HASHES = 200;
  const TORRENT_STATUS_SEED = 6;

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

  function collectMagnetAnchors(root) {
    const anchors = root.querySelectorAll("a[href]");
    const hashes = [];
    const anchorsByHash = new Map();
    for (const anchor of anchors) {
      if (anchor.querySelector('[data-purept-badge="1"]')) {
        continue;
      }
      const hash = detector.extractMagnetInfoHash(anchor.getAttribute("href"));
      if (!hash) {
        continue;
      }
      let group = anchorsByHash.get(hash);
      if (!group) {
        if (hashes.length >= MAX_DUPLICATE_CHECK_HASHES) {
          continue;
        }
        group = [];
        anchorsByHash.set(hash, group);
        hashes.push(hash);
      }
      group.push(anchor);
    }
    return { hashes, anchorsByHash };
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
    badge.textContent =
      info?.status === TORRENT_STATUS_SEED ? " [PurePT: Seeding]" : " [PurePT: Added]";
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

    const anchors = document.querySelectorAll("a[href]");
    for (const anchor of anchors) {
      if (anchor.querySelector('[data-purept-badge="1"]')) {
        continue;
      }
      const hash = detector.extractMagnetInfoHash(anchor.getAttribute("href"));
      if (!hash || !matches[hash]) {
        continue;
      }
      appendBadge(anchor, matches[hash]);
    }
  }

  let siteApproved = false;
  let activeInterceptLeftClick = false;
  let activeShowDuplicateBadges = false;
  let clickListenerAttached = false;
  let duplicateCheckStarted = false;
  let duplicateCheckGeneration = 0;
  let stateVersion = 0;

  function removeDuplicateBadges() {
    const badges = document.querySelectorAll('[data-purept-badge="1"]');
    for (const badge of badges) {
      badge.remove();
    }
  }

  function handleClick(event) {
    if (!siteApproved || !activeInterceptLeftClick) {
      return;
    }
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
    const classified = detector.classifyTorrentLink(rawHref, window.location.href);
    if (!classified) {
      return;
    }
    event.preventDefault();

    void sendRuntimeMessage({ type: "handoff_link", linkUrl: classified.url }).then((res) => {
      if (res?.ok) {
        showToast(res.message || "Sent to PurePT", false);
      } else {
        showToast(res?.message || "PurePT handoff failed", true);
      }
    });
  }

  function attachClickListener() {
    if (clickListenerAttached) {
      return;
    }
    document.addEventListener("click", handleClick, true);
    clickListenerAttached = true;
  }

  function detachClickListener() {
    if (!clickListenerAttached) {
      return;
    }
    document.removeEventListener("click", handleClick, true);
    clickListenerAttached = false;
  }

  function runDuplicateCheck() {
    const { hashes, anchorsByHash } = collectMagnetAnchors(document);
    if (hashes.length === 0) {
      return;
    }
    const runGeneration = duplicateCheckGeneration;
    void sendRuntimeMessage({ type: "check_duplicates", hashes }).then((res) => {
      if (!siteApproved || !activeShowDuplicateBadges || runGeneration !== duplicateCheckGeneration) {
        return;
      }
      if (res?.ok && res.matches) {
        applyDuplicateBadges(res.matches, anchorsByHash);
      }
    });
  }

  function applySettings(settings) {
    const approved =
      Boolean(settings) &&
      Array.isArray(settings.approvedOrigins) &&
      settings.approvedOrigins.includes(window.location.origin);

    siteApproved = approved;
    activeInterceptLeftClick = approved && Boolean(settings.interceptLeftClick);
    activeShowDuplicateBadges = approved && Boolean(settings.showDuplicateBadges);

    if (activeInterceptLeftClick) {
      attachClickListener();
    } else {
      detachClickListener();
    }

    if (activeShowDuplicateBadges) {
      if (!duplicateCheckStarted) {
        duplicateCheckStarted = true;
        runDuplicateCheck();
      }
    } else {
      duplicateCheckGeneration += 1;
      duplicateCheckStarted = false;
      removeDuplicateBadges();
    }
  }

  function handleStorageChange(changes, areaName) {
    if (areaName !== "local" || !changes?.pureptSettings) {
      return;
    }
    stateVersion += 1;
    applySettings(changes.pureptSettings.newValue);
  }

  async function init() {
    if (api.storage?.onChanged?.addListener) {
      api.storage.onChanged.addListener(handleStorageChange);
    }
    const initialVersion = stateVersion;
    const data = await api.storage.local.get("pureptSettings");
    if (stateVersion !== initialVersion) {
      return;
    }
    applySettings(data?.pureptSettings);
  }

  void init();
})();
