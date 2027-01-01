# Changelog

All notable changes to **PurePT** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.6.0] - 2027-01-01

### Cross-Server Fleet Console & Safe Batch Operations (#337–#339, #508–#509, #512, #515–#517, #523–#525, #527, #530–#531, #537, #541, #543–#544, #547, #550, #553–#556, #559–#561, #563, #565–#566, #604, #607, #611–#612, #628, #641, #643–#644, #649)
- Added cross-server **Fleet browsing and filtering** across monitored servers (#337, #508), with row stability under pointer hover (#544, #604), in-flight filter/rate-patch reconciliation (#525, #543, #550, #566), off-main-actor full-library identity sampling (#524, #556), and Overview search refresh on return from All Torrents (#531, #549).
- Added **cross-server batch preview and execution** with per-task safety checks (#339, #512), revalidating live protection settings and PT Safe Mode before every Fleet chunk and rejecting mutations when fresh status or protection evidence is missing (#527, #555, #607, #628, #641, #649).
- Added **Operation History and uncertain-operation reconciliation** before retry (#338, #509), live coordinator reads on Reconcile buttons (#611, #643), qBittorrent cache bypass when reconciling Fleet retries (#612, #644), post-operation evidence checks (#523, #559), stopping unsent batch work on persistence failures (#517, #561), chunked archive writes (#537, #565), failover-safe label undo (#516, #547, #560), and window-close state reset (#541, #563).

### Multi-Server Import Review & Endpoint Failover (#332, #340, #381, #510–#511, #513–#514, #518–#522, #526, #528–#529, #532–#536, #538–#540, #542, #545–#546, #548, #551–#552, #557–#558, #564, #567–#570, #572, #586, #601–#603, #605, #608–#610, #627, #638, #642, #645, #650)
- Added **multi-server import review** for explicitly selected servers (#340, #513), preflight daemon binding (#534, #564), live PT Safe Mode rechecks before every add (#522, #545), verified Fleet background endpoints for routed adds (#539, #569, #608, #645), v1/pure-v2 qBittorrent duplicate detection (#533, #558, #609, #638), blocking newly uncertain targets without baseline (#610, #642), endpoint deduplication (#519, #548), path edit preservation and debounced probes (#536, #601), explicit `Add paused` and category `None` clearing (#520–#521, #568, #570), unsupported-label disclosure (#535, #586), and watched-file signature verification before trashing (#542, #557, #627, #650).
- Added **multi-address failover** across LAN, VPN, and remote endpoints (#332, #510), **local connection profile list import** (#381, #511), revoked endpoint/credential enforcement (#514, #546), sparse-overlap confirmation during failover (#538, #567), current Fleet endpoint/confirmation visibility and stale confirmation cleanup (#532, #540, #602, #605), background monitoring stability for imported aliases (#518, #603), transient safety-check recovery (#526, #572), explicit same-password reentry recognition (#528, #551), and consistent directory preset validation (#529, #552).

### macOS Safety, Finder, Raycast & CI Hardening (#488–#493, #500–#507, #600, #606, #648, #652–#654)
- Hardened restored server password holds (#488, #503), replaced handoff magnet routing overrides (#489, #501), routed Transmission label warnings (#490, #507), restored push-channel verification holds (#491, #504), stale unattended-import session folder rejection (#492, #502), and saved RSS source verification (#493, #506).
- Declared `AppIcon` for `.torrent` files in Finder (#652), addressed Raycast Store PR #36073 review items with `showFailureToast`, missing-CLI setup guidance, server-list validation, and safer error reporting (#377), ignored the root SwiftPM lockfile (#654), and stabilized parallel macOS CI tests (#505, #600, #653).

### iOS/iPadOS Companion (#349–#352, #486, #497, #562, #571, #573–#585, #587–#599, #619, #639–#640, #646)
- Added multi-server switching and combined transfer list (#349, #486), Safari Share Extension (#350, #571), directory presets, automatic categories, and safe batch actions (#351, #562), and StoreKit 2 Mobile Pro one-time unlock with restore (#352, #497).
- Hardened PT Safe Mode live rechecks and unavailable-status display (#573–#574, #584, #587, #589, #591), verified Fleet endpoint handoff (#619, #640), off-main-actor Share Extension parsing, combined-list projection, search indexing, and import file I/O (#576–#577, #581, #596–#598, #646), Share Extension retry preservation (#583, #595), Files-picker preview race (#639), manual import source retention (#582, #593), portrait iPad launch layout (#578, #590), accessibility text sizing (#579, #599), Errors filter secondary trackers (#580, #592), All Servers offline/loading state (#575, #594), Xcode 16.4 CI (#500), and RC build verification before stable iOS releases (#585, #588).

## [2.5.0] - 2026-12-29

### Release Signing, Notarization & Bundled Desktop WidgetKit (#380, #406, #498)
- Official GitHub Releases and Homebrew Cask builds are now **Developer ID signed and Apple notarized** with **Sparkle 2 EdDSA-signed auto-updates** and keep settings and Keychain access recoverable on the first Ad-hoc → Developer ID upgrade (#380, #406).
- Official macOS releases now bundle the provisioned **WidgetKit** desktop and Notification Center status extension (`PurePTWidgetExtension.appex`, Small/Medium/Large), linked with `-e _NSExtensionMain` and macOS platform metadata (`CFBundleSupportedPlatforms` / `DTPlatformName`) plus smoke-test regression guards (#498).

### Tracker Profiles, qBittorrent Categories & Import Routing (#329–#331, #407, #411–#412, #434–#451, #453–#467, #468–#483)
- Added tracker profiles with domain aliases and per-site import defaults (#329, #407), tracker-profile-based import routing with opt-in unattended routing, conflict resolution, and unreadable-profile recovery (#331, #411, #414, #420, #430, #435, #440, #451, #453, #455, #470, #483).
- Managed qBittorrent categories and save paths independently of tags, honoring explicit CLI/browser categories and avoiding redundant category recounts on speed-only deltas (#330, #412, #413, #416–#419, #421, #436–#437, #443, #445–#446, #450, #463–#464, #472, #474).
- Hardened routed adds, cross-seed folder suggestions, Windows remote daemon paths, magnet tracker URL parsing, Watch Folder held-import review, explicit browser label/folder retention, malformed `purept://add` target rejection, and unverified qBittorrent removal guards (#415, #422–#424, #427, #429, #434, #438, #442, #444, #448–#449, #454, #456–#457, #461–#462, #465, #468, #473, #475–#476, #478, #480).

### Offline Settings Backup/Restore, Siri/Shortcuts & Keychain Safety (#348, #392, #405, #425–#426, #428, #431, #458–#460, #466–#467, #469, #471, #477, #479, #481–#482)
- Added offline Mac settings backup, testing, and restore with RSS preview disambiguation, offline onboarding preservation, pending push-channel destination/secret holds, and retained denied Keychain checklist items (#348, #405, #425–#426, #428, #431, #433, #439, #441, #447, #458–#460, #466–#467, #471, #477, #479, #481–#482).
- Exposed read-only PurePT queries through Siri, App Intents, and Shortcuts (#392, #469).

### iOS/iPadOS Companion & Ecosystem (#336, #341–#344, #358, #379, #408–#410, #432, #452, #484–#485)
- Added iOS/iPadOS remote transfer browsing, inspection, controls, PT Safe Mode/H&R enforcement, manual torrent/magnet import with file selection, adaptive iPhone/iPad navigation & localization, and independent iOS CI/release workflow and tag policy (#336, #341–#344, #358, #379, #408–#410, #432, #484).
- Linked the published Raycast Store extension and updated the README walkthrough demo GIF (#452, #485).

## [2.4.0] - 2026-12-27

### Added
- Built the iPhone and iPad SwiftUI app shell (`iOS/PurePTMobile.xcodeproj`) against shared `PurePTCore`, isolating macOS-only APIs behind `CorePlatformAdapter` (#334, #367).
- Added mobile single-server configuration, connectivity testing, Keychain credential storage, escaped proxy-route preservation, stale-edit guards, and clarified qBittorrent 403 and Keychain guidance (#335, #372, #378).

### Multi-Backend, BitTorrent v2 & Reliability (#308–#313, #317–#319)
- Read pure BitTorrent v2 `file tree` layouts for add previews and disk-space warnings (#319, #359), and mapped padded torrent file selections (`TorrentParsedFile.isPadding`) to the actual qBittorrent file indices before starting (#313, #324).
- Recognized confirmed qBittorrent duplicate adds (#311, #360), preserved qBittorrent automatic disk cache and uTP-only mode (#310, #323), and stopped reporting qBittorrent default-volume free space for arbitrary destinations (#312, #326).
- Refreshed inspector file paths and search matches after daemon-side file renames (#318, #328), stopped multi-feed RSS polls when the active server changes (#308, #321), established a fresh baseline when an RSS feed is replaced (#309, #327), and showed `Seeding` in browser extension badges only for actively seeding torrents (#317, #320).

### Performance (#314–#316)
- Avoided full sorts and library copies for sparse speed deltas (#315, #368), avoided rebuilding tracker analytics on every statistics tick (#314, #322), and batched local label updates per bulk edit (#316, #325).

### CI, Docs & Store Readiness (#369–#371, #373–#376, #403)
- Skipped macOS and Raycast CI jobs on docs-only pull requests (#374).
- Added `PRIVACY.md` for the Chrome Web Store listing (#376), README walkthrough GIF and Glama/TensorBlock MCP directory badges (#369–#371), Raycast Store metadata screenshots and CHANGELOG (#373, #375), and updated `GEMINI.md` and `purept-dev-workflow` skill (#403).

## [2.3.0] - 2026-12-27

### Security, Privacy & Safety (#246–#249, #253–#255, #260, #262–#264)
- Bound `AppState` RPC mutations and Watch Folder auto-imports to originating profiles/epochs (#246, #284), guarded Inspector drafts and CreateTorrent auto-seed across profile switches (#247, #289), and tracked H&R-protected verifying and incomplete cross-seed siblings (#260, #285).
- Eliminated ReDoS in `SensitiveTextRedactor` and `DiagnosticsSanitizer` (#248, #278), redacted path-based passkeys in qBittorrent HTTP(S) torrent-add results and `/<passkey>/tracker.php` URLs (#253, #299), and fixed Browser extension redactor crashes and passkey/cookie alignment (#254, #277).
- Normalized Windows and UNC paths in `PayloadCollisionDetector` (#249, #280), validated `purept:///` path actions and failed closed when `PurePT.app` is missing (#255, #287), enforced live site revocation and fixed Browser extension state/error handling (#262, #288), capped Browser/Native Host `.torrent` filenames for `NAME_MAX` (#263, #291), and handled hyphen-prefixed Raycast CLI arguments with escaped diagnosis Markdown (#264, #286).

### Multi-Backend & Sync Reliability (#245, #250–#252, #256–#259, #261, #306)
- Prevented crashes in `computeFrozenFilteredTorrents` on duplicate Transmission `TorrentID`s (#245, #275), guarded Transmission ID maps against pre-rotation 200 OK responses (#250, #276), and applied Transmission RPC v16 post-add label fallback (#261, #290).
- Guarded `QBittorrentBackend` auth and epoch races (#251, #279), fixed qBittorrent all-files-unwanted size fallback and inspector/label cache consistency (#256, #294) including preserving uncached live torrents across unrelated incremental `sync/maindata` deltas while pruning absent hashes on full syncs (#306), and hardened qBittorrent tag validation, chunked `torrents/info` GETs, and Turtle Mode (#257, #298).
- Recovered `FleetMonitor` from transient transport cancellations (#252, #281), flushed trailing throttled and failed `TransferHistoryStore` writes on unchanged polls (#258, #283), and preserved unique RSS item identities for path-based IDs (#259, #297).

### Performance & Architecture (#266–#273)
- Added sparse in-place delta fast path and single-pass search indexing (#266, #292), decoupled removal and reclaim sheets from speed-tick invalidations (#267, #296), throttled `SeedingAnalytics` rebuilds and stabilized chart inputs (#268, #293), indexed candidate selection and offloaded fleet search and RSS rule evaluation (#269, #301), eliminated `O(L*N*K)` label scans and repeated multi-selection aggregations (#270, #295), and parallelized qBittorrent tracker probes and inspector fetches (#271, #300).
- Decomposed `AppState` into domain coordinators and `ProfileBoundRPCExecutor` (#272, #305) and modularized `QBittorrentBackend` into cohesive auth, sync-cache, and query modules (#273, #302).

### Testing, Packaging & CI (#265, #274, #303)
- Fixed Sparkle `sign_update` discovery and widget core cache invalidation (#265, #282), closed CLI, MCP stdio, lifecycle, and extension test gaps while fixing flaky `DiskReclaimer` tests (#274, #304), and eliminated macOS CI runner starvation with draft-PR gating and busy `hdiutil` retries (#303).

## [2.2.0] - 2026-12-25

### Added
- **Download Directory Auto-Discovery (#233):** Auto-discover server download directories from existing torrents in `DownloadDirectorySuggestions` and `DownloadDirectoryPickerSection`.

### Changed & Fixed
- **Performance & Reliability (#208–#210, #212–#218, #222–#225, #234–#238, #240–#242):**
  - Computed qBittorrent session counts incrementally on idle and sparse polls (#216, #223), avoided rebuilding the torrent list on unchanged sparse deltas (#215, #237), preserved cached sidebar summaries across rate-only deltas (#214, #240), and consolidated full-refresh commit paths in `AppState` (#219, #241).
  - Moved Disk Reclaimer report building off `@MainActor` with cached payload grouping (#208, #238) and computed removal sheet reclaim estimates once off `@MainActor` (#213, #234).
  - Kept Quick Switcher responsive when searching large fleets with single-launch top-K async search (#209, #235).
  - Built MCP `purept_list_torrents` summaries only for rows within the requested `limit` (#217, #224).
  - Retried failed `TransferHistoryStore` writes on subsequent flushes (#210, #225), reported failed RSS saves while keeping feed metadata consistent on retry (#211, #236), and moved RSS archive loading, decoding, and encoding off `@MainActor` with burst coalescing (#218, #242).
  - Skipped home-directory lookups when normalizing daemon paths without tilde expansion and reused home across tilde mounts (#212, #222).
- **Browser Extension & Tests (#220, #221, #231, #232):** Unified browser link detection so mixed-case `magnet:` links receive duplicate badges (#221, #231), and shared bounded request gates across fleet and refresh concurrency tests (#220, #232).
- **CI & Build Tooling (#226–#229):** Parallelized WidgetKit builds with shared `PurePTCore` module reuse, offloaded Raycast extension CI to Ubuntu, and added SwiftPM/npm caching with `lint.sh` temp-file leak checks (#226, #227, #228, #229).

## [2.1.0] - 2026-12-16

### Added
- **Privacy-Safe Local MCP Server (`purept-mcp`) (#85, #150):** Added a local stdio MCP server bundled in `PurePT.app/Contents/Helpers/purept-mcp` for Claude Desktop, Cursor, and Codex with 7 redacted tools (`purept_list_servers`, `purept_list_torrents`, `purept_diagnose_errors`, `purept_find_reclaimable_seeds`, `purept_reannounce`, `purept_toggle_turtle_mode`, `purept_pause_torrents`), `ReannounceRateLimiter` cooldowns, and `PurePTAutomationService`.
- **`purept` CLI (`Contents/Helpers/purept`) (#85, #150):** Added a scriptable CLI supporting `servers`, `status`, `errors`, `turtle`, `add`, and `reannounce` subcommands with `--json` and `--server` flags.
- **macOS WidgetKit (`PurePTWidget`) & Raycast Extension (`Extensions/Raycast`) (#85, #150, #153, #169):** Added small and medium macOS status widget sources backed by redacted `0o600` `WidgetSnapshotStore` snapshots and a Raycast companion extension. Live WidgetKit installation requires a Developer ID-signed release with matching `<TEAM_ID>.group.com.purept.shared` provisioning profiles for both `com.purept.app` and `com.purept.app.widget` and verification on a clean Mac. Ad-hoc and unprovisioned releases omit `PurePTWidgetExtension.appex` and enforce `--forbid-widget-extension` in `smoke_test_app.sh`. Ad-hoc packaging fixtures verify compilation and metadata only, not live WidgetKit operation.

### Changed & Fixed
- **Multi-Backend Parity, Privacy Redaction & Packaging Hardening (#151, #152, #153):** Hardened `PurePTAutomationService`, Keychain Access Group sharing, external H&R pause guardrails, JSON key/value redaction, `purept://` URL routing, and WidgetKit/Raycast packaging readiness.
- **120Hz Performance, Widget Throttling & Codebase Modularization (#154):** Decoupled widget snapshot disk writes (5s) from `WidgetCenter` reloads (60s on speed-only ticks, immediate on structural state changes) with off-`@MainActor` snapshot building and latest-only coalescing; eliminated `PurePTApp`/`SidebarView`/`FleetOverviewView`/`SeedingStatisticsView`/`TorrentRowView` poll-tick invalidation and main-thread disk I/O; added O(1) fast-path to `SensitiveTextRedactor`; extracted `DaemonSafetyOperations` and `TorrentLabelsMenuView`; and split `SettingsView`, `TorrentInspectorView`, and `AppState` helpers.
- **Profile Binding, Cross-Seed & qBittorrent 5.2 Hardening (#166, #182–#188, #191, #195, #202, #204):** Bound Watch Folder, RSS, and Resume All workflows to originating profiles/epochs; required complete, current O(N) collision checks before Disk Reclaimer and removal deletion; added qBittorrent 5.2 port-qualified `QBT_SID_<port>` cookie support, exact tracker URL revalidation, share-limit action preservation, cancellation sync recovery, and single-listing CLI/Raycast status reports.
- **WidgetKit, Fleet, Reannounce & Packaging Alignment (#189, #192–#194, #198–#200, #203, #205):** Rejected stale Fleet polls overwriting unsafe PT status; gated WidgetKit `.appex` packaging to provisioned Developer ID releases, expired unverified PT Safe widget badges, and flushed trailing widget speed deltas; reserved cross-process `ReannounceRateLimiter` cooldowns before RPC dispatch; preserved sort order on speed-only deltas; aligned CLI/MCP/app SemVer metadata and Homebrew Cask helper `binary` stanzas; and updated bilingual setup, Raycast, and Keychain ACL documentation.
- **CI & Toolchain Compatibility (#190, #196, #197, #201, #206):** Enforced live qBittorrent CI tests, stabilized parallel Swift Testing suites, detected missing Swift Testing on Command Line Tools, and omitted manual `extractionState` in `Localizable.xcstrings` for Swift 6.4 `swiftbuild`.

## [2.0.0] - 2026-12-14

### Added
- **Multi-Backend Architecture & qBittorrent WebUI API v2 (#81, #134):** Introduced the `TorrentBackend` actor protocol and `QBittorrentBackend` supporting qBittorrent / `qbittorrent-nox` over WebUI API v2 (`/api/v2`) with isolated ephemeral `SID` cookie auth, single-flight login coalescing, guarded 403 re-auth, pseudo-tracker filtering, and `/api/v2/app/setPreferences` PT Safe Mode enforcement.
- **Unified Multi-Server Fleet Overview & Quick Switcher (`⌘K`) (#135):** Added opt-in per-server background `FleetMonitor` polling across Transmission and qBittorrent servers, a unified Fleet Overview dashboard, and Spotlight-style `⌘K` cross-server search and navigation.
- **`PurePTCore` Library & Hash-Based `TorrentID` (#80, #133):** Extracted cross-platform models, RPC backends, stores, services, localization catalog, and tracker error dictionary into `Sources/PurePTCore` with canonical hash-based `TorrentID` values.

### Changed & Fixed
- **Multi-Backend Correctness, PT Safety & Concurrency Hardening (#137, #138, #145, #146):** Hardened `FleetMonitor` and `AppState` generation tracking, strict profile decoding, Keychain credential preservation on metadata edits, and fail-closed PT Safe Mode enforcement across all backends and entry points.
- **120Hz Fleet Performance, UI Capability Parity & Accessibility (#139, #144):** Isolated high-frequency `@Observable` readouts for 120Hz scrolling, adapted UI controls to per-engine `BackendCapabilities`, and completed EN/ES/ZH localization and accessibility parity.
- **Privacy Redaction & Diagnostics Parity (#140, #143):** Centralized redaction of passkeys, tokens, and `SID=` cookies across qBittorrent/Transmission errors, Fleet snapshots, notifications, App Intents, and diagnostics exports.
- **v2.0 Test Coverage, Packaging & AppState Refactoring (#141, #147):** Expanded multi-backend/fleet test suites, lint hygiene, and AppState modularization.

## [1.4.0] - 2026-12-13

### Added
- **PT RSS Watcher (#48):** Automated RSS feed polling (`5`–`1440` min, default `15` min) with Keychain-only feed URL storage (`KeychainCredentialStore.rssFeedURLService`), keyword/regex (`include`/`exclude`, case-sensitivity) and min/max size filters, per-rule download directory/label/paused overrides, first-poll baseline recording (no retroactive downloads), and fail-closed PT Safe Mode verification.
- **PT Torrent Creator (`⌘N`) & `purept://` URL Scheme (#51):** Native `.torrent` builder with BEP 27 `private=1` enabled by default, streaming 256 KiB chunked SHA-1 hashing (`Auto` or `16 KiB`–`32 MiB` pieces), optional `source` tag, hidden-file filtering, instant-seed handoff, and `PurePTURLRouter` handling `purept://open`, `purept://create`, and `purept://add` (`url`, `dir`, `labels`, `paused`).
- **Transfer History Charts, Quota Alerts & CSV/JSON Export (#53):** Persistent local history (`~/Library/Application Support/PurePT/transfer-history-v1.json`, 72h hourly + 365d daily buckets per server) viewable offline in Seeding Statistics (`⌘⇧S`) with `24h`/`7d`/`30d`/`All Time` ranges, `Upload & Download`/`Ratio Trend` metrics, per-tracker filtering, opt-in quota & ratio alerts, and redacted CSV/JSON export with formula-injection neutralization.
- **Outgoing Push & Webhook Engine (#82):** Multi-provider notifications for Bark, Telegram Bot, ntfy, Pushover, and Generic Webhook (with Standard JSON, WeCom, Feishu, DingTalk, Discord, and Home Assistant presets), custom JSON template tokens, Keychain-only secrets, and compile-time `RedactedPushEvent` redaction.
- **Browser Companion Extension (#84):** Manifest V3 extension for Chrome/Edge/Brave/Arc and Safari 16.4+ supporting Mode 1 Local PurePT zero-credential handoff (Native Messaging / `purept://`), Mode 2 Remote HTTPS Transmission RPC with cookie-preserving fetch and PT Safe Mode preflight, per-origin opt-in, duplicate badges, and directory presets.
- **Release Packaging & Docs (#126):** Package `purept-companion-chrome-mv3.zip` in `.github/workflows/release.yml` alongside `SHA256SUMS.txt`, bump default bundle version to `1.4.0`, and document all `v1.4.0` features across `README.md`, `Extensions/Browser/README.md`, `CHANGELOG.md`, and `Casks/purept.rb` (`1.3.0` sync).

## [1.3.0] - 2026-12-13

### Added
- **Sparkle 2 Auto-Updates (#50):** EdDSA-signed in-app updates via `appcast.xml` with GitHub Releases fallback.
- **Daemon & Network Preferences (#47):** Configure peer port, encryption, speed schedules, queue limits, and bandwidth caps directly from PurePT.
- **H&R-Safe Seeding Disk Reclaimer (#46):** Safely reclaim disk space while respecting H&R seeding duration and ratio rules.
- **Tracker Editor, Batch Passkey Replace & Cross-Seed (#45):** Edit tracker URLs, batch-replace passkeys/domains, and match cross-seed directories.
- **Spanish Localization (#70):** Full Spanish (`es`) UI translation alongside English and Simplified Chinese.
- **Hardlink/Cross-Seed Deletion Guardrail & Static Tracker Error Dictionary (#83):** Prevent accidental data loss on hardlinked/cross-seeded torrents and surface actionable guidance for common PT tracker errors.

### Fixed
- Pre-release safety, redaction, and performance hardening (#104–#110).

## [1.2.1] - 2026-12-13

### Changed
- Performance and UX polish Waves 1–3 (#71–#73).

### Fixed
- Security, passkey redaction, ATS, PT Safe Mode, Keychain, and stability fixes (#58–#69).

## [1.2.0] - 2026-12-12

### Added
- **macOS Shortcuts & App Intents (#49):** Control PurePT headless via Shortcuts and Siri/App Intents.
- **Keyboard Shortcuts Cheat Sheet (`⌘/`) (#55):** In-app shortcut reference overlay.

### Fixed
- Settings tab deduplication across localization reloads (#56).

## [1.1.0] - 2026-12-12

### Added
- Automatic background update checks and scheduling (#35).
- Standalone Homebrew Tap (`meqiangxu/tap/purept`) and automated release sync (#41).
- Quick Open in IINA / Default Player with Remote Path Mapping (#44).

## [1.0.0] - 2026-12-12

### Added
- Initial public release of **PurePT** for macOS 14+ (`transmission-daemon` JSON-RPC frontend, PT Safe Mode, H&R Guardrails, Seeding Statistics, and Menu Bar monitor).

[Unreleased]: https://github.com/meqiangxu/PurePT/compare/v2.1.0...HEAD
[2.1.0]: https://github.com/meqiangxu/PurePT/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/meqiangxu/PurePT/compare/v1.4.0...v2.0.0
[1.4.0]: https://github.com/meqiangxu/PurePT/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/meqiangxu/PurePT/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/meqiangxu/PurePT/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/meqiangxu/PurePT/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/meqiangxu/PurePT/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/meqiangxu/PurePT/releases/tag/v1.0.0
