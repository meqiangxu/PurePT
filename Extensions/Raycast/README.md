# PurePT Raycast Extension

Thin Raycast companion extension for PurePT that delegates all daemon queries and actions to the bundled `purept` CLI binary (`PurePT.app/Contents/Helpers/purept`) using `child_process.execFile` (argument arrays only, zero shell interpolation) and opens `purept://` deep links.

## Installation

Install [PurePT from the Raycast Store](https://raycast.com/qiangxu2/purept). The extension requires the PurePT macOS app and its bundled `purept` CLI (or an explicitly configured local CLI path).

For development builds and manual import, see [Development & Offline Verification](#development--offline-verification).

## Features

This extension ships **5 commands** (there is no general torrent search command):

- **PurePT Status** (`status`): Live upload/download speeds, PT Safe Mode badge, Turtle Mode indicator, and H&R countdown timers.
- **PurePT Tracker Errors** (`errors`): Diagnosed tracker/local torrent errors with passkeys and credentials redacted.
- **Toggle PurePT Turtle Mode** (`toggle-turtle`): Toggles Alt-Speed without modifying DHT/PEX/LPD settings.
- **Re-announce Errored Torrents** (`reannounce-errors`): Rate-limited tracker re-announce for errored torrents.
- **Add Torrent to PurePT** (`add-torrent`) adds a `magnet:?`, `http://`/`https://`, or local `.torrent` path via `purept add`. The CLI checks PT Safe Mode only when it is enabled and the torrent is added unpaused. You can also open `purept://add` for `magnet:?`, `http://`, and `https://` targets.

Optional preferences: `cliPath` (defaults to `PurePT.app/Contents/Helpers/purept` or `PATH`) and `defaultServer` (server profile name or UUID; omits `--server` when unset to use PurePT's active profile).

## Install

Install directly from the **[Raycast Store (`qiangxu2/purept`)](https://www.raycast.com/qiangxu2/purept)**.

## Development & Offline Verification

```bash
./Extensions/Raycast/scripts/test_raycast_extension.sh
```

To run inside Raycast locally, run `npm install` in `Extensions/Raycast`, then import the `Extensions/Raycast` directory using Raycast's **Import Extension** command.

## Keychain Access

Neither `.github/workflows/release.yml` nor `Scripts/bundle_app.sh` adds `keychain-access-groups` entitlements to `PurePT.app` or its helpers (`purept`, `purept-mcp`). Shared Data Protection Keychain access (`<TEAM_ID>.com.purept.shared`) requires custom-signing and provisioning the app and each helper binary (`purept`, `purept-mcp`) with matching `keychain-access-groups` entitlements outside the default release workflow (`PUREPT_KEYCHAIN_ACCESS_GROUP` only selects the group name and does not grant entitlements).

On ad-hoc, self-built, Homebrew, and default release builds, credentials live in the login Keychain with per-binary CDHash ACLs. **Approving `purept` grants access to Raycast/CLI only — it does NOT grant access to `purept-mcp`** (which must be authorized separately). If Raycast commands report `errSecInteractionNotAllowed (-25308)` reading Keychain items created by `PurePT.app`:

1. Authorize the exact executable Raycast runs. Use `cliPath` if set. Otherwise Raycast checks the bundled helper in `/Applications`, then `~/Applications`, then `/opt/homebrew/bin/purept` and `/usr/local/bin/purept`, and finally searches its `PATH`. In Terminal, run `/Applications/PurePT.app/Contents/Helpers/purept status` with that path substituted. Append `--server "<name|id>"` for a non-active profile and click **Always Allow**, or add the same executable in **Keychain Access → `PurePT Server RPC Password` → Access Control**.
2. Re-authorize after upgrading or rebuilding an ad-hoc build (its CDHash changes).
3. If you also use `purept-mcp`, authorize `/Applications/PurePT.app/Contents/Helpers/purept-mcp` separately as described in the root [`README.md`](../../README.md).
