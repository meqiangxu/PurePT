# PurePT WidgetKit Extension Packaging Template

`Sources/PurePTWidget` provides the WidgetKit `TimelineProvider`, `PurePTStatusWidget`, and `PurePTWidgetBundle` backed by redacted snapshots from `WidgetSnapshotStore`.

## Supported Distribution Variants

- **Developer ID + Provisioning Profiles (supported for live WidgetKit):**
  Embed `PurePTWidgetExtension.appex` and matching Developer ID provisioning profiles for both `com.purept.app` (`PurePT.app/Contents/embedded.provisionprofile`) and `com.purept.app.widget` (`PurePTWidgetExtension.appex/Contents/embedded.provisionprofile`) authorizing `<TEAM_ID>.group.com.purept.shared`. Each profile must list its signing certificate and can authorize the group explicitly or through the macOS `<TEAM_ID>.*` wildcard. Verify installation and App Group snapshot sharing on a clean Mac before announcing live WidgetKit support for a release.
- **Ad-hoc / Unprovisioned Releases (omits `.appex`):**
  Default GitHub Releases (when Developer ID signing or provisioning secrets are absent) and ad-hoc CLI builds (`./Scripts/bundle_app.sh`) omit `PurePTWidgetExtension.appex` and enforce `--forbid-widget-extension` in `smoke_test_app.sh`. Users cannot install a desktop widget from those bundles. Homebrew installs the same DMG as the corresponding GitHub Release.

`WidgetSnapshotStore` attempts to save redacted `0o600` snapshots as `widget-snapshot.json` in the App Group container. It selects `~/Library/Application Support/PurePT/widget-snapshot.json` only when no container URL resolves. A failed write does not trigger a retry in Application Support.

## App Group & Signing Requirements

macOS WidgetKit extensions (`.appex`) must be sandboxed and embedded in `PurePT.app/Contents/PlugIns/PurePTWidgetExtension.appex` with a matching Developer ID or Apple Development Team App Group entitlement and provisioning profile:

1. Use `PurePT.entitlements` on `PurePT` (`com.purept.app`) and `PurePTWidget.entitlements` on `PurePTWidgetExtension` (`com.purept.app.widget`) declaring `$(TeamIdentifierPrefix)group.com.purept.shared`.
2. `PurePTStore.resolveAppGroupIdentifier()` automatically matches `PUREPT_APP_GROUP`, embedded `com.apple.security.application-groups` entitlements, or `Info.plist` `PurePTAppGroupIdentifier` (falling back to `group.com.purept.shared`).
3. To embed, provision, and sign the `.appex` from CLI:
   ```bash
   ./Scripts/bundle_app.sh \
     --sign-identity "Developer ID Application: <Name> (<TEAM_ID>)" \
     --team-id "<TEAM_ID>" \
     --embed-widget-extension \
     --host-provision-profile /path/to/host.provisionprofile \
     --widget-provision-profile /path/to/widget.provisionprofile
   ./Scripts/smoke_test_app.sh \
     --require-widget-extension \
     --require-widget-provisioning \
     PurePT.app
   ```
4. Ad-hoc packaging fixtures (`./Scripts/bundle_app.sh --team-id ABC123DEF4 --embed-widget-extension` in `test_packaging.sh`) only verify compilation, plist/localization structure, and rendered entitlements — **not** live macOS WidgetKit loading or App Group container sharing.
