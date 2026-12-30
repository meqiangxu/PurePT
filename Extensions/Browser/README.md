# PurePT Browser Companion Extension

Lightweight, zero-dependency Manifest V3 browser companion for **Chrome / Edge / Brave / Arc** and **Safari (macOS 14+ / Safari 16.4+)**, aligned 1:1 with PurePT's `purept://` URL scheme (`#51`).

## Privacy & Least-Privilege Model

- **Zero broad host permissions at install:** `manifest.json` requests only `contextMenus`, `storage`, `activeTab`, and `scripting` at install on Chrome (`safari/manifest.safari.json` additionally includes `nativeMessaging` at install as required by Safari Web Extensions). No `<all_urls>`, `cookies`, `webRequest`, `history`, or `tabs`.
- **Per-site opt-in:** Left-click interception and duplicate badges are disabled by default and run only on origins you explicitly approve via the popup.
- **No passkey persistence:** Handed-off tracker URLs and passkeys are never stored in `storage.*`, never synced, and always redacted via `redactor.js`.
- **Mode 1 zero-credential guarantee:** Switching to Mode 1 (Local PurePT) or clicking **Clear Stored Password** immediately wipes both `storage.session` and `storage.local`.
- **Mode 2 password storage options:** Passwords are stored **session-only (`storage.session`) by default** and cleared on browser restart. Checking **"Remember password in local storage"** opts into `storage.local` persistence (never `storage.sync`).
- **Mode 2 cookie isolation:** `.torrent` files are fetched inside the browser (preserving tracker cookies) and pushed as `metainfo` bytes over HTTPS Transmission RPC (`redirect: "error"`, fail-closed PT Safe Mode check).

## Permissions & Configuration (`options.html`)

- **Optional Permissions (Chrome vs. Safari):** On Chrome (`extension/manifest.json`), `manifest.json` requests only `contextMenus`, `storage`, `activeTab`, and `scripting` at install; `nativeMessaging` and `downloads` are declared in `optional_permissions` and granted on-demand in `options.html` via **Grant Native Messaging Permission** and **Grant Downloads Permission** (with **Test Native Host** verification). On Safari (`safari/manifest.safari.json`), `nativeMessaging` is requested at install time (required by Safari Web Extensions), while `downloads` remains in `optional_permissions`.
- **Per-Origin Host Permissions:** `optional_host_permissions` (`https://*/*`, `http://localhost/*`, `http://127.0.0.1/*`) are requested strictly per-origin:
  - **Tracker sites:** Opt-in per origin via the toolbar popup (manage or revoke in `options.html` -> **Approved Sites**) for left-click interception and `[PurePT: Seeding/Added]` duplicate badges.
  - **Mode 2 remote server:** Requested for that server's single origin when clicking **Test Remote Connection** or **Save Settings**.
- **Context-Menu Directory Presets:** Configure **Defaults & Directory Presets** in `options.html` (label + validated absolute POSIX path without `..`, plus default download directory, default labels, and add-paused toggle) to add one-click right-click directory targets.

## Architecture

- **Mode 1 (Local PurePT, Default):**
  - `magnet:` links launch `purept://add?url=...` (via Native Messaging host if installed, or `tabs.create` fallback).
  - `.torrent` links are fetched in-browser, validated (bounded-depth bencode, `<= 16 MiB`, HTML rejection), and handed off via `com.purept.companion` Native Messaging host (or browser download / `purept://add` fallback).
  - Local duplicate checks (`companion-host.json` on Chrome / `SafariWebExtensionHandler.swift` on Safari) target **Transmission RPC only**.
- **Mode 2 (Remote Transmission RPC — Transmission-only):**
  - Supports **Transmission JSON-RPC only** (for qBittorrent servers, use **Mode 1** to hand off links to `PurePT.app`).
  - Enforces `https://` for non-loopback hosts (`http://` allowed only for `localhost`, `127.0.0.1`, `[::1]`).
  - Performs `session-get` preflight to verify PT Safe Mode (`dht-enabled`, `pex-enabled`, `lpd-enabled` all `false`) before unpaused `torrent-add`.

## Installation

### Chrome Web Store *(Recommended for Chrome / Edge / Brave / Arc)*

Install **PurePT Companion** directly from the **[Chrome Web Store](https://chromewebstore.google.com/detail/implfiiaeamihllldkipcnbindfglmdf)** (Extension ID: `implfiiaeamihllldkipcnbindfglmdf`).

To enable optional local Native Messaging handoff & duplicate checks (`python3` stdlib):

```bash
./Extensions/Browser/native-host/install_native_host.sh --extension-id implfiiaeamihllldkipcnbindfglmdf
```

### Chrome / Edge / Brave / Arc (Unpacked)

1. Open `chrome://extensions` (or `edge://extensions`, `brave://extensions`).
2. Enable **Developer mode**.
3. Click **Load unpacked** and select `Extensions/Browser/extension/`.
4. Copy the generated 32-character Extension ID.
5. (Optional, recommended) Install the Native Messaging host (requires `python3` in `PATH`, pure Python 3 stdlib):
   ```bash
   ./Extensions/Browser/native-host/install_native_host.sh --extension-id <32-char-id>
   ```
   - **Flags:** `--extension-id <32-char-id>`, `--browser <chrome|chromium|brave|edge|arc|all>` (default `all`), `--uninstall [--browser <target>]`.
   - **What it installs:** Creates a launcher shim at `~/.local/share/purept/purept-native-host` targeting `purept_native_host.py`, and writes `com.purept.companion.json` into each browser's `NativeMessagingHosts` directory.
   - **Authenticated local daemon duplicate checks (optional):** Create `~/.config/purept/companion-host.json` (`rpcUrl`, `username`, `password`) for `check_duplicates` against an authenticated local `transmission-daemon`; restricted to loopback (`127.0.0.1`, `localhost`, `::1`) with redirects disabled.

### Safari (macOS 14+ / Full Xcode)

> Requires **full Xcode** (`xcrun safari-web-extension-converter`).

```bash
./Extensions/Browser/safari/convert_to_safari.sh
```

1. Build and run the generated macOS Xcode project.
2. In Safari, enable **Develop -> Allow Unsigned Extensions** (for locally built unsigned builds).
3. Enable **PurePT Companion** in **Safari -> Settings -> Extensions**.

> **Safari limitation:** `SafariWebExtensionHandler.swift` queries hardcoded `http://127.0.0.1:9091/transmission/rpc` without authentication for duplicate checks and does not read `~/.config/purept/companion-host.json`.

## Running Extension Tests & Packaging

```bash
./Extensions/Browser/scripts/test_extension.sh
./Extensions/Browser/scripts/package_extension.sh
```
