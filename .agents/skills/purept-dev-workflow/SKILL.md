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
./Scripts/lint.sh                           # or --fix to auto-format Swift
./Scripts/test_homebrew_tap.sh              # validates Casks/purept.rb & tap sync
./Scripts/test_packaging.sh                 # validates bundle/smoke/notarize/package
./Extensions/Browser/scripts/test_extension.sh  # validates browser companion extension
npm --prefix Extensions/Raycast test            # validates Raycast extension (when Node/npm installed)
./Scripts/run_tests.sh --require-integration    # builds & tests PurePTCore, PurePT, PurePTWidget, purept-cli, purept-mcp
./Scripts/bundle_app.sh                       # bundles PurePT.app + Contents/Helpers/{purept,purept-mcp}; add --require-appintents on Xcode/CI
./Scripts/smoke_test_app.sh PurePT.app        # validates app + helpers + resources; add --require-appintents on Xcode/CI
```

- `--require-appintents` is enforced on `macos-15` CI/Release runners with Xcode
  and optional on CommandLineTools-only local Macs.

- Fast unit-only iteration (`PurePTCoreTests` + `PurePTTests`):
  `./Scripts/run_tests.sh --unit-only`
- Integration-only (requires `transmission-daemon`, override via
  `PUREPT_TRANSMISSION_DAEMON`): `./Scripts/run_tests.sh --integration-only`
- Static bundle check without GUI launch:
  `./Scripts/smoke_test_app.sh --skip-launch PurePT.app`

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
5. **Integration Tests:** Place daemon-backed tests in
   `Tests/PurePTIntegrationTests/` using `TransmissionDaemonHarness`.
   `Scripts/run_tests.sh` exports `PUREPT_IT_PREFIX` and reaps temp daemon dirs
   on exit.

## 3. Updating Localizations (`Localizable.xcstrings`)

1. Add or update keys in
   `Sources/PurePTCore/Resources/Localizable.xcstrings` with **all three**
   locales (`"en"`, `"es"`, and `"zh-Hans"`) `stringUnit` values, and **omit**
   `"extractionState": "manual"` (Xcode 26 / Swift 6.4+ `swiftbuild` runs
   `xcstringstool generate-symbols` on manual entries and fails on punctuation
   or case-colliding keys).
2. Keep printf format specifiers identical across locales (validated by
   `StringCatalog.formatSpecifiers(in:)` in unit tests).
3. Validate that `bundle_app.sh` generates and `plutil -lint`s
   `en.lproj/Localizable.strings`, `es.lproj/Localizable.strings`, and
   `zh-Hans.lproj/Localizable.strings`, and never leaves redundant
   `PurePT_PurePT.bundle` or `PurePT_PurePTCore.bundle` inside
   `Contents/Resources`.

## 4. App Bundle, Info.plist, AppIntents & Homebrew Cask Invariants

- **Two-Target / Multi-Target CLT Build:** When falling back to direct `swiftc`,
  `bundle_app.sh` builds `Sources/PurePTCore` into a static library
  (`libPurePTCore.a`) + `PurePTCore.swiftmodule` first, then links it into
  `PurePT`, `Contents/Helpers/purept` (`Sources/PurePTCLI`),
  `Contents/Helpers/purept-mcp` (`Sources/PurePTMCP`), and typechecks
  `Sources/PurePTWidget` (and passes `-I` during AppIntents const-value
  extraction).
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
- **Resources & Sparkle 2:** `bundle_app.sh` bundles
  `Sources/PurePTCore/Resources/TrackerErrorDictionary.json` and
  `smoke_test_app.sh` validates it (must be valid JSON with `"entries"`).
  When `--require-sparkle` is passed, both scripts enforce `otool -L` linkage
  against `Sparkle.framework`, embedded `Contents/Frameworks/Sparkle.framework`,
  and `@executable_path/../Frameworks` without `/.build/` rpaths.
- **Homebrew Cask:** Keep `Casks/purept.rb` aligned with
  `Scripts/render_homebrew_cask.sh` (including `depends_on arch: :arm64` and
  `depends_on macos: ">= :sonoma"`), and verify with `ruby -c Casks/purept.rb`
  and `./Scripts/test_homebrew_tap.sh`.
