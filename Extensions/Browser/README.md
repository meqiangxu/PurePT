# PurePT Browser Companion Extension

Lightweight, zero-dependency Manifest V3 browser companion for **Chrome / Edge / Brave / Arc** and **Safari (macOS 14+ / Safari 16.4+)**, aligned 1:1 with PurePT's `purept://` URL scheme (`#51`).

## Privacy & Least-Privilege Model

- **Zero broad host permissions at install:** `manifest.json` requests only `contextMenus`, `storage`, `activeTab`, and `scripting`. No `<all_urls>`, `cookies`, `webRequest`, `history`, or `tabs`.
- **Per-site opt-in:** Left-click interception and duplicate badges are disabled by default and run only on origins you explicitly approve via the popup.
- **No passkey persistence:** Handed-off tracker URLs and passkeys are never stored in `storage.*`, never synced, and always redacted via `redactor.js`.
- **Mode 1 zero-credential guarantee:** Switching to Mode 1 (Local PurePT) automatically clears any Mode 2 remote password.
- **Mode 2 cookie isolation:** `.torrent` files are fetched inside the browser (preserving tracker cookies) and pushed as `metainfo` bytes over HTTPS Transmission RPC (`redirect: "error"`, fail-closed PT Safe Mode check).

## Architecture

- **Mode 1 (Local PurePT, Default):**
  - `magnet:` links launch `purept://add?url=...` (via Native Messaging host if installed, or `tabs.create` fallback).
  - `.torrent` links are fetched in-browser, validated (bounded-depth bencode, `<= 16 MiB`, HTML rejection), and handed off via `com.purept.companion` Native Messaging host (or browser download / `purept://add` fallback).
- **Mode 2 (Remote Transmission RPC):**
  - Enforces `https://` for non-loopback hosts (`http://` allowed only for `localhost`, `127.0.0.1`, `[::1]`).
  - Performs `session-get` preflight to verify PT Safe Mode (`dht-enabled`, `pex-enabled`, `lpd-enabled` all `false`) before unpaused `torrent-add`.

## Installation

### Chrome / Edge / Brave / Arc (Unpacked)

1. Open `chrome://extensions` (or `edge://extensions`, `brave://extensions`).
2. Enable **Developer mode**.
3. Click **Load unpacked** and select `Extensions/Browser/extension/`.
4. Copy the generated 32-character Extension ID.
5. (Optional, recommended) Install the Native Messaging host:
   ```bash
   ./Extensions/Browser/native-host/install_native_host.sh --extension-id <32-char-id>
   ```

### Safari (macOS 14+ / Xcode)

```bash
./Extensions/Browser/safari/convert_to_safari.sh
```

Then build the generated macOS Xcode project and enable **PurePT Companion** in Safari Settings -> Extensions.

## Running Extension Tests & Packaging

```bash
./Extensions/Browser/scripts/test_extension.sh
./Extensions/Browser/scripts/package_extension.sh
```
