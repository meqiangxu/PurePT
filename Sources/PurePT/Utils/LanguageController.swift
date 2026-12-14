import Foundation
import PurePTCore

/// Abstraction over in-app localization and `AppleLanguages` updates so `AppState` is testable.
@MainActor
protocol AppLanguageApplying: AnyObject {
  func apply(_ mode: AppLanguageMode, syncAppleLanguages: Bool)
}

/// Headless no-op language applier used in unit and smoke tests to avoid mutating global state.
@MainActor
final class NoopLanguageApplier: AppLanguageApplying {
  func apply(_ mode: AppLanguageMode, syncAppleLanguages: Bool) {}
}

/// Synchronizes `L10n` runtime overrides and `AppleLanguages` with `AppLanguageMode`.
@MainActor
final class SystemLanguageController: AppLanguageApplying {
  static let appleLanguagesKey = "AppleLanguages"

  private let userDefaults: UserDefaults
  private let applyOverride: @Sendable (AppLanguageMode) -> Void

  init(
    userDefaults: UserDefaults = .standard,
    applyOverride: @escaping @Sendable (AppLanguageMode) -> Void = { L10n.setLanguageMode($0) }
  ) {
    self.userDefaults = userDefaults
    self.applyOverride = applyOverride
  }

  func apply(_ mode: AppLanguageMode, syncAppleLanguages: Bool) {
    applyOverride(mode)
    guard syncAppleLanguages else { return }
    if let languages = mode.appleLanguagesOverride {
      userDefaults.set(languages, forKey: Self.appleLanguagesKey)
    } else {
      userDefaults.removeObject(forKey: Self.appleLanguagesKey)
    }
  }
}
