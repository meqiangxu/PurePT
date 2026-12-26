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
- **Profile & Generation Binding Across Async Boundaries:** Bind async
  workflows spanning safety checks, metadata fetches, retries, or deferred
  execution (`WatchFolderMonitor`, RSS auto-imports, headless
  `PurePTIntentService`) to the originating `ServerProfile` and monotonic
  `profileEpoch` via `BackendProfileBinding.withBinding(...)`
  (`BackendProfileSnapshot`). Revalidate eligibility (`TorrentAddCheck`)
  immediately before each RPC mutation/retry so profile switches or credential
  edits cannot redirect in-flight operations.
- **qBittorrent WebUI API v2 Safety:** Keep `QBittorrentBackend` on an isolated
  ephemeral `URLSession` with `httpShouldHandleCookies = false`, parse both
  `SID` and port-qualified `QBT_SID_<port>` cookies
  (`QBittorrentBackend.SessionCookie`) via `HTTPCookie.cookies` while
  respecting reverse-proxy cookie paths, coalesce single-flight logins, guard
  403 re-auth with `sentSID`, and filter pseudo-trackers
  (`[DHT]`/`[PeX]`/`[LSD]`). Revalidate exact announce URLs before tracker
  edits/removals, select `url` vs `origUrl` by WebAPI version
  (`editTrackerFields`), refresh per-torrent `share_limit_action` before
  updating share limits (aborting pending writes on concurrent observation
  conflicts), and use `TorrentBackend.getTransferSpeeds(timeout:)` so
  CLI/Raycast status reports perform only one `getTorrents()` listing. Compute
  qBittorrent session counts incrementally on idle and sparse polls.
- **Safe Profile Persistence (`PurePTStore`):** Preserve existing Keychain
  secrets on metadata-only `upsertProfile` calls (`ProfileCredentialUpdate.keep`
  default) and use strict decoding (`loadPersistedProfilesStrict()`) before
  mutations so corrupt JSON fails closed instead of overwriting profiles.
- **Opt-In Fleet Monitoring:** Keep `ServerProfile.fleetMonitoringEnabled`
  default `false`; `FleetMonitor` runs on an isolated `URLSession` with
  per-profile backoff and generation tracking. Reject stale Fleet polls that
  would overwrite a newer unsafe PT Safe Mode status, track pending PT Safe Mode
  writes across paused polls/monitoring changes, and reject canceled enforcement
  before superseding safety checks.
- **v2.1 Automation, MCP, CLI & Ecosystem (`PurePTAutomationService`):**
  - Keep `purept-mcp` (`Sources/PurePTMCP`), `purept-cli` (`Sources/PurePTCLI`),
    and `PurePTWidget` (`Sources/PurePTWidget`) strictly backed by `PurePTCore`,
    deriving active versions via `PurePTBuildInfo.resolveVersion(...)` from
    trusted `knownBundleIdentifiers` (`Info.plist` / embedded
    `__TEXT,__info_plist`) with strict 3-part SemVer validation.
  - Route shared Turtle Mode cap validation, PT Safe Mode verify-and-enforce,
    and H&R-aware pause partitioning through `DaemonSafetyOperations`.
  - Keep all MCP/CLI JSON outputs recursively redacted via
    `PurePTAutomationService.encodeRedactedJSON`, build MCP
    `purept_list_torrents` summaries only for rows within the requested `limit`,
    enforce `allowExternalPauseOfProtected` H&R guardrails, and reserve only
    dispatched torrent IDs in `ReannounceRateLimiter` *before* RPC dispatch
    using cross-process file locking + `UserDefaults` coordination (with
    conditional commit/release and timeout expiry).
  - Throttle `WidgetSnapshotStore` disk writes (≥5s) and `WidgetCenter` reloads
    (≥60s on speed-only ticks, immediate on structural changes), build snapshots
    off `@MainActor` using precomputed H&R evaluations, coalesce pending writes
    to latest-only, and flush trailing pending speed updates on subsequent
    unchanged polls (`shouldFlushPendingWidgetSnapshot`). Reserve widget sample
    data strictly for previews, verify freshness (`WidgetStatusSnapshot.freshness`)
    against both telemetry and session checks (expiring unverified PT Safe
    badges), and preserve reloads across snapshot write failures.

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
  `redactSensitiveText`). Never leak passkeys (including path passkeys in
  CSV/JSON inventory exports), `SID=` / `QBT_SID_<port>=` cookies (including
  inside quoted `Cookie`/`Set-Cookie` values), or reuse Basic Auth credentials
  across server profiles on HTTP 409 retries.
- **Destructive Deletion & Cross-Seed Safety:** Before local data deletion
  (Disk Reclaimer and removal confirmation), require a fresh, complete
  collision/hardlink check (`RemovalSafetyProbe` + `PayloadSafetyAnalyzer`)
  against refreshed daemon inventory, fail closed on malformed file paths or
  unresolvable sibling directories, and cancel when batch targets disappear.
  Keep `PayloadSafetyAnalyzer` O(N) via indexed overlapping payload paths (no
  quadratic scans) and compute cancellable collision reports off `@MainActor`.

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
  - Preserve filtered/sorted torrent order on speed-only deltas when sort and
    filter keys (`TorrentSortComparator.sortKeyMatches`) are unchanged
    (rebuilding the cache when Transmission entries share an ID).
  - Keep disk I/O, transfer history persistence/export (retrying failed writes
    on the next flush), torrent piece hashing, RSS archive loading/encoding and
    rule evaluation, and removal reclaim estimates off `@MainActor`. Skip
    home-directory lookups in `LocalFilePathResolver` when normalizing daemon
    paths without tilde expansion.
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
- **Isolated Caches & Deterministic Async Tests:** Inject isolated cache
  instances (e.g., `TorrentRowPresentation.ErrorPresentationCache()`) instead
  of mutating shared static caches in parallel Swift Testing suites. Synchronize
  async/race tests with explicit request-entry signals, warm-up barriers, and
  bounded timeouts with cancellation cleanup (e.g., `updateCheckWaiters`)
  rather than sleeps.
- **Clean Integration Teardown:** Ensure tests leave no orphan
  `transmission-daemon` processes or `~/Library/Preferences/com.purept.*` files.

## Required Verification

Before committing or pushing, run:

1. `./Scripts/lint.sh` (or `./Scripts/lint.sh --fix`)
2. `./Scripts/run_tests.sh` (pass `--require-integration` and
   `--require-qbittorrent-integration` when changing RPC, daemon, or session
   logic)
3. `./Scripts/bundle_app.sh` and
   `./Scripts/smoke_test_app.sh --forbid-widget-extension PurePT.app`
   (provisioned Developer ID widget builds use `--require-widget-extension
   --require-widget-provisioning`)
4. When changing packaging, release, or Homebrew scripts/`Casks/purept.rb`:
   `./Scripts/test_packaging.sh` and `./Scripts/test_homebrew_tap.sh`
5. When changing `Extensions/Raycast`:
   `./Extensions/Raycast/scripts/test_raycast_extension.sh --require-typecheck`
   (matches Ubuntu CI; `npm --prefix Extensions/Raycast test` for unit-only
   checks; `Extensions/Browser/scripts/test_extension.sh` for Browser extension
   changes)
