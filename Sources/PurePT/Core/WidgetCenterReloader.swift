import Foundation
import PurePTCore

#if canImport(WidgetKit)
  import WidgetKit
#endif

/// Abstraction for notifying WidgetKit when `WidgetStatusSnapshot` updates on disk.
protocol WidgetCenterReloading: Sendable {
  func reloadStatusWidget()
}

/// Live WidgetKit timeline reloader used in interactive `PurePT.app` sessions.
struct LiveWidgetCenterReloader: WidgetCenterReloading {
  func reloadStatusWidget() {
    #if canImport(WidgetKit)
      WidgetCenter.shared.reloadTimelines(ofKind: WidgetStatusSnapshot.widgetKind)
    #endif
  }
}

/// No-op reloader used in unit tests and `PUREPT_SMOKE_TEST=1` launches.
struct NoopWidgetCenterReloader: WidgetCenterReloading {
  func reloadStatusWidget() {}
}
