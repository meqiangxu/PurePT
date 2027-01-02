# PurePT Quick Look Extension

`Extensions/QuickLook` provides a sandboxed, offline macOS Quick Look Preview
extension (`PurePTQuickLookExtension.appex`) for `.torrent` files
(`org.bittorrent.torrent`).

It is backed by `TorrentQuickLookPreviewBuilder` and `TorrentFileParser` in
`PurePTCore`, so it works even on a Mac with no daemon or server configured.

## Privacy & Security Invariants

- **Offline and read-only:** `PurePTQuickLook.entitlements` enables only
  `com.apple.security.app-sandbox` with no network or file-write entitlements.
  Rendered HTML uses a strict Content Security Policy
  (`default-src 'none'; style-src 'unsafe-inline';`).
- **No secret leakage:** Never renders full announce URLs, passkeys, web seeds
  (`url-list` / `httpseeds`), or private comments. Displays only normalized
  tracker hosts.
- **Bounded resources:** Enforces strict caps on input bytes (16 MiB), bencode
  nesting depth (64), rendered tree depth (12), rendered rows (200), tracker
  hosts (32), display string length (512 chars), and HTML size (256 KiB).
- **Clear error states:** Distinguishes missing files, oversized files,
  malformed bencode, and unsupported layouts from known zero-byte torrents.

## Packaging & Supported Builds

- **Opt-in packaging:** Pass `--embed-quicklook-extension` (or set
  `PUREPT_EMBED_QUICKLOOK_EXTENSION=1`) when running `./Scripts/bundle_app.sh`
  to compile and embed
  `PurePT.app/Contents/PlugIns/PurePTQuickLookExtension.appex`.
- **Fallback behavior:** Builds that omit `PurePTQuickLookExtension.appex`
  continue to declare `org.bittorrent.torrent` in `CFBundleDocumentTypes` and
  `UTImportedTypeDeclarations`, so opening `.torrent` files in PurePT works
  identically with or without the extension.

## Verification & Registration

To validate the embedded extension statically with `smoke_test_app.sh`:

```bash
./Scripts/bundle_app.sh --embed-quicklook-extension
./Scripts/smoke_test_app.sh --require-quicklook-extension PurePT.app
```

On macOS, LaunchServices automatically registers embedded Quick Look extensions
when `PurePT.app` is installed in `/Applications` and launched once. To inspect
or refresh registration manually:

```bash
# Check extension registration status
pluginkit -m -v -i com.purept.app.quicklook

# Reset Quick Look generator/extension cache if Finder shows a stale preview
qlmanage -r

# Preview a specific benign .torrent file from the command line
qlmanage -p /path/to/sample.torrent
```

To confirm Finder opens `.torrent` files in PurePT regardless of whether the
Quick Look extension is enabled, double-click a `.torrent` file (or run
`open -a PurePT /path/to/sample.torrent`) on a clean installation.
