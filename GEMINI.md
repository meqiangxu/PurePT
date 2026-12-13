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
    `case let .foo(x)` — enforced by `./Scripts/lint.sh`).
- **macOS bash 3.2 (`set -u`) Compatibility:** Always expand potentially empty
  arrays as `${arr[@]+"${arr[@]}"}` instead of `"${arr[@]}"`.

## PT Compliance & Privacy Invariants

- **PT Safe Mode (Fail-Closed):** Preserve **PT Safe Mode**
  (`dht-enabled: false`, `pex-enabled: false`, `lpd-enabled: false`) as
  enabled-by-default. `SessionConfig` must decode both kebab-case and
  snake_case keys and default missing discovery flags to `true` (unsafe).
  Enforce PT Safe Mode across all entry points: interactive UI,
  `WatchFolderMonitor`, and headless `PurePTIntentService`.
- **Centralized Redaction:** Route all user-visible tracker/announce URLs,
  error messages, notifications, App Intents responses, and diagnostics through
  `SensitiveTextRedactor` (`redactTrackerURL` / `redactSensitiveText`). Never
  leak passkeys or reuse Basic Auth credentials across server profiles on HTTP
  409 retries.

## App Lifecycle, SwiftUI & Process Safety

- **Single Main Window & Headless Launches:** Keep the primary scene as
  `Window("PurePT", id: "main")` (not `WindowGroup`). Preserve
  `PurePTAppDelegate` headless launch detection so Shortcuts/App Intents do not
  activate the GUI window, and keep `PUREPT_SMOKE_TEST=1` isolated.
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
