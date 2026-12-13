import { getBrowserApi } from "../src/browser-api.js";
import { redactSensitiveText } from "../src/redactor.js";
import {
  loadLastStatus,
  loadSettings,
  normalizeOrigin,
  originToMatchPattern,
} from "../src/storage.js";

const api = getBrowserApi();

const modeBadge = document.getElementById("modeBadge");
const openOptionsBtn = document.getElementById("openOptionsBtn");
const siteOriginEl = document.getElementById("siteOrigin");
const toggleSiteBtn = document.getElementById("toggleSiteBtn");
const quickUrlInput = document.getElementById("quickUrl");
const presetSelect = document.getElementById("presetSelect");
const labelsInput = document.getElementById("labelsInput");
const pausedCheck = document.getElementById("pausedCheck");
const sendBtn = document.getElementById("sendBtn");
const openAppBtn = document.getElementById("openAppBtn");
const createTorrentBtn = document.getElementById("createTorrentBtn");
const statusBar = document.getElementById("statusBar");

let currentOrigin = null;
let siteApproved = false;

function showStatus(text, ok = true) {
  statusBar.hidden = false;
  statusBar.className = `status-bar ${ok ? "ok" : "err"}`;
  statusBar.textContent = redactSensitiveText(text);
}

function sendMessage(payload) {
  return new Promise((resolve) => {
    api.runtime.sendMessage(payload, (response) => {
      if (api.runtime?.lastError) {
        resolve({ ok: false, message: api.runtime.lastError.message });
        return;
      }
      resolve(response || { ok: false, message: "No response" });
    });
  });
}

async function init() {
  const settings = await loadSettings(api);
  modeBadge.textContent =
    settings.mode === "remote" ? "Mode 2: Remote Transmission RPC" : "Mode 1: Local PurePT";

  pausedCheck.checked = Boolean(settings.defaultPaused);
  if (settings.defaultLabels?.length) {
    labelsInput.value = settings.defaultLabels.join(", ");
  }

  for (const preset of settings.downloadDirPresets || []) {
    const opt = document.createElement("option");
    opt.value = preset.path;
    opt.textContent = preset.label;
    presetSelect.appendChild(opt);
  }

  const lastStatus = await loadLastStatus(api);
  if (lastStatus?.summary) {
    showStatus(lastStatus.summary, lastStatus.ok);
  }

  if (api?.tabs?.query) {
    const tabs = await api.tabs.query({ active: true, currentWindow: true });
    const activeUrl = tabs?.[0]?.url || "";
    currentOrigin = normalizeOrigin(activeUrl);
    if (currentOrigin) {
      siteOriginEl.textContent = currentOrigin;
      const state = await sendMessage({ type: "get_site_state", origin: currentOrigin });
      siteApproved = Boolean(state?.approved);
      toggleSiteBtn.disabled = false;
      toggleSiteBtn.textContent = siteApproved ? "Disable on Site" : "Enable on Site";
    } else {
      siteOriginEl.textContent = "Not an HTTPS/loopback page";
      toggleSiteBtn.disabled = true;
    }
  }
}

toggleSiteBtn.addEventListener("click", async () => {
  if (!currentOrigin) {
    return;
  }
  const nextApproved = !siteApproved;
  if (nextApproved) {
    const pattern = originToMatchPattern(currentOrigin);
    if (pattern && api?.permissions?.request) {
      const granted = await api.permissions.request({ origins: [pattern] });
      if (!granted) {
        showStatus("Site permission was not granted", false);
        return;
      }
    }
  }
  const res = await sendMessage({
    type: "set_site_approval",
    origin: currentOrigin,
    approved: nextApproved,
  });
  if (res?.ok) {
    siteApproved = Boolean(res.approved);
    toggleSiteBtn.textContent = siteApproved ? "Disable on Site" : "Enable on Site";
    showStatus(siteApproved ? `Enabled on ${currentOrigin}` : `Disabled on ${currentOrigin}`, true);
  } else {
    showStatus(res?.message || "Failed to update site approval", false);
  }
});

sendBtn.addEventListener("click", async () => {
  const linkUrl = quickUrlInput.value.trim();
  if (!linkUrl) {
    showStatus("Enter a magnet: or .torrent URL first", false);
    return;
  }
  sendBtn.disabled = true;
  const labels = labelsInput.value
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);

  const res = await sendMessage({
    type: "handoff_link",
    linkUrl,
    downloadDir: presetSelect.value || "",
    paused: pausedCheck.checked,
    labels,
  });
  sendBtn.disabled = false;
  if (res?.ok) {
    quickUrlInput.value = "";
    showStatus(res.message || "Sent to PurePT", true);
  } else {
    showStatus(res?.message || "Failed to send link", false);
  }
});

openAppBtn.addEventListener("click", async () => {
  const res = await sendMessage({ type: "open_purept_action", action: "open" });
  if (!res?.ok) {
    showStatus(res?.message || "Failed to open PurePT", false);
  }
});

createTorrentBtn.addEventListener("click", async () => {
  const res = await sendMessage({ type: "open_purept_action", action: "create" });
  if (!res?.ok) {
    showStatus(res?.message || "Failed to open Create Torrent", false);
  }
});

openOptionsBtn.addEventListener("click", () => {
  api.runtime.openOptionsPage();
});

void init();
