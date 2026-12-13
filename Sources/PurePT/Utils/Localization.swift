import Foundation
import OSLog

/// Parsed representation of an Xcode String Catalog (`Localizable.xcstrings`).
struct StringCatalog: Codable, Equatable, Sendable {
  struct StringEntry: Codable, Equatable, Sendable {
    let extractionState: String?
    let localizations: [String: LocalizationValue]?
  }

  struct LocalizationValue: Codable, Equatable, Sendable {
    let stringUnit: StringUnit?
  }

  struct StringUnit: Codable, Equatable, Sendable {
    let state: String?
    let value: String
  }

  let sourceLanguage: String
  let version: String
  let strings: [String: StringEntry]

  /// Loads and decodes a `.xcstrings` JSON catalog from disk.
  static func load(from url: URL) throws -> StringCatalog {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(StringCatalog.self, from: data)
  }

  /// Returns the localized string for `key` in `locale`, falling back to `sourceLanguage`.
  func localizedString(forKey key: String, locale: String) -> String? {
    guard let entry = strings[key], let localizations = entry.localizations else {
      return nil
    }
    let normalized = L10n.normalizeLocale(locale)
    if let value = localizations[normalized]?.stringUnit?.value {
      return value
    }
    if normalized != sourceLanguage, let fallback = localizations[sourceLanguage]?.stringUnit?.value
    {
      return fallback
    }
    return nil
  }

  /// Renders a Foundation `.strings` file for the given locale.
  func renderDotStrings(forLocale locale: String) -> String {
    let normalized = L10n.normalizeLocale(locale)
    var lines: [String] = []
    lines.reserveCapacity(strings.count)
    for key in strings.keys.sorted() {
      let value = localizedString(forKey: key, locale: normalized) ?? key
      let escapedKey = Self.escapeDotStrings(key)
      let escapedValue = Self.escapeDotStrings(value)
      lines.append("\"\(escapedKey)\" = \"\(escapedValue)\";")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// Extracts normalized printf-style format specifiers for parity checks.
  static func formatSpecifiers(in template: String) -> [String] {
    var result: [String] = []
    let chars = Array(template)
    var index = 0
    while index < chars.count {
      guard chars[index] == "%" else {
        index += 1
        continue
      }
      if index + 1 < chars.count && chars[index + 1] == "%" {
        index += 2
        continue
      }
      var cursor = index + 1
      // Optional positional parameter index like `1$`.
      var posEnd = cursor
      while posEnd < chars.count && chars[posEnd].isNumber {
        posEnd += 1
      }
      if posEnd > cursor && posEnd < chars.count && chars[posEnd] == "$" {
        cursor = posEnd + 1
      }
      // Flags, width, precision.
      var modifier = ""
      while cursor < chars.count && "-+ #0.*123456789".contains(chars[cursor]) {
        if chars[cursor] == "." || chars[cursor].isNumber {
          modifier.append(chars[cursor])
        }
        cursor += 1
      }
      // Length modifiers (`l`, `ll`, `h`, `z`).
      var length = ""
      while cursor < chars.count && "lhz".contains(chars[cursor]) {
        length.append(chars[cursor])
        cursor += 1
      }
      if cursor < chars.count {
        let conversion = chars[cursor]
        if "@diufFeEgGxXoscCp".contains(conversion) {
          let normalized =
            conversion == "f" || conversion == "F"
            ? "%\(modifier)\(conversion)"
            : "%\(length)\(conversion)"
          result.append(normalized)
          index = cursor + 1
          continue
        }
      }
      index += 1
    }
    return result.sorted()
  }

  private static func escapeDotStrings(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\\":
        out.append("\\\\")
      case "\"":
        out.append("\\\"")
      case "\n":
        out.append("\\n")
      case "\r":
        out.append("\\r")
      case "\t":
        out.append("\\t")
      default:
        out.unicodeScalars.append(scalar)
      }
    }
    return out
  }
}

private final class CatalogCache: @unchecked Sendable {
  private static let logger = Logger(subsystem: "PurePT", category: "Localization")

  private let lock = NSLock()
  private var loaded = false
  private var catalog: StringCatalog?

  func getCatalog() -> StringCatalog? {
    lock.lock()
    defer { lock.unlock() }
    if loaded {
      return catalog
    }
    loaded = true
    if let url = L10n.catalogURL() {
      do {
        catalog = try StringCatalog.load(from: url)
      } catch {
        let path = url.path
        let detail = error.localizedDescription
        Self.logger.error(
          "Failed to load StringCatalog at \(path, privacy: .public): \(detail, privacy: .public)"
        )
      }
    }
    return catalog
  }
}

/// Thread-safe runtime state for in-app language overrides and locale resolution.
final class LocalizationRuntime: @unchecked Sendable {
  private let lock = NSLock()
  private var storedLanguageMode: AppLanguageMode = .system

  var languageMode: AppLanguageMode {
    get {
      lock.lock()
      defer { lock.unlock() }
      return storedLanguageMode
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      storedLanguageMode = newValue
    }
  }

  var overrideLocale: String? {
    languageMode.localeIdentifier
  }

  func resolvedLocale(
    explicitLocale: String? = nil,
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String] = Bundle.main.preferredLocalizations
  ) -> String {
    if let explicitLocale {
      return L10n.normalizeLocale(explicitLocale)
    }
    if let override = overrideLocale {
      return L10n.normalizeLocale(override)
    }
    if isLocalizedAppBundle, let preferred = preferredLocalizations.first {
      return L10n.normalizeLocale(preferred)
    }
    return "en"
  }

  func string(
    _ key: String,
    locale: String? = nil,
    catalog: StringCatalog? = L10n.cachedCatalog(),
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String] = Bundle.main.preferredLocalizations,
    bundleLookup: ((String) -> String?)? = nil
  ) -> String {
    let activeOverride = overrideLocale
    if locale == nil && activeOverride == nil && isLocalizedAppBundle {
      if let bundleLookup {
        if let localized = bundleLookup(key) {
          return localized
        }
      } else {
        let sentinel = "__PUREPT_MISSING_KEY__"
        let localized = Bundle.main.localizedString(forKey: key, value: sentinel, table: nil)
        if localized != sentinel {
          return localized
        }
      }
    }

    let targetLocale: String
    if let locale {
      targetLocale = L10n.normalizeLocale(locale)
    } else if let activeOverride {
      targetLocale = L10n.normalizeLocale(activeOverride)
    } else if isLocalizedAppBundle, let preferred = preferredLocalizations.first {
      targetLocale = L10n.normalizeLocale(preferred)
    } else {
      targetLocale = "en"
    }

    if let value = catalog?.localizedString(forKey: key, locale: targetLocale) {
      return value
    }
    return key
  }

  func format(
    _ key: String,
    locale: String? = nil,
    catalog: StringCatalog? = L10n.cachedCatalog(),
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String] = Bundle.main.preferredLocalizations,
    arguments: [CVarArg]
  ) -> String {
    let targetLocale = resolvedLocale(
      explicitLocale: locale,
      isLocalizedAppBundle: isLocalizedAppBundle,
      preferredLocalizations: preferredLocalizations
    )
    let template = string(
      key,
      locale: locale,
      catalog: catalog,
      isLocalizedAppBundle: isLocalizedAppBundle,
      preferredLocalizations: preferredLocalizations
    )
    return String(
      format: template,
      locale: Locale(identifier: targetLocale),
      arguments: arguments
    )
  }
}

/// Centralized localization lookup and formatting helper.
enum L10n: Sendable {
  static let supportedLocales = ["en", "zh-Hans"]

  private static let cache = CatalogCache()
  private static let runtime = LocalizationRuntime()

  static var languageMode: AppLanguageMode {
    runtime.languageMode
  }

  static func setLanguageMode(_ mode: AppLanguageMode) {
    runtime.languageMode = mode
  }

  /// Normalizes locale identifiers to English or Simplified Chinese.
  static func normalizeLocale(_ identifier: String) -> String {
    let lowered = identifier.lowercased().replacingOccurrences(of: "_", with: "-")
    if lowered.hasPrefix("zh-hans") || lowered == "zh-cn" || lowered.hasPrefix("zh-cn-")
      || lowered == "zh-sg" || lowered.hasPrefix("zh-sg-")
    {
      return "zh-Hans"
    }
    if lowered == "en" || lowered.hasPrefix("en-") {
      return "en"
    }
    return "en"
  }

  /// True when running inside a packaged `.app` bundle with `zh-Hans` localization.
  static var isRunningInLocalizedAppBundle: Bool {
    Bundle.main.bundleURL.pathExtension == "app"
      && Bundle.main.localizations.contains("zh-Hans")
  }

  /// Active locale for lookups when no explicit locale is passed.
  ///
  /// Defaults to `"en"` outside a localized `.app` bundle so unit tests remain deterministic.
  static var currentLocale: String {
    runtime.resolvedLocale()
  }

  /// Locates `Localizable.xcstrings` across app, SwiftPM resource bundle, and test bundles.
  static func catalogURL(
    mainBundle: Bundle = .main,
    bundles: [Bundle] = [Bundle(for: CatalogCache.self)] + Bundle.allBundles + Bundle.allFrameworks
  ) -> URL? {
    if let direct = mainBundle.url(forResource: "Localizable", withExtension: "xcstrings") {
      return direct
    }

    let resourceBundleName = "PurePT_PurePT.bundle"
    var candidateRoots: [URL] = []
    if let resourceURL = mainBundle.resourceURL {
      candidateRoots.append(resourceURL.appendingPathComponent(resourceBundleName))
    }
    candidateRoots.append(mainBundle.bundleURL.appendingPathComponent(resourceBundleName))
    candidateRoots.append(
      mainBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(resourceBundleName)
    )
    if let execDir = mainBundle.executableURL?.deletingLastPathComponent() {
      candidateRoots.append(execDir.appendingPathComponent(resourceBundleName))
    }

    for bundle in bundles {
      if let resourceURL = bundle.resourceURL {
        candidateRoots.append(resourceURL.appendingPathComponent(resourceBundleName))
      }
      candidateRoots.append(bundle.bundleURL.appendingPathComponent(resourceBundleName))
      candidateRoots.append(
        bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(resourceBundleName)
      )
    }

    for root in candidateRoots {
      let directFile = root.appendingPathComponent("Localizable.xcstrings")
      if FileManager.default.fileExists(atPath: directFile.path) {
        return directFile
      }
      let nestedResourcesFile =
        root
        .appendingPathComponent("Contents")
        .appendingPathComponent("Resources")
        .appendingPathComponent("Localizable.xcstrings")
      if FileManager.default.fileExists(atPath: nestedResourcesFile.path) {
        return nestedResourcesFile
      }
      if let nestedBundle = Bundle(url: root),
        let url = nestedBundle.url(forResource: "Localizable", withExtension: "xcstrings")
      {
        return url
      }
    }

    for bundle in bundles {
      if let url = bundle.url(forResource: "Localizable", withExtension: "xcstrings") {
        return url
      }
    }

    return nil
  }

  static func cachedCatalog() -> StringCatalog? {
    cache.getCatalog()
  }

  /// Looks up a localized string for `key`.
  static func string(_ key: String, locale: String? = nil) -> String {
    runtime.string(key, locale: locale)
  }

  /// Looks up a localized format template for `key` and formats it with `arguments`.
  static func format(_ key: String, locale: String? = nil, _ arguments: CVarArg...) -> String {
    runtime.format(key, locale: locale, arguments: arguments)
  }
}
