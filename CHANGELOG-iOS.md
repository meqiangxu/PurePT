# Changelog — PurePT for iOS & iPadOS

All notable changes to the **PurePT for iOS and iPadOS** companion app are
documented in this file. macOS releases are tracked separately in
`CHANGELOG.md`.

## [Unreleased]

## [1.0.0]

Initial release of **PurePT for iOS and iPadOS** (iOS/iPadOS 17+), sharing
`PurePTCore` with macOS while releasing independently on `ios-v*` tags.

### Added — Free (single server, all PT safety included)
- Native SwiftUI iPhone and iPad app powered by `PurePTCore` with Transmission
  RPC and qBittorrent WebUI API v2 support (#334).
- Single-server setup, connectivity testing, diagnostic guidance, and Keychain
  credential storage (#335).
- Remote transfer list with pull-to-refresh, search, status filtering, and
  sorting (#336).
- Task inspector with file list, pause/resume, one-tap reannounce where
  supported, shared tracker error dictionary descriptions, and safe removal
  distinguishing task removal from deleting remote data (#341).
- Always-free PT Safe Mode verification (DHT/PEX/LPD), per-tracker hit-and-run
  (H&R) rules and countdowns with pre-dispatch re-evaluation, and centralized
  passkey/cookie redaction (#342).
- Manual `.torrent` file and `magnet:` link import with destination entry,
  selective file download, initial start-state control, duplicate detection,
  and temporary file cleanup (#343).
- Adaptive `TabView` (iPhone) and `NavigationSplitView` (iPad) layouts, light
  and dark appearances, Dynamic Type, VoiceOver support, and English /
  Simplified Chinese localization (#344).
- Four read-only Siri, App Intents, and Shortcuts queries (Get Transfer Status,
  Check Errors, Check PT Safety, Check H&R Protection) with lock-screen privacy
  and no AI provider or Pro purchase required (#392).

### Added — PurePT Mobile Pro (one-time StoreKit 2 purchase)
- One-time non-consumable purchase unlocking Pro on both iPhone and iPad, with
  **Restore Purchases** and safe fallback to Free that never disables PT safety
  or deletes saved profiles (#352).
- Multi-server switching and combined transfer list (#349).
- Directory presets, automatic categorization, and H&R-aware safe batch actions
  (#351).
- Safari and Files Share Extension for importing `.torrent` files and `magnet:`
  links with server, directory preset, and file selection (#350).

### Infrastructure
- Independent iOS/iPadOS simulator CI workflow (`.github/workflows/ci-ios.yml`).
- Independent iOS/iPadOS release workflow (`.github/workflows/release-ios.yml`),
  tag policy validator (`Scripts/validate_ios_release_tag.sh`), and RC promotion
  verifier (`Scripts/verify_ios_rc_record.sh`) keeping macOS `/releases/latest`
  and Sparkle `appcast.xml` isolated (#358).
- Release policy, dry-run guide, and recovery documentation
  (`docs/iOS-RELEASE.md`).
