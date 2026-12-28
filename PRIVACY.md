# Privacy Policy — PurePT & PurePT Companion

**Last updated:** December 27, 2026

PurePT and the **PurePT Companion** browser extension are open-source, privacy-first tools licensed under the MIT License. We do not collect, transmit, sell, or share any personal data, browsing history, tracker credentials, or telemetry.

## 1. Data Collection & Telemetry

- **Zero telemetry:** Neither the PurePT macOS app nor the PurePT Companion browser extension includes analytics, tracking pixels, crash reporting SDKs, or advertising identifiers.
- **No external servers:** PurePT operates no backend servers or cloud sync services. All communication occurs strictly between your browser/device and the local app or torrent daemon URL you explicitly configure.

## 2. PurePT Companion Browser Extension Permissions

The Chrome Manifest V3 extension follows a strict least-privilege model:

- **Core permissions (`contextMenus`, `storage`, `activeTab`, `scripting`):**
  - `contextMenus`: Adds right-click actions to send magnet and `.torrent` links to PurePT.
  - `storage`: Stores user preferences (mode selection, directory presets, approved site origins) locally on your device. Never uses `storage.sync` for credentials.
  - `activeTab` & `scripting`: Invoked only on user action or on tracker origins you explicitly opt in to approve via the popup.
- **Optional permissions (`nativeMessaging`, `downloads`):** Requested only if you enable local `PurePT.app` Native Messaging handoff or browser `.torrent` download fallback in Options.
- **Optional host permissions (`https://*/*`, `http://localhost/*`, `http://127.0.0.1/*`, `http://[::1]/*`):** Requested strictly per origin when you explicitly approve a tracker site in the popup or configure a remote Transmission RPC server in Options.

## 3. Passkeys, Credentials & Cookies

- **Passkey redaction:** Tracker announce URLs, passkeys, and session cookies (`SID`, `QBT_SID_*`) are never stored in browser extension storage and are redacted in user-visible status messages, logs, and errors.
- **Local Mode (Mode 1):** Switching to Local PurePT mode immediately clears any stored remote RPC password from both `storage.session` and `storage.local`.
- **Remote Mode (Mode 2):** Remote Transmission RPC passwords are stored in session-only memory (`storage.session`) by default and cleared when the browser closes. Persisting a password in `storage.local` requires explicit opt-in via **"Remember password in local storage"**.
- **HTTPS enforcement:** Remote non-loopback Transmission RPC connections require `https://` (`http://` is permitted only for `localhost`, `127.0.0.1`, and `[::1]`).

## 4. Data Retention & Deletion

All extension settings and approved sites reside solely in your browser's local storage. You can revoke individual site approvals or clear stored passwords at any time in the extension's **Options** page, or remove all data by uninstalling the extension.

## 5. Contact

If you have questions about this privacy policy, please open an issue at:
https://github.com/meqiangxu/PurePT/issues
