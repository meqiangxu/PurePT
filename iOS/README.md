# PurePT for iOS and iPadOS

Native SwiftUI remote controller target for iOS 17+ and iPadOS 17+ linked directly against the
shared `PurePTCore` Swift package. No paid Apple Developer capabilities, AppKit, Sparkle, desktop
helpers, or embedded BitTorrent engine are included in the mobile binary.

## Prerequisites

- Xcode 16 or newer with the iOS 17+ SDK (and an iOS Simulator runtime to run booted simulators).
- A clean checkout of this repository. The Xcode project references the local root Swift package
  (`..`) and links only `PurePTCore` and its resources (`PurePT_PurePTCore.bundle`).

## Simulator Builds & Tests (Clean Checkout)

No signing configuration is required for Simulator builds.

```bash
# Compile app and unit tests for any iOS/iPadOS Simulator (no runtime required)
xcodebuild \
  -project iOS/PurePTMobile.xcodeproj \
  -scheme PurePTMobile \
  -destination 'generic/platform=iOS Simulator' \
  build-for-testing

# Run app unit tests on an installed iPhone Simulator
xcodebuild \
  -project iOS/PurePTMobile.xcodeproj \
  -scheme PurePTMobile \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  test

# Run app unit tests on an installed iPad Simulator
xcodebuild \
  -project iOS/PurePTMobile.xcodeproj \
  -scheme PurePTMobile \
  -destination 'platform=iOS Simulator,name=iPad (10th generation)' \
  test

# Run shared PurePTCore tests against iOS Simulator
xcodebuild \
  -scheme PurePTCoreTests \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  test
```

## Personal Team Physical Device Build

Free Personal Teams can build and run PurePT on a personal iPhone or iPad without editing any
tracked files:

1. Copy the local override template:
   ```bash
   cp iOS/Config/Local.xcconfig.example iOS/Config/Local.xcconfig
   ```
2. Edit `iOS/Config/Local.xcconfig` (gitignored) and set your Team ID and a unique bundle ID:
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_PERSONAL_TEAM_ID
   PUREPT_IOS_BUNDLE_ID = com.yourname.purept.ios
   ```
   Keep the template's two empty entitlement overrides for a Personal Team. If upgrading an
   existing local configuration, add both assignments below. Paid teams provisioning the
   Share Extension should remove both overrides to use the shared entitlements.
   ```xcconfig
   PUREPT_IOS_HOST_ENTITLEMENTS =
   PUREPT_IOS_SHARE_EXT_ENTITLEMENTS =
   ```
   Defaults live in `iOS/Config/Base.xcconfig` (`PUREPT_IOS_BUNDLE_ID = com.purept.ios`), and
   `iOS/Config/Tests.xcconfig` derives `$(PUREPT_IOS_BUNDLE_ID).tests` for `PurePTMobileTests`.
   Because both configs include `Local.xcconfig`, your overrides apply cleanly across app and
   test targets in Debug and Release builds.
3. Open `iOS/PurePTMobile.xcodeproj` in Xcode, select your connected iPhone or iPad, and run.
4. On the device, trust your Personal Team certificate under
   **Settings -> General -> VPN & Device Management**.
5. If connecting to a LAN server in later milestones, approve the Local Network permission prompt
   (`NSLocalNetworkUsageDescription`).

To verify device compilation without signing (for CI):

```bash
xcodebuild \
  -project iOS/PurePTMobile.xcodeproj \
  -scheme PurePTMobile \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

## Credential-Free Verification

The foundation shell can verify both `PurePTCore` resource lookup and a stubbed `TorrentBackend`
request without real server credentials:

- **In-app**: Tap **Re-check Core Resources** to verify `Localizable.xcstrings` and
  `TrackerErrorDictionary.json`, then tap **Run Stubbed Backend Probe** to execute `getSession()`
  and `getSessionStats()` against `StubTorrentBackend`.
- **Launch flag**: Pass `--use-stub-backend` in Xcode's Run scheme arguments or set
  `PUREPT_MOBILE_STUB_BACKEND=1` to boot `MobileAppEnvironment.stub()` as the default backend.

## Local StoreKit 2 Testing (`#352`)

PurePT Mobile Pro uses one non-consumable StoreKit 2 product (`com.purept.ios.pro`) shared across
iPhone and iPad:

- **Launch StoreKit configuration**: `iOS/PurePTMobile/StoreKit/PurePTMobile.storekit`
  (linked in `PurePTMobile.xcscheme` `LaunchAction` and test target resources only — never bundled
  into `PurePTMobile.app`).
- **Standard-price test fixture**: `iOS/PurePTMobileTests/Resources/PurePTMobileStandardPrice.storekit`
  (verifies launch purchases remain unlocked after switching from launch to standard pricing).
- **Pre-launch App Store Connect checklist**:
  - Product ID: `com.purept.ios.pro` (Non-Consumable, shared iPhone & iPad)
  - China mainland (`CN` / `CNY`): launch offer **¥18**, standard **¥38**
  - United States (`US` / `USD`): launch offer **US$2.99**, standard **US$5.99**
  - Confirm available storefront price points and offer end date in App Store Connect before launch.
  - UI always displays the localized price returned by StoreKit 2.
  - Verify sandbox purchase, reinstall, restore on iPad, price change, offline relaunch, refund,
    and App Group entitlement parity with the Share Extension (`#350`).

## iOS CI Contract (`#358`)

For `.github/workflows/ci-ios.yml`:

- **Project**: `iOS/PurePTMobile.xcodeproj`
- **Scheme**: `PurePTMobile`
- **iPhone & iPad Simulator destinations**:
  - `platform=iOS Simulator,name=iPhone 16` (or runner-available iPhone model)
  - `platform=iOS Simulator,name=iPad (10th generation)` (or runner-available iPad model)
- **Device compile gate**: `-destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`
- **Core package test gate**: `-scheme PurePTCoreTests -destination 'platform=iOS Simulator,name=iPhone 16' test`
- **Isolation**: PR simulator builds must require zero signing certificates or App Store Connect
  credentials, and must leave the existing macOS `ci.yml` and `release.yml` untouched.

### Safari & Files Share Extension (`#350`)

PurePT includes `PurePTShareExtension` (`$(PUREPT_IOS_BUNDLE_ID).share`) embedded in
`PurePTMobile.app/PlugIns/PurePTShareExtension.appex`:

- **Shared capabilities (paid Apple Developer Program)**:
  - Host (`iOS/PurePTMobile/PurePTMobile.entitlements`) and Share Extension
    (`iOS/PurePTShareExtension/PurePTShareExtension.entitlements`) declare matching
    `com.apple.security.application-groups` (`$(PUREPT_IOS_APP_GROUP)`, default
    `group.com.purept.shared`) and `keychain-access-groups`
    (`$(AppIdentifierPrefix)$(PUREPT_IOS_KEYCHAIN_ACCESS_GROUP_SUFFIX)`, default
    `$(AppIdentifierPrefix)com.purept.shared`).
  - Only credential-free server metadata, presets, category rules, PT safety/H&R settings,
    appearance/language settings, and the Mobile Pro entitlement mirror are written to the App
    Group container. RPC passwords remain strictly in Keychain.
- **Personal Team overrides**:
  - Free Personal Teams cannot provision App Groups or shared Keychain Access Groups. Leave
    `PUREPT_IOS_HOST_ENTITLEMENTS` and `PUREPT_IOS_SHARE_EXT_ENTITLEMENTS` empty in
    `iOS/Config/Local.xcconfig` when running on a Personal Team device.
- **Signed-device verification checklist**:
  - [ ] Share a `.torrent` file from Files and Safari to both Transmission and qBittorrent.
  - [ ] Share a `magnet:` link and text containing a `magnet:` URI.
  - [ ] Confirm protected tracker URLs redact passkeys/query strings in the preview and errors.
  - [ ] Test with a cold host app, no saved directory presets, cancelled submission, offline
        destination, duplicate taps, and rapid server switching (verifying zero duplicate adds).
  - [ ] Test Free and refunded/revoked Pro states (confirming Share Extension blocks RPC dispatch
        and points users to free manual import in PurePT).

### Siri, App Intents & Shortcuts Release Checklist (`#392`)

Before shipping an iOS/iPadOS release, verify on both **iPhone** and **iPad**:

- [ ] All four read-only actions appear in Shortcuts (`Get Transfer Status`, `Check Errors`,
  `Check PT Safety`, `Check H&R Protection`), with no pause/resume/reannounce/remove/switch-server
  or settings-mutation actions exposed.
- [ ] English phrases (`"Check PurePT status"`, `"Check PurePT errors"`,
  `"Check PurePT PT safety"`, `"Check PurePT H and R protection"`) and Simplified Chinese phrases
  (`"检查 PurePT 状态"`, `"检查 PurePT 异常"`, `"检查 PurePT PT 安全"`, `"检查 PurePT H&R 保护"`)
  invoke the matching intent via Siri.
- [ ] Cold launch via Siri/Shortcuts returns spoken dialog, snippet UI, and structured output
  without opening the main PurePT window; only an explicit tap on `Open Errors in PurePT`
  opens `purept://errors` onto the filtered Errors list.
- [ ] Chained Shortcuts consume structured output fields (`availability`, `observedAt`, rates,
  counts, `safetyStatus`, `dhtState`/`pexState`/`lpdState`, `ruleStatus`, `protectedTaskCount`,
  `nearestRemainingSeconds`, `nearestObligationSummary`) matching in-app values and units.
- [ ] Locked-device / unauthenticated execution prompts for local authentication and reveals zero
  server names, addresses, torrent names, tracker hosts, paths, raw errors, or credentials.
- [ ] Missing server profile prompts to select a server (never falls back to localhost); unknown
  or disabled H&R rules are distinguished from zero protected tasks.
- [ ] Behavior is identical with **Apple Intelligence disabled** and without a Pro purchase or
  account.
