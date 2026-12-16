# PurePT Raycast Extension

Thin Raycast companion extension for PurePT that delegates all daemon queries and actions to the bundled `purept` CLI binary (`PurePT.app/Contents/Helpers/purept`) using `child_process.execFile` (argument arrays only, zero shell interpolation) and opens `purept://` deep links.

## Features

- **PurePT Status** (`status`): Live upload/download speeds, PT Safe Mode badge, Turtle Mode indicator, and H&R countdown timers.
- **PurePT Tracker Errors** (`errors`): Diagnosed tracker/local torrent errors with passkeys and credentials redacted.
- **Toggle PurePT Turtle Mode** (`toggle-turtle`): Toggles Alt-Speed without modifying DHT/PEX/LPD settings.
- **Re-announce Errored Torrents** (`reannounce-errors`): Rate-limited tracker re-announce for errored torrents.
- **Add Torrent to PurePT** (`add-torrent`): Adds a magnet URI or `.torrent` path via `purept add` (enforcing PT Safe Mode) or opens `purept://add`.

## Development & Offline Verification

```bash
./Extensions/Raycast/scripts/test_raycast_extension.sh
```

To run inside Raycast locally, install `@raycast/api` with `npm install` in `Extensions/Raycast` and import the directory using Raycast's **Import Extension** command.

## Keychain Access

On Provisioned Developer ID builds, `PurePT.app` and `purept` share credentials seamlessly via a shared Keychain Access Group (`<TEAM_ID>.com.purept.shared`). On ad-hoc or self-built apps, if Raycast commands report `errSecInteractionNotAllowed (-25308)` reading Keychain items created by `PurePT.app`, run `PurePT.app/Contents/Helpers/purept status` once in Terminal and click **Always Allow** (or add `purept` in Keychain Access → `PurePT Server RPC Password` → Access Control).
