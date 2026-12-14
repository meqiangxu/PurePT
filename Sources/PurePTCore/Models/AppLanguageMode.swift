import Foundation

/// User-selectable display language mode for all PurePT windows, sheets, and popovers.
public enum AppLanguageMode: String, CaseIterable, Codable, Identifiable, Sendable {
  /// Follow the operating system's language settings.
  case system
  /// Force English localization.
  case english = "en"
  /// Force Spanish localization.
  case spanish = "es"
  /// Force Simplified Chinese localization.
  case simplifiedChinese = "zh-Hans"

  /// `UserDefaults` key storing the persisted language mode raw value.
  public static let userDefaultsKey = "PurePT.languageMode"

  /// Stable identifier matching the raw mode string.
  public var id: String { rawValue }

  /// Explicit locale identifier, or `nil` when following the system language.
  public var localeIdentifier: String? {
    switch self {
    case .system:
      return nil
    case .english:
      return "en"
    case .spanish:
      return "es"
    case .simplifiedChinese:
      return "zh-Hans"
    }
  }

  /// Swift `Locale` corresponding to this language mode.
  public var locale: Locale {
    switch self {
    case .system:
      return .autoupdatingCurrent
    case .english:
      return Locale(identifier: "en")
    case .spanish:
      return Locale(identifier: "es")
    case .simplifiedChinese:
      return Locale(identifier: "zh-Hans")
    }
  }

  /// Locale used by SwiftUI views so `.system` stays synchronized with `L10n` without relaunch.
  public var effectiveLocale: Locale {
    effectiveLocale(systemLocale: L10n.currentLocale)
  }

  /// Computes the effective `Locale` given an explicit `systemLocale` tag.
  public func effectiveLocale(systemLocale: String) -> Locale {
    switch self {
    case .system:
      return L10n.locale(for: L10n.normalizeLocale(systemLocale))
    case .english:
      return L10n.locale(for: "en")
    case .spanish:
      return L10n.locale(for: "es")
    case .simplifiedChinese:
      return L10n.locale(for: "zh-Hans")
    }
  }

  /// `AppleLanguages` override array, or `nil` for `.system`.
  public var appleLanguagesOverride: [String]? {
    localeIdentifier.map { [$0] }
  }

  /// Display title shown in Settings pickers.
  public var label: String {
    switch self {
    case .system:
      return L10n.string("Follow System")
    case .english:
      // Autonym intentionally kept untranslated so users can always switch back to English.
      return "English"
    case .spanish:
      // Autonym intentionally kept untranslated so users can always switch to Spanish.
      return "Español"
    case .simplifiedChinese:
      // Autonym intentionally kept untranslated so users can always switch to Simplified Chinese.
      return "简体中文"
    }
  }

  /// Localized explanatory subtitle for Settings UI.
  public var subtitle: String {
    switch self {
    case .system:
      return L10n.string("Automatically matches your macOS System Settings language.")
    case .english:
      return L10n.string("Always displays PurePT in English.")
    case .spanish:
      return L10n.string("Always displays PurePT in Spanish.")
    case .simplifiedChinese:
      return L10n.string("Always displays PurePT in Simplified Chinese.")
    }
  }

  /// Loads the persisted `AppLanguageMode` from `userDefaults`, defaulting to `.system`.
  public static func loadPersisted(from userDefaults: UserDefaults = .standard) -> AppLanguageMode {
    guard let rawValue = userDefaults.string(forKey: userDefaultsKey),
      let mode = AppLanguageMode(rawValue: rawValue)
    else {
      return .system
    }
    return mode
  }
}
