---
name: purept-dev-workflow
description: >-
  Run PurePT's full build, lint, unit/integration test, smoke test,
  localization catalog, and release/Homebrew Cask workflows. Use when adding
  tests, editing Localizable.xcstrings, modifying bundle/release/Cask scripts,
  or running CI-parity verification in PurePT.
---

# PurePT Development & Verification Workflow

## 1. CI-Parity Verification Matrix

Run these in order to match `.github/workflows/ci.yml`:

```bash
./Scripts/lint.sh                           # or --fix to auto-format Swift (CI also checks TMPDIR for leaked temp files)
./Scripts/test_homebrew_tap.sh              # validates Casks/purept.rb & tap sync
PUREPT_SKIP_FULL_LINT_IN_PKG_TEST=1 ./Scripts/test_packaging.sh  # validates bundle/smoke/notarize/package (skips duplicate full lint)
./Extensions/Browser/scripts/test_extension.sh  # validates browser companion extension
./Extensions/Raycast/scripts/test_raycast_extension.sh --require-typecheck  # runs in a separate ubuntu-latest CI job
./Scripts/run_tests.sh --require-integration --require-qbittorrent-integration  # builds & tests all targets + live daemons
./Scripts/bundle_app.sh                       # bundles PurePT.app + Contents/Helpers/{purept,purept-mcp}; add --require-appintents on Xcode/CI
./Scripts/smoke_test_app.sh --forbid-widget-extension PurePT.app  # add --require-appintents on Xcode/CI
```

- `.github/workflows/ci.yml` skips draft PRs and runs a fail-closed `changes`
  job (`docs_only`) that skips macOS/Raycast jobs for docs-only PRs (`docs_re`
  covers root/docs/extension/iOS documentation, `Assets/readme/**`,
  `Assets/screenshots/**`, and `.github/` templates/`FUNDING.yml`, whereas
  `.agents/` is not included so skill edits run full CI).
  `.github/workflows/ci-ios.yml` excludes `iOS/README*.md`,
  `iOS/CHANGELOG*.md`, and `iOS/docs/**` from its `pull_request.paths` trigger.
- `test_raycast_extension.sh --require-typecheck` enforces
  `PUREPT_REQUIRE_TYPESCRIPT=1 node --test`, `tsc --noEmit` (including
  `raycast-env.d.ts`), ESLint v9 flat config (`eslint.config.js`,
  `--max-warnings 0`), and Prettier `--check`.
- `Extensions/Browser/scripts/test_extension.sh` covers Node tests, Python
  `unittest`, shell checks, `SafariWebExtensionHandler.swift`
  compile/test/lint, and Chrome/Safari packaging checks.
- `--require-appintents` is enforced on `macos-15` CI/Release runners with Xcode
  and optional on CommandLineTools-only local Macs.
- For provisioned Developer ID releases embedding the widget extension, pass
  `--require-widget-extension --require-widget-provisioning` instead of
  `--forbid-widget-extension`.
- **qBittorrent daemon discovery (`--require-qbittorrent-integration`):** Checks
  `PUREPT_QBITTORRENT_DAEMON`, `qbittorrent-nox` on `PATH`, Homebrew/MacPorts
  paths, and `/Applications/qbittorrent.app` (or `~/Applications`). Install a
  SHA-256-verified copy with `./Scripts/install_qbittorrent.sh` (supports
  `--cache-dmg <path>` and `--dest-dir <dir>`).
- **CLT missing-`Testing` fallback:** `run_tests.sh` uses a narrow classifier
  to fall back to direct `swiftc` only when SwiftPM reports isolated missing
  `Testing` module diagnostics on CommandLineTools (with CLT
  `Testing.framework` and plugin present), preserving real compiler and test
  failures.

- Fast unit-only iteration (`PurePTCoreTests` + `PurePTTests`):
  `./Scripts/run_tests.sh --unit-only`
- Integration-only (requires `transmission-daemon`, override via
  `PUREPT_TRANSMISSION_DAEMON`): `./Scripts/run_tests.sh --integration-only`
- Static bundle check without GUI launch:
  `./Scripts/smoke_test_app.sh --skip-launch PurePT.app`

### iOS / iPadOS Verification (`iOS/PurePTMobile.xcodeproj`)

- Simulator build-for-testing (no signing required):
  `xcodebuild -project iOS/PurePTMobile.xcodeproj -scheme PurePTMobile -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build-for-testing`
- `PurePTMobile` unit tests (run on both resolved iPhone & iPad simulator UDIDs):
  `xcodebuild -project iOS/PurePTMobile.xcodeproj -scheme PurePTMobile -destination "platform=iOS Simulator,id=<UDID>" CODE_SIGNING_ALLOWED=NO test`
- Shared `PurePTCoreTests` on iOS Simulator (serial avoids timer flakiness):
  `xcodebuild -scheme PurePTCoreTests -parallel-testing-enabled NO -destination "platform=iOS Simulator,id=<IPHONE_UDID>" CODE_SIGNING_ALLOWED=NO test`
- Unsigned device compile gate:
  `xcodebuild -project iOS/PurePTMobile.xcodeproj -scheme PurePTMobile -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`
- For dynamic UDID resolution, Xcode 16.4/Simulator test gotchas, Share
  Extension, StoreKit 2, and `release-ios.yml`, use the `purept-ios-dev` skill.

## 2. Writing Parallel-Safe Swift Tests

1. **`PurePTCoreTests` Boundary:** Place pure domain, RPC backend, store, and
   fleet tests in `Tests/PurePTCoreTests/` with zero `AppKit`/`SwiftUI`/
   `Sparkle` imports (enforced by `PurePTCoreBoundaryTests`).
2. **Isolated `UserDefaults`:** Use `TestUserDefaults.makeIsolated(scope:)`
   (backed by `InMemoryUserDefaults`, never writes plists to disk) and clean up
   with `defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }`.
3. **Isolated `AppState`:** Initialize with
   `AppState(userDefaults: defaults, autoStartPolling: false)` so polling does
   not start and notification delivery defaults to Noop.
4. **Isolated Locale Tests:** Use `L10n.withLanguageMode(.simplifiedChinese) { ... }`
   (or async overload) instead of mutating `L10n.setLanguageMode(...)`, because
   Swift Testing runs suites in parallel.
5. **Isolated Presentation Caches & Deterministic Sync:** Inject fresh cache
   instances (e.g., `TorrentRowPresentation.ErrorPresentationCache()`) rather
   than clearing shared static caches. Synchronize async/race tests with
   explicit request-entry signals, warm-up polls, and bounded waits with
   cancellation cleanup instead of sleeps.
6. **Integration Tests:** Place daemon-backed tests in
   `Tests/PurePTIntegrationTests/` using `TransmissionDaemonHarness` or
   `QBittorrentDaemonHarness`. `Scripts/run_tests.sh` exports `PUREPT_IT_PREFIX`
   and reaps temp daemon dirs on exit.

## 3. Updating Localizations (`Localizable.xcstrings`)

1. Add or update keys in
   `Sources/PurePTCore/Resources/Localizable.xcstrings` with **all three**
   locales (`"en"`, `"es"`, and `"zh-Hans"`) `stringUnit` values, and **omit**
   `"extractionState": "manual"` (Xcode 26 / Swift 6.4+ `swiftbuild` runs
   `xcstringstool generate-symbols` on manual entries and fails on punctuation
   or case-colliding keys).
2. Keep printf format specifiers identical across locales (validated by
   `StringCatalog.formatSpecifiers(in:)` in unit tests), and preserve exact
   `Localizable.xcstrings` JSON formatting when editing to avoid noisy diffs.
3. Validate that `bundle_app.sh` generates and `plutil -lint`s
   `en.lproj/Localizable.strings`, `es.lproj/Localizable.strings`, and
   `zh-Hans.lproj/Localizable.strings`, and never leaves redundant
   `PurePT_PurePT.bundle` or `PurePT_PurePTCore.bundle` inside
   `Contents/Resources`.

## 4. App Bundle, Info.plist, AppIntents & Homebrew Cask Invariants

- **Two-Target / Multi-Target CLT Build:** When falling back to direct `swiftc`,
  `bundle_app.sh` builds `Sources/PurePTCore` into a static library
  (`libPurePTCore.a`) + `PurePTCore.swiftmodule` first, then reuses that module
  to link `PurePT`, `Contents/Helpers/purept` (`Sources/PurePTCLI`),
  `Contents/Helpers/purept-mcp` (`Sources/PurePTMCP`), and parallelize
  `Sources/PurePTWidget` builds/typechecks (and passes `-I` during AppIntents
  const-value extraction).
- **ATS (`Info.plist`):** Keep `NSAllowsArbitraryLoads = true` and **do not**
  add `NSAllowsLocalNetworking` (their combination blocks remote HTTP RPC
  servers on macOS; asserted by `smoke_test_app.sh`).
- **Document & URL Handling:** Preserve `org.bittorrent.torrent`
  (`UTImportedTypeDeclarations` + `CFBundleDocumentTypes` with
  `LSHandlerRank = Default`) and the `magnet` and `purept` (`purept://`) URL
  schemes.
- **AppIntents Metadata:** `bundle_app.sh` extracts `Metadata.appintents`
  (`extract.actionsdata` + `version.json`) via `appintentsmetadataprocessor`
  when available (enforce with `--require-appintents`).
- **WidgetKit Release Variant Gating:** Only embed
  `PurePTWidgetExtension.appex` for provisioned Developer ID releases via
  `--embed-widget-extension --host-provision-profile <p> --widget-provision-profile <p>`.
  Verify provisioned builds with `smoke_test_app.sh --require-widget-extension
  --require-widget-provisioning` and unprovisioned/ad-hoc builds with
  `--forbid-widget-extension`.
- **Widget Core Cache Fingerprinting:** `bundle_app.sh` invalidates cached
  app-extension `libPurePTCore.a` builds via `.purept-core.fingerprint`
  (`compute_widget_core_fingerprint` hashing arch, compiler version, SDK path +
  `SDKSettings.plist`, opt flag, and sorted `Sources/PurePTCore/*.swift`
  digests).
- **Sparkle `sign_update` & DMG Retry Hardening:** `generate_appcast.sh`
  deterministically searches `*/bin/sign_update` excluding
  `*/old_dsa_scripts/*`, and `package_release.sh` retries transient
  `hdiutil create` `'Resource busy'` failures (configurable via
  `PUREPT_HDIUTIL_RETRY_SLEEP_SECONDS`).
- **Helper Version Alignment & Concurrent Build Isolation:**
  `bundle_app.sh --version <semver>` embeds `__TEXT,__info_plist` into
  `Contents/Helpers/purept` and `Contents/Helpers/purept-mcp` and isolates
  concurrent build directories; `smoke_test_app.sh` validates strict 3-part
  SemVer alignment across the app and helpers.
- **Resources & Sparkle 2:** `bundle_app.sh` bundles
  `Sources/PurePTCore/Resources/TrackerErrorDictionary.json` and
  `smoke_test_app.sh` validates it (must be valid JSON with `"entries"`).
  When `--require-sparkle` is passed, both scripts enforce `otool -L` linkage
  against `Sparkle.framework`, embedded `Contents/Frameworks/Sparkle.framework`,
  and `@executable_path/../Frameworks` without `/.build/` rpaths.
- **Homebrew Cask:** Keep `Casks/purept.rb` aligned with
  `Scripts/render_homebrew_cask.sh` (including `depends_on arch: :arm64` and
  `depends_on macos: ">= :sonoma"`). Pass `--app <staged PurePT.app>` to
  `Scripts/render_homebrew_cask.sh` and `Scripts/sync_homebrew_tap.sh` so
  `binary` stanzas (`purept`, `purept-mcp`) are validated against actual staged
  helpers (and omitted for legacy releases); `sync_homebrew_tap.sh` blocks
  publishing `binary` stanzas without `--app`. Verify with
  `ruby -c Casks/purept.rb` and `./Scripts/test_homebrew_tap.sh`.
