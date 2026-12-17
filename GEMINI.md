# PurePT Engineering Guidelines

## Coding Style & Cross-Toolchain Compatibility

- **Swift Style:** Strictly follow Google Swift Style Guide (2-space indent,
  ≤ 100-column lines, no force unwraps, force `try!`, or leading underscores).
- **Shell Style:** Strictly follow Google Shell Style Guide (≤ 80-column lines,
  `readonly`, `local`, `main "$@"`, `err()` to stderr, `[[ ... ]]`).
- **Swift 6.1 CI Compatibility (`macos-15`):**
  - Keep `.swift-format` restricted to the stable Swift 6.0+ schema so both
    GitHub Actions Swift 6.1.x and newer local Swift 6.4+ toolchains parse it.
  - Place `let` inside enum case patterns (`case .foo(let x)`, never
    `case let .foo(x)` — enforced by `./Scripts/lint.sh`), document `public`
    APIs in `PurePTCore`, and avoid force unwraps even in tests.
- **macOS bash 3.2 (`set -u`) Compatibility:** Always expand potentially empty
  arrays as `${arr[@]+"${arr[@]}"}` instead of `"${arr[@]}"`.

## Architecture, Multi-Backend & Fleet Invariants

- **Strict `PurePTCore` Boundary:** `Sources/PurePTCore` is a cross-platform
  library (`macOS 14+`, `iOS 17+`) and must contain **zero** `AppKit`,
  `SwiftUI`, `Sparkle`, `ServiceManagement`, `UserNotifications`, or
  `AppIntents` imports (enforced by `PurePTCoreBoundaryTests`). Shared models,
  RPC backends, stores, services, `Localizable.xcstrings`, and
  `TrackerErrorDictionary.json` live in `Sources/PurePTCore`.
- **Hash-Based `TorrentID` & `TorrentBackend`:** Use canonical `TorrentID`
  values across `PurePTCore` and `PurePT`, and route daemon operations through
  the `TorrentBackend` actor protocol (`TransmissionRPCClient`,
  `QBittorrentBackend`). `TransmissionRPCClient` maps wire IDs internally and
  must only emit `.hash` for canonical infohashes.
- **qBittorrent WebUI API v2 Safety:** Keep `QBittorrentBackend` on an isolated
  ephemeral `URLSession` with `httpShouldHandleCookies = false`, parse `SID`
  cookies via `HTTPCookie.cookies`, coalesce single-flight logins, guard 403
  re-auth with `sentSID`, and filter pseudo-trackers (`[DHT]`/`[PeX]`/`[LSD]`).
- **Safe Profile Persistence (`PurePTStore`):** Preserve existing Keychain
  secrets on metadata-only `upsertProfile` calls (`ProfileCredentialUpdate.keep`
  default) and use strict decoding (`loadPersistedProfilesStrict()`) before
  mutations so corrupt JSON fails closed instead of overwriting profiles.
- **Opt-In Fleet Monitoring:** Keep `ServerProfile.fleetMonitoringEnabled`
  default `false`; `FleetMonitor` runs on an isolated `URLSession` with
  per-profile backoff and generation tracking.
- **v2.1 Automation, MCP, CLI & Ecosystem (`PurePTAutomationService`):**
  - Keep `purept-mcp` (`Sources/PurePTMCP`), `purept-cli` (`Sources/PurePTCLI`),
    and `PurePTWidget` (`Sources/PurePTWidget`) strictly backed by `PurePTCore`.
  - Route shared Turtle Mode cap validation, PT Safe Mode verify-and-enforce,
    and H&R-aware pause partitioning through `DaemonSafetyOperations`.
  - Keep all MCP/CLI JSON outputs recursively redacted via
    `PurePTAutomationService.encodeRedactedJSON` and enforce `ReannounceRateLimiter`
    cooldowns and `allowExternalPauseOfProtected` H&R guardrails.
  - Throttle `WidgetSnapshotStore` disk writes (≥5s) and `WidgetCenter` reloads
    (≥60s on speed-only ticks, immediate on structural changes), build snapshots
    off `@MainActor` using precomputed H&R evaluations, and coalesce pending
    writes to latest-only.

## PT Compliance & Privacy Invariants

- **PT Safe Mode (Fail-Closed):** Preserve **PT Safe Mode**
  (`dht-enabled: false`, `pex-enabled: false`, `lpd-enabled: false` on
  Transmission; equivalent `/api/v2/app/setPreferences` enforcement on
  qBittorrent) as enabled-by-default. `SessionConfig` must decode both
  kebab-case and snake_case keys and default missing discovery flags to `true`
  (unsafe). Enforce PT Safe Mode across all entry points: interactive UI,
  `WatchFolderMonitor`, and headless `PurePTIntentService`.
- **Centralized Redaction:** Route all user-visible tracker/announce URLs,
  error messages, notifications, App Intents responses, Fleet snapshots, and
  diagnostics through `SensitiveTextRedactor` (`redactTrackerURL` /
  `redactSensitiveText`). Never leak passkeys, `SID=` cookies, or reuse Basic
  Auth credentials across server profiles on HTTP 409 retries.

## App Lifecycle, SwiftUI Performance & Process Safety

- **Single Main Window & Headless Launches:** Keep the primary scene as
  `Window("PurePT", id: "main")` (not `WindowGroup`). Preserve
  `PurePTAppDelegate` headless launch detection so Shortcuts/App Intents do not
  activate the GUI window, and keep `PUREPT_SMOKE_TEST=1` isolated.
- **120Hz SwiftUI Smoothness & Main-Thread Hygiene:**
  - Isolate high-frequency `@Observable` speed/selection/toolbar readouts into
    dedicated subviews (e.g., `SidebarSpeedReadoutView`, `MainWindowToolbar`)
    so 1–2s poll ticks do not invalidate `ContentView` or the sidebar `List`.
  - Avoid `withAnimation` in `.onHover` on list/card rows, prefer lightweight
    `Canvas` sparklines over `Charts`, and keep search indexing lazy and
    debounced (`TorrentSearchIndex`, `SearchInputDebouncer`).
  - Keep disk I/O, transfer history persistence/export, torrent piece hashing,
    and RSS rule evaluation off `@MainActor`.
- **Settings Tabs & Localization Reloads:** Use `SettingsView.settingsTabItem`
  rather than placing `.id(languageMode)` directly on raw `TabView` tabs
  (prevents duplicate macOS Settings tab labels/icons).
- **Subprocess Pipe Safety:** When running `Process`, close the parent's pipe
  write handle and drain `pipe.fileHandleForReading.readToEnd()` *before*
  calling `waitUntilExit()` (see `DaemonManager.runProcess`).
- **Numeric & Parser Safety:** Bound recursion depth and integer arithmetic in
  `TorrentFileParser`, and guard against non-finite/NaN/zero values in
  `PieceMap`, formatters, and polling intervals.

## Test Isolation & Hygiene

- **No Disk Plists in Unit Tests:** Always use
  `TestUserDefaults.makeIsolated(scope:)` (`InMemoryUserDefaults`) with
  `defer { TestUserDefaults.cleanup(defaults:suiteName:) }` and initialize
  `AppState(userDefaults: defaults, autoStartPolling: false)` (which defaults
  notifications to Noop).
- **Parallel-Safe Language Overrides:** Never call global
  `L10n.setLanguageMode(...)` in parallel unit tests; wrap assertions in
  `L10n.withLanguageMode(...)` (`@TaskLocal`).
- **Clean Integration Teardown:** Ensure tests leave no orphan
  `transmission-daemon` processes or `~/Library/Preferences/com.purept.*` files.

## Required Verification

Before committing or pushing, run:

1. `./Scripts/lint.sh` (or `./Scripts/lint.sh --fix`)
2. `./Scripts/run_tests.sh` (pass `--require-integration` when changing RPC,
   daemon, or session logic)
3. `./Scripts/bundle_app.sh` and `./Scripts/smoke_test_app.sh PurePT.app`
4. When changing packaging, release, or Homebrew scripts/`Casks/purept.rb`:
   `./Scripts/test_packaging.sh` and `./Scripts/test_homebrew_tap.sh`
5. When changing `Extensions/Raycast`: `npm --prefix Extensions/Raycast test`
   (and `Extensions/Browser/scripts/test_extension.sh` for Browser extension changes)
