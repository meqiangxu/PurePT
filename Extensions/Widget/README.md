# PurePT WidgetKit Extension Packaging Template

`Sources/PurePTWidget` provides the WidgetKit `TimelineProvider`, `PurePTStatusWidget`, and `PurePTWidgetBundle` backed by redacted snapshots from `WidgetSnapshotStore`.

## App Group & Signing Requirements

macOS WidgetKit extensions (`.appex`) must be sandboxed and embedded in `PurePT.app/Contents/PlugIns/PurePTWidgetExtension.appex` with a matching Developer ID or Apple Development Team App Group entitlement:

1. Enable App Groups on both `PurePT` (`com.purept.app`) and `PurePTWidgetExtension` (`com.purept.app.widget`) using `$(TeamIdentifierPrefix)group.com.purept.shared` (see `PurePTWidget.entitlements`).
2. Add `PurePTWidgetExtensionMain.swift`, `Info.plist`, and `PurePTWidget.entitlements` to the Xcode WidgetKit extension target linking `PurePTWidget` and `PurePTCore`.
3. Ad-hoc CLI builds (`./Scripts/bundle_app.sh`) continue to publish redacted snapshots via `WidgetSnapshotStore` without requiring a paid Apple Developer provisioning profile.
