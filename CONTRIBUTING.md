# Contributing to PurePT

Thank you for contributing to **PurePT**! Please follow the guidelines below so changes stay consistent, safe for Private Trackers, and compatible with CI.

## Prerequisites

- **macOS 14.0+ (Sonoma)** with **full Xcode (Swift 6+)** recommended (matches `macos-15` CI; required for `bundle_app.sh --require-appintents` and Safari Web Extension conversion).
- **Command Line Tools-only Macs (Swift 6+)** are supported for local development (`./Scripts/run_tests.sh` automatically falls back to direct `swiftc` when SwiftPM cannot find CLT's `Testing` module).
- **Optional:**
  - `transmission-cli` (`brew install transmission-cli`) and `qBittorrent` / `qbittorrent-nox` for daemon-backed integration tests.
  - Node.js & `npm` for `Extensions/Browser` and `Extensions/Raycast`.

## Coding Standards & Architecture

- **Swift Style:** Follow the Google Swift Style Guide (2-space indent, ≤ 100-column lines, no force unwraps, no `try!`, place `let` inside enum case patterns as `case .foo(let x)`). Keep `.swift-format` compatible with Swift 6.1 CI toolchains.
- **Shell Style:** Follow the Google Shell Style Guide (≤ 80-column lines, `readonly`, `local`, `main "$@"`, `err()` to stderr, `[[ ... ]]`). Keep scripts macOS bash 3.2 (`set -u`) compatible by expanding potentially empty arrays as `${arr[@]+"${arr[@]}"}`.
- **Strict `PurePTCore` Boundary:** `Sources/PurePTCore` is a cross-platform library (`macOS 14+`, `iOS 17+`) and must not import `AppKit`, `SwiftUI`, `Sparkle`, `ServiceManagement`, `UserNotifications`, or `AppIntents`.
- **PT Compliance & Privacy:** Preserve fail-closed PT Safe Mode across all entry points, route all URLs/errors/exports through `SensitiveTextRedactor`, and keep destructive operations gated behind fresh collision/hardlink checks.

## Testing & Localization

- **Isolated `UserDefaults`:** Always use `TestUserDefaults.makeIsolated(scope:)` (`InMemoryUserDefaults`) with `defer { TestUserDefaults.cleanup(defaults:suiteName:) }` and initialize `AppState(userDefaults: defaults, autoStartPolling: false)`.
- **Parallel-Safe Localization Tests:** Use `L10n.withLanguageMode(...)` (`@TaskLocal`) instead of mutating global `L10n.setLanguageMode(...)`.
- **Updating `Localizable.xcstrings`:** Provide all three locales (`en`, `es`, `zh-Hans`) with matching printf format specifiers, and omit `"extractionState": "manual"` (required for Swift 6.4+ `swiftbuild`).

## Verification Before Opening a PR

Run the checks matching your changes (see [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md)):

```bash
./Scripts/lint.sh
./Scripts/run_tests.sh                     # add --require-integration --require-qbittorrent-integration for RPC/daemon changes
./Scripts/bundle_app.sh                    # add --require-appintents on full Xcode
./Scripts/smoke_test_app.sh --forbid-widget-extension PurePT.app
```

When modifying packaging, release, or Homebrew Cask scripts:

```bash
./Scripts/test_packaging.sh
./Scripts/test_homebrew_tap.sh
```

When modifying companion extensions:

```bash
./Extensions/Browser/scripts/test_extension.sh
./Extensions/Raycast/scripts/test_raycast_extension.sh --require-typecheck
```

## Security Issues

Do not report security vulnerabilities in public issues. See [`SECURITY.md`](SECURITY.md) for private disclosure instructions.
