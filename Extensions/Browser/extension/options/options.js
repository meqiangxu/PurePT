import { getBrowserApi, sendRuntimeMessage } from "../src/browser-api.js";
import { validateDownloadDir } from "../src/purept-url.js";
import { redactSensitiveText } from "../src/redactor.js";
import {
  clearRemotePassword,
  loadRemotePassword,
  loadSettings,
  normalizeOrigin,
  originToMatchPattern,
  sanitizeSettings,
  saveRemotePassword,
  saveSettings,
} from "../src/storage.js";
import { validateRemoteServerUrl } from "../src/transmission-rpc.js";

const api = getBrowserApi();

const modeRadios = document.querySelectorAll('input[name="mode"]');
const localSection = document.getElementById("localSection");
const remoteSection = document.getElementById("remoteSection");

const localUseNativeHost = document.getElementById("localUseNativeHost");
const localTorrentFallback = document.getElementById("localTorrentFallback");
const grantNativeBtn = document.getElementById("grantNativeBtn");
const grantDownloadsBtn = document.getElementById("grantDownloadsBtn");
const testNativeBtn = document.getElementById("testNativeBtn");
const nativeStatus = document.getElementById("nativeStatus");

const remoteUrl = document.getElementById("remoteUrl");
const remoteUsername = document.getElementById("remoteUsername");
const remotePassword = document.getElementById("remotePassword");
const rememberPassword = document.getElementById("rememberPassword");
const requirePtSafeMode = document.getElementById("requirePtSafeMode");
const testRemoteBtn = document.getElementById("testRemoteBtn");
const clearPasswordBtn = document.getElementById("clearPasswordBtn");
const remoteStatus = document.getElementById("remoteStatus");

const defaultDownloadDir = document.getElementById("defaultDownloadDir");
const defaultLabels = document.getElementById("defaultLabels");
const defaultPaused = document.getElementById("defaultPaused");
const presetsList = document.getElementById("presetsList");
const newPresetLabel = document.getElementById("newPresetLabel");
const newPresetPath = document.getElementById("newPresetPath");
const addPresetBtn = document.getElementById("addPresetBtn");

const interceptLeftClick = document.getElementById("interceptLeftClick");
const showDuplicateBadges = document.getElementById("showDuplicateBadges");
const approvedSitesList = document.getElementById("approvedSitesList");

const saveStatus = document.getElementById("saveStatus");
const saveBtn = document.getElementById("saveBtn");

let currentPresets = [];
let currentOrigins = [];
let originsVersion = 0;

function showInlineStatus(el, text, ok = true) {
  el.hidden = false;
  el.className = `inline-status ${ok ? "ok" : "err"}`;
  el.textContent = redactSensitiveText(text);
}

function getSelectedMode() {
  for (const radio of modeRadios) {
    if (radio.checked) {
      return radio.value;
    }
  }
  return "local";
}

function updateModeVisibility() {
  const mode = getSelectedMode();
  localSection.hidden = mode !== "local";
  remoteSection.hidden = mode !== "remote";
}

function sendMessage(payload) {
  return sendRuntimeMessage(payload, api);
}

function renderPresets() {
  presetsList.replaceChildren();
  if (currentPresets.length === 0) {
    const empty = document.createElement("div");
    empty.className = "subtitle";
    empty.textContent = "No directory presets configured.";
    presetsList.appendChild(empty);
    return;
  }
  for (const preset of currentPresets) {
    const row = document.createElement("div");
    row.className = "list-item";

    const label = document.createElement("span");
    label.textContent = `${preset.label} — ${preset.path}`;

    const removeBtn = document.createElement("button");
    removeBtn.type = "button";
    removeBtn.className = "btn-secondary";
    removeBtn.textContent = "Remove";
    removeBtn.addEventListener("click", () => {
      currentPresets = currentPresets.filter((p) => p.id !== preset.id);
      renderPresets();
    });

    row.appendChild(label);
    row.appendChild(removeBtn);
    presetsList.appendChild(row);
  }
}

function renderApprovedSites() {
  approvedSitesList.replaceChildren();
  if (currentOrigins.length === 0) {
    const empty = document.createElement("div");
    empty.className = "subtitle";
    empty.textContent = "No sites approved yet. Use the toolbar popup on a site to enable.";
    approvedSitesList.appendChild(empty);
    return;
  }
  for (const origin of currentOrigins) {
    const row = document.createElement("div");
    row.className = "list-item";

    const text = document.createElement("span");
    text.textContent = origin;

    const removeBtn = document.createElement("button");
    removeBtn.type = "button";
    removeBtn.className = "btn-secondary";
    removeBtn.textContent = "Revoke";
    removeBtn.addEventListener("click", async () => {
      const res = await sendMessage({
        type: "set_site_approval",
        origin,
        approved: false,
      });
      if (res?.ok) {
        currentOrigins = currentOrigins.filter((o) => o !== origin);
        renderApprovedSites();
      }
    });

    row.appendChild(text);
    row.appendChild(removeBtn);
    approvedSitesList.appendChild(row);
  }
}

function handleStorageChange(changes, areaName) {
  if (areaName !== "local" || !changes?.pureptSettings) {
    return;
  }
  originsVersion += 1;
  const nextSettings = sanitizeSettings(changes.pureptSettings.newValue);
  currentOrigins = [...nextSettings.approvedOrigins];
  renderApprovedSites();
}

async function init() {
  if (api?.storage?.onChanged?.addListener) {
    api.storage.onChanged.addListener(handleStorageChange);
  }
  const initialOriginsVersion = originsVersion;
  const settings = await loadSettings(api);
  for (const radio of modeRadios) {
    radio.checked = radio.value === settings.mode;
    radio.addEventListener("change", updateModeVisibility);
  }
  updateModeVisibility();

  localUseNativeHost.checked = settings.localUseNativeHost;
  localTorrentFallback.value = settings.localTorrentFallback;

  remoteUrl.value = settings.remote.url;
  remoteUsername.value = settings.remote.username;
  rememberPassword.checked = settings.remote.rememberPassword;
  requirePtSafeMode.checked = settings.remote.requirePtSafeMode;

  defaultDownloadDir.value = settings.defaultDownloadDir;
  defaultLabels.value = (settings.defaultLabels || []).join(", ");
  defaultPaused.checked = settings.defaultPaused;

  currentPresets = [...(settings.downloadDirPresets || [])];
  if (originsVersion === initialOriginsVersion) {
    currentOrigins = [...(settings.approvedOrigins || [])];
  }
  interceptLeftClick.checked = settings.interceptLeftClick;
  showDuplicateBadges.checked = settings.showDuplicateBadges;

  renderPresets();
  renderApprovedSites();
}

addPresetBtn.addEventListener("click", () => {
  const label = newPresetLabel.value.trim();
  const path = newPresetPath.value.trim();
  if (!label || !path) {
    showInlineStatus(saveStatus, "Preset label and POSIX path are required", false);
    return;
  }
  try {
    const validPath = validateDownloadDir(path);
    currentPresets.push({
      id: `preset-${Date.now()}`,
      label,
      path: validPath,
    });
    newPresetLabel.value = "";
    newPresetPath.value = "";
    renderPresets();
  } catch (err) {
    showInlineStatus(saveStatus, err.message, false);
  }
});

grantNativeBtn.addEventListener("click", async () => {
  if (!api?.permissions?.request) {
    return;
  }
  const granted = await api.permissions.request({ permissions: ["nativeMessaging"] });
  showInlineStatus(
    nativeStatus,
    granted ? "Native Messaging permission granted" : "Native Messaging permission denied",
    granted
  );
});

grantDownloadsBtn.addEventListener("click", async () => {
  if (!api?.permissions?.request) {
    return;
  }
  const granted = await api.permissions.request({ permissions: ["downloads"] });
  showInlineStatus(
    nativeStatus,
    granted ? "Downloads permission granted" : "Downloads permission denied",
    granted
  );
});

testNativeBtn.addEventListener("click", async () => {
  const res = await sendMessage({ type: "test_native_host" });
  if (res?.ok) {
    showInlineStatus(
      nativeStatus,
      `Native Host OK (protocol v${res.data?.protocolVersion ?? 1}, PurePT installed: ${Boolean(res.data?.appInstalled)})`,
      true
    );
  } else {
    showInlineStatus(nativeStatus, res?.message || "Native Host unreachable", false);
  }
});

testRemoteBtn.addEventListener("click", async () => {
  try {
    const validUrl = validateRemoteServerUrl(remoteUrl.value.trim());
    const pattern = originToMatchPattern(validUrl);
    if (pattern && api?.permissions?.request) {
      const granted = await api.permissions.request({ origins: [pattern] });
      if (!granted) {
        showInlineStatus(remoteStatus, "Host permission for remote server was denied", false);
        return;
      }
    }
    const res = await sendMessage({
      type: "test_remote_rpc",
      url: validUrl,
      username: remoteUsername.value.trim(),
      password: remotePassword.value,
    });
    if (res?.ok) {
      const ptSafe = res.info?.ptSafe?.isPtSafe ? "PT Safe" : "WARNING: DHT/PEX/LPD enabled";
      showInlineStatus(
        remoteStatus,
        `Connected (Transmission ${res.info?.version || "unknown"}, ${ptSafe})`,
        true
      );
    } else {
      showInlineStatus(remoteStatus, res?.message || "Remote connection failed", false);
    }
  } catch (err) {
    showInlineStatus(remoteStatus, err.message, false);
  }
});

clearPasswordBtn.addEventListener("click", async () => {
  await clearRemotePassword(api);
  remotePassword.value = "";
  showInlineStatus(remoteStatus, "Remote password cleared from storage", true);
});

saveBtn.addEventListener("click", async () => {
  try {
    const mode = getSelectedMode();
    const validDefaultDir = defaultDownloadDir.value.trim()
      ? validateDownloadDir(defaultDownloadDir.value.trim()) || ""
      : "";

    let validatedRemoteUrl = remoteUrl.value.trim();
    if (mode === "remote" && validatedRemoteUrl) {
      validatedRemoteUrl = validateRemoteServerUrl(validatedRemoteUrl);
      const pattern = originToMatchPattern(validatedRemoteUrl);
      if (pattern && api?.permissions?.request) {
        await api.permissions.request({ origins: [pattern] });
      }
    } else if (mode === "remote" && remotePassword.value) {
      throw new Error("Remote server URL is required to save a password");
    }

    const labels = defaultLabels.value
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);

    const latestSettings = await loadSettings(api);
    const prevRemoteOrigin = normalizeOrigin(latestSettings.remote.url);
    const nextRemoteOrigin = normalizeOrigin(validatedRemoteUrl);
    const saveOriginsVersion = originsVersion;
    const saved = await saveSettings(
      {
        mode,
        localUseNativeHost: localUseNativeHost.checked,
        localTorrentFallback: localTorrentFallback.value,
        remote: {
          url: validatedRemoteUrl,
          username: remoteUsername.value.trim(),
          rememberPassword: rememberPassword.checked,
          requirePtSafeMode: requirePtSafeMode.checked,
        },
        downloadDirPresets: currentPresets,
        defaultDownloadDir: validDefaultDir,
        defaultPaused: defaultPaused.checked,
        defaultLabels: labels,
        approvedOrigins: latestSettings.approvedOrigins,
        interceptLeftClick: interceptLeftClick.checked,
        showDuplicateBadges: showDuplicateBadges.checked,
      },
      api
    );

    if (originsVersion === saveOriginsVersion) {
      currentOrigins = [...saved.approvedOrigins];
      renderApprovedSites();
    }

    if (saved.mode === "remote") {
      if (!nextRemoteOrigin || prevRemoteOrigin !== nextRemoteOrigin) {
        await clearRemotePassword(api);
      }
      if (nextRemoteOrigin) {
        if (remotePassword.value) {
          await saveRemotePassword(remotePassword.value, saved.remote.rememberPassword, api);
          remotePassword.value = "";
        } else if (
          saved.remote.rememberPassword &&
          prevRemoteOrigin &&
          prevRemoteOrigin === nextRemoteOrigin
        ) {
          const existingPassword = await loadRemotePassword(api);
          if (existingPassword) {
            await saveRemotePassword(existingPassword, true, api);
          }
        }
      }
    }

    await sendMessage({ type: "sync_settings" });
    showInlineStatus(saveStatus, "Settings saved", true);
  } catch (err) {
    showInlineStatus(saveStatus, err.message, false);
  }
});

void init();
