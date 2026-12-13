import Foundation

/// User-selectable display language mode for all PurePT windows, sheets, and popovers.
enum AppLanguageMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case system
  case english = "en"
  case spanish = "es"
  case simplifiedChinese = "zh-Hans"

  static let userDefaultsKey = "PurePT.languageMode"

  var id: String { rawValue }

  var localeIdentifier: String? {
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

  var locale: Locale {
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
  var effectiveLocale: Locale {
    effectiveLocale(systemLocale: L10n.currentLocale)
  }

  func effectiveLocale(systemLocale: String) -> Locale {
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

  var appleLanguagesOverride: [String]? {
    localeIdentifier.map { [$0] }
  }

  var label: String {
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

  var subtitle: String {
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

  static func loadPersisted(from userDefaults: UserDefaults = .standard) -> AppLanguageMode {
    guard let rawValue = userDefaults.string(forKey: userDefaultsKey),
      let mode = AppLanguageMode(rawValue: rawValue)
    else {
      return .system
    }
    return mode
  }
}
