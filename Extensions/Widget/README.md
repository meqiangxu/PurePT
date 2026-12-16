# PurePT WidgetKit Extension Packaging Template

`Sources/PurePTWidget` provides the WidgetKit `TimelineProvider`, `PurePTStatusWidget`, and `PurePTWidgetBundle` backed by redacted snapshots from `WidgetSnapshotStore`.

## App Group & Signing Requirements

macOS WidgetKit extensions (`.appex`) must be sandboxed and embedded in `PurePT.app/Contents/PlugIns/PurePTWidgetExtension.appex` with a matching Developer ID or Apple Development Team App Group entitlement:

1. Use `PurePT.entitlements` on `PurePT` (`com.purept.app`) and `PurePTWidget.entitlements` on `PurePTWidgetExtension` (`com.purept.app.widget`) declaring `$(TeamIdentifierPrefix)group.com.purept.shared`.
2. `PurePTStore.resolveAppGroupIdentifier()` automatically matches `PUREPT_APP_GROUP`, embedded `com.apple.security.application-groups` entitlements, or `Info.plist` `PurePTAppGroupIdentifier` (falling back to `group.com.purept.shared`).
3. To embed and sign the `.appex` from CLI, pass `--sign-identity`, `--team-id` (if not embedded in identity), and `--embed-widget-extension` to `./Scripts/bundle_app.sh`.
4. Ad-hoc CLI builds (`./Scripts/bundle_app.sh`) continue to publish redacted snapshots via `WidgetSnapshotStore` without requiring a paid Apple Developer provisioning profile.
