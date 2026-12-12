import AppKit
import Foundation

/// Abstraction over `NSApp.appearance` updates so `AppState` remains unit-testable.
@MainActor
protocol AppAppearanceApplying: AnyObject {
  func apply(_ mode: AppAppearanceMode)
}

/// Headless no-op appearance applier used in unit tests to avoid mutating global `NSApp`.
@MainActor
final class NoopAppearanceApplier: AppAppearanceApplying {
  func apply(_ mode: AppAppearanceMode) {}
}

/// Synchronizes `NSApp.appearance` with the active `AppAppearanceMode`.
@MainActor
final class SystemAppearanceController: AppAppearanceApplying {
  func apply(_ mode: AppAppearanceMode) {
    guard let app = NSApp else { return }
    app.appearance = mode.nsAppearance
  }
}
