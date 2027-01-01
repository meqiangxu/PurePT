import Foundation
import OSLog

/// Parsed representation of an Xcode String Catalog (`Localizable.xcstrings`).
public struct StringCatalog: Codable, Equatable, Sendable {
  /// Single string entry inside the `.xcstrings` catalog.
  public struct StringEntry: Codable, Equatable, Sendable {
    /// Xcode extraction state metadata.
    public let extractionState: String?
    /// Per-locale localization values keyed by locale identifier.
    public let localizations: [String: LocalizationValue]?

    /// Creates a string entry.
    public init(extractionState: String?, localizations: [String: LocalizationValue]?) {
      self.extractionState = extractionState
      self.localizations = localizations
    }
  }

  /// Wrapper holding a localized `StringUnit`.
  public struct LocalizationValue: Codable, Equatable, Sendable {
    /// Underlying localized string unit.
    public let stringUnit: StringUnit?

    /// Creates a localization value wrapper.
    public init(stringUnit: StringUnit?) {
      self.stringUnit = stringUnit
    }
  }

  /// Individual translated string and translation state.
  public struct StringUnit: Codable, Equatable, Sendable {
    /// Translation workflow state such as translated.
    public let state: String?
    /// Localized string value.
    public let value: String

    /// Creates a string unit entry.
    public init(state: String?, value: String) {
      self.state = state
      self.value = value
    }
  }

  /// Base language of the catalog.
  public let sourceLanguage: String
  /// Catalog format version.
  public let version: String
  /// Catalog entries keyed by localization key.
  public let strings: [String: StringEntry]

  /// Creates a string catalog.
  public init(sourceLanguage: String, version: String, strings: [String: StringEntry]) {
    self.sourceLanguage = sourceLanguage
    self.version = version
    self.strings = strings
  }

  /// Loads a catalog from a `.xcstrings` file or compiled `<locale>.lproj/Localizable.strings`.
  public static func load(from url: URL) throws -> StringCatalog {
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    {
      return try loadCompiledBundle(at: url)
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(StringCatalog.self, from: data)
  }

  /// Loads a `StringCatalog` from compiled `<locale>.lproj/Localizable.strings` tables.
  public static func loadCompiledBundle(
    at bundleURL: URL,
    locales: [String] = L10n.supportedLocales
  ) throws -> StringCatalog {
    let fileManager = FileManager.default
    let searchDirs = [
      bundleURL,
      bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true),
    ]
    var localizationsByKey: [String: [String: LocalizationValue]] = [:]
    var foundAnyTable = false

    for locale in locales {
      let relativePath = "\(locale).lproj/Localizable.strings"
      guard
        let tableURL =
          searchDirs
          .map({ $0.appendingPathComponent(relativePath) })
          .first(where: { fileManager.fileExists(atPath: $0.path) })
      else {
        continue
      }
      foundAnyTable = true
      let data = try Data(contentsOf: tableURL)
      guard !data.isEmpty else { continue }
      let plist = try PropertyListSerialization.propertyList(
        from: data,
        options: [],
        format: nil
      )
      guard let table = plist as? [String: String] else {
        throw CocoaError(.fileReadCorruptFile)
      }
      for (key, value) in table {
        let unit = StringUnit(state: "translated", value: value)
        localizationsByKey[key, default: [:]][locale] = LocalizationValue(stringUnit: unit)
      }
    }

    guard foundAnyTable else {
      throw CocoaError(.fileReadNoSuchFile)
    }

    let entries = localizationsByKey.mapValues {
      StringEntry(extractionState: nil, localizations: $0)
    }
    return StringCatalog(sourceLanguage: "en", version: "1.0", strings: entries)
  }

  /// Returns the localized string for `key` in `locale`, falling back to `sourceLanguage`.
  public func localizedString(forKey key: String, locale: String) -> String? {
    guard let entry = strings[key], let localizations = entry.localizations else {
      return nil
    }
    let normalized =
      (locale == "en" || locale == "es" || locale == "zh-Hans")
      ? locale : L10n.normalizeLocale(locale)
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
  public func renderDotStrings(forLocale locale: String) -> String {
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

  /// Extracts normalized printf-style format specifiers ordered by 1-based argument slot.
  public static func formatSpecifiers(in template: String) -> [String] {
    var slots: [Int: [String]] = [:]
    var nextImplicitSlot = 1
    var maxSlot = 0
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
      var explicitSlot: Int?
      if posEnd > cursor && posEnd < chars.count && chars[posEnd] == "$" {
        if let parsed = Int(String(chars[cursor..<posEnd])), parsed > 0 {
          explicitSlot = parsed
          cursor = posEnd + 1
        }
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
          let slot: Int
          if let explicitSlot {
            slot = explicitSlot
          } else {
            slot = nextImplicitSlot
            nextImplicitSlot += 1
          }
          maxSlot = max(maxSlot, slot)
          slots[slot, default: []].append(normalized)
          index = cursor + 1
          continue
        }
      }
      index += 1
    }
    guard maxSlot > 0 else { return [] }
    return (1...maxSlot).map { slot in
      guard let specs = slots[slot], !specs.isEmpty else {
        return "<missing:\(slot)>"
      }
      let unique = Array(Set(specs)).sorted()
      return unique.count == 1 ? unique[0] : unique.joined(separator: "|")
    }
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

private final class CatalogBundleMarker {}

/// Thread-safe cache for macOS system preferred languages, invalidated on locale changes.
public final class SystemPreferredLanguageCache: @unchecked Sendable {
  private let lock = NSLock()
  private let notificationCenter: NotificationCenter
  private let resolver: @Sendable () -> [String]
  private var cachedLanguages: [String]?
  private var cachedResolvedLocale: String?
  private var generation: UInt64 = 0
  private var observer: NSObjectProtocol?

  /// Creates a preferred-language cache invalidated by locale-change notifications.
  public init(
    notificationCenter: NotificationCenter = .default,
    resolver: @escaping @Sendable () -> [String]
  ) {
    self.notificationCenter = notificationCenter
    self.resolver = resolver
    self.observer = notificationCenter.addObserver(
      forName: NSLocale.currentLocaleDidChangeNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.invalidate()
    }
  }

  deinit {
    if let observer {
      notificationCenter.removeObserver(observer)
    }
  }

  /// Returns cached preferred language tags, resolving lazily when uncached.
  public func preferredLanguages() -> [String] {
    lock.lock()
    if let cachedLanguages {
      lock.unlock()
      return cachedLanguages
    }
    let capturedGeneration = generation
    lock.unlock()

    let resolved = resolver()
    lock.lock()
    if generation == capturedGeneration, cachedLanguages == nil {
      cachedLanguages = resolved
    }
    lock.unlock()
    return resolved
  }

  /// Resolves the canonical PurePT locale identifier from `preferredLanguages()`.
  public func resolvedLocale() -> String {
    lock.lock()
    if let cachedResolvedLocale {
      lock.unlock()
      return cachedResolvedLocale
    }
    let capturedGeneration = generation
    lock.unlock()

    let languages = preferredLanguages()
    let locale = L10n.resolvePreferredLocale(from: languages)
    lock.lock()
    if generation == capturedGeneration, cachedResolvedLocale == nil {
      cachedResolvedLocale = locale
    }
    lock.unlock()
    return locale
  }

  /// Clears cached language and locale state, incrementing the invalidation generation.
  public func invalidate() {
    lock.lock()
    generation &+= 1
    cachedLanguages = nil
    cachedResolvedLocale = nil
    lock.unlock()
  }
}

/// Thread-safe runtime state for in-app language overrides and locale resolution.
public final class LocalizationRuntime: @unchecked Sendable {
  private let lock = NSLock()
  private let systemLocaleResolver: @Sendable () -> String
  private var storedLanguageMode: AppLanguageMode = .system

  /// Creates an isolated localization runtime for deterministic locale resolution.
  public init(
    systemLocaleResolver: @escaping @Sendable () -> String = L10n.cachedSystemResolvedLocale
  ) {
    self.systemLocaleResolver = systemLocaleResolver
  }

  /// Currently configured in-app language mode override.
  public var languageMode: AppLanguageMode {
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

  /// Explicit locale identifier derived from `languageMode`, if overridden.
  public var overrideLocale: String? {
    languageMode.localeIdentifier
  }

  private func effectiveOverrideLocale(
    explicitLocale: String?,
    overrideMode: AppLanguageMode?
  ) -> String? {
    guard explicitLocale == nil else { return nil }
    return (overrideMode ?? languageMode).localeIdentifier
  }

  /// Resolves the active locale identifier for the provided override and bundle hints.
  public func resolvedLocale(
    explicitLocale: String? = nil,
    overrideMode: AppLanguageMode? = nil,
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String]? = nil
  ) -> String {
    let activeOverride = effectiveOverrideLocale(
      explicitLocale: explicitLocale,
      overrideMode: overrideMode
    )
    return resolveTargetLocale(
      explicitLocale: explicitLocale,
      activeOverride: activeOverride,
      isLocalizedAppBundle: isLocalizedAppBundle,
      preferredLocalizations: preferredLocalizations
    )
  }

  /// Looks up a localized string for `key` using the runtime's resolution rules.
  public func string(
    _ key: String,
    locale: String? = nil,
    overrideMode: AppLanguageMode? = nil,
    catalog: StringCatalog? = L10n.cachedCatalog(),
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String]? = nil,
    bundleLookup: ((String) -> String?)? = nil
  ) -> String {
    let activeOverride = effectiveOverrideLocale(
      explicitLocale: locale,
      overrideMode: overrideMode
    )
    let targetLocale = resolveTargetLocale(
      explicitLocale: locale,
      activeOverride: activeOverride,
      isLocalizedAppBundle: isLocalizedAppBundle,
      preferredLocalizations: preferredLocalizations
    )
    return lookupString(
      key,
      locale: locale,
      activeOverride: activeOverride,
      targetLocale: targetLocale,
      catalog: catalog,
      isLocalizedAppBundle: isLocalizedAppBundle,
      bundleLookup: bundleLookup
    )
  }

  /// Formats a localized template for `key` using `arguments` and the active runtime locale.
  public func format(
    _ key: String,
    locale: String? = nil,
    overrideMode: AppLanguageMode? = nil,
    catalog: StringCatalog? = L10n.cachedCatalog(),
    isLocalizedAppBundle: Bool = L10n.isRunningInLocalizedAppBundle,
    preferredLocalizations: [String]? = nil,
    arguments: [CVarArg]
  ) -> String {
    let activeOverride = effectiveOverrideLocale(
      explicitLocale: locale,
      overrideMode: overrideMode
    )
    let targetLocale = resolveTargetLocale(
      explicitLocale: locale,
      activeOverride: activeOverride,
      isLocalizedAppBundle: isLocalizedAppBundle,
      preferredLocalizations: preferredLocalizations
    )
    let template = lookupString(
      key,
      locale: locale,
      activeOverride: activeOverride,
      targetLocale: targetLocale,
      catalog: catalog,
      isLocalizedAppBundle: isLocalizedAppBundle,
      bundleLookup: nil
    )
    return String(
      format: template,
      locale: L10n.locale(for: targetLocale),
      arguments: arguments
    )
  }

  private func resolveTargetLocale(
    explicitLocale: String?,
    activeOverride: String?,
    isLocalizedAppBundle: Bool,
    preferredLocalizations: [String]?
  ) -> String {
    if let explicitLocale {
      return L10n.normalizeLocale(explicitLocale)
    }
    if let activeOverride {
      return L10n.normalizeLocale(activeOverride)
    }
    if isLocalizedAppBundle {
      if let preferredLocalizations {
        return L10n.resolvePreferredLocale(from: preferredLocalizations)
      }
      return systemLocaleResolver()
    }
    return "en"
  }

  private func lookupString(
    _ key: String,
    locale: String?,
    activeOverride: String?,
    targetLocale: String,
    catalog: StringCatalog?,
    isLocalizedAppBundle: Bool,
    bundleLookup: ((String) -> String?)?
  ) -> String {
    if locale == nil && activeOverride == nil && isLocalizedAppBundle {
      if let bundleLookup {
        if let localized = bundleLookup(key) {
          return localized
        }
      } else if L10n.cachedMainBundleLocale == targetLocale {
        let sentinel = "__PUREPT_MISSING_KEY__"
        let localized = Bundle.main.localizedString(forKey: key, value: sentinel, table: nil)
        if localized != sentinel {
          return localized
        }
      }
    }

    if let value = catalog?.localizedString(forKey: key, locale: targetLocale) {
      return value
    }
    return key
  }
}

/// Locates bundled static resources across `.app`, SwiftPM `.xctest`, and test bundles without
/// referencing SwiftPM's generated `Bundle.module` accessor.
public enum BundleResourceLocator: Sendable {
  private static let resourceBundleNames = [
    "PurePT_PurePTCore.bundle",
    "PurePT_PurePT.bundle",
  ]

  /// Returns the default search list of loaded bundles and frameworks.
  public static func defaultSearchBundles() -> [Bundle] {
    [Bundle(for: CatalogBundleMarker.self)] + Bundle.allBundles + Bundle.allFrameworks
  }

  private static func candidateResourceBundleRoots(
    mainBundle: Bundle,
    bundles: [Bundle]
  ) -> [URL] {
    var candidateRoots: [URL] = []
    for resourceBundleName in resourceBundleNames {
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
        let bundlePath = bundle.bundlePath
        guard !bundlePath.isEmpty else { continue }
        let bundleURL = URL(fileURLWithPath: bundlePath)
        candidateRoots.append(bundleURL.appendingPathComponent(resourceBundleName))
        candidateRoots.append(
          bundleURL.deletingLastPathComponent().appendingPathComponent(resourceBundleName)
        )
      }
    }
    return candidateRoots
  }

  /// Locates a PurePT resource bundle containing compiled `<locale>.lproj/Localizable.strings`.
  public static func compiledLocalizationBundleURL(
    mainBundle: Bundle = .main,
    bundles: [Bundle] = defaultSearchBundles(),
    locales: [String] = L10n.supportedLocales
  ) -> URL? {
    var candidateRoots = candidateResourceBundleRoots(mainBundle: mainBundle, bundles: bundles)
    for bundle in bundles where resourceBundleNames.contains(bundle.bundleURL.lastPathComponent) {
      candidateRoots.append(bundle.bundleURL)
    }

    let fileManager = FileManager.default
    for root in candidateRoots {
      let searchDirs = [
        root,
        root.appendingPathComponent("Contents/Resources", isDirectory: true),
      ]
      let hasStringsTable = searchDirs.contains { dir in
        locales.contains { locale in
          let tableURL = dir.appendingPathComponent("\(locale).lproj/Localizable.strings")
          return fileManager.fileExists(atPath: tableURL.path)
        }
      }
      if hasStringsTable {
        return root
      }
    }
    return nil
  }

  /// Resolves the URL for a bundled resource across `.app` and SwiftPM resource bundles.
  public static func url(
    forResource name: String,
    withExtension ext: String,
    mainBundle: Bundle = .main,
    bundles: [Bundle] = defaultSearchBundles()
  ) -> URL? {
    if let direct = mainBundle.url(forResource: name, withExtension: ext) {
      return direct
    }

    let fileName = ext.isEmpty ? name : "\(name).\(ext)"
    if let execURL = mainBundle.executableURL {
      let execDirs = [
        execURL.resolvingSymlinksInPath().deletingLastPathComponent(),
        execURL.deletingLastPathComponent(),
      ]
      for execDir in execDirs {
        let parentResources =
          execDir
          .deletingLastPathComponent()
          .appendingPathComponent("Resources")
          .appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: parentResources.path) {
          return parentResources
        }
      }
    }
    let candidateRoots = candidateResourceBundleRoots(mainBundle: mainBundle, bundles: bundles)

    for root in candidateRoots {
      let directFile = root.appendingPathComponent(fileName)
      if FileManager.default.fileExists(atPath: directFile.path) {
        return directFile
      }
      let nestedResourcesFile =
        root
        .appendingPathComponent("Contents")
        .appendingPathComponent("Resources")
        .appendingPathComponent(fileName)
      if FileManager.default.fileExists(atPath: nestedResourcesFile.path) {
        return nestedResourcesFile
      }
      if let nestedBundle = Bundle(url: root),
        let url = nestedBundle.url(forResource: name, withExtension: ext)
      {
        return url
      }
    }

    for bundle in bundles {
      if let url = bundle.url(forResource: name, withExtension: ext) {
        return url
      }
    }

    return nil
  }
}

/// Centralized localization lookup and formatting helper.
public enum L10n: Sendable {
  /// Locale identifiers supported by PurePT's bundled catalog.
  public static let supportedLocales = ["en", "es", "zh-Hans"]

  @TaskLocal private static var scopedLanguageMode: AppLanguageMode?

  private static let logger = Logger(subsystem: "PurePT", category: "Localization")
  private static let enLocale = Locale(identifier: "en")
  private static let esLocale = Locale(identifier: "es")
  private static let zhHansLocale = Locale(identifier: "zh-Hans")
  private static let loadedCatalog: StringCatalog? = loadCatalogOnce()
  private static let runtime = LocalizationRuntime()

  /// Active language mode, respecting any task-local override first.
  public static var languageMode: AppLanguageMode {
    scopedLanguageMode ?? runtime.languageMode
  }

  /// Sets the process-global language mode override.
  public static func setLanguageMode(_ mode: AppLanguageMode) {
    runtime.languageMode = mode
  }

  /// Runs `operation` with a task-local `AppLanguageMode` override without mutating
  /// process-global localization state.
  public static func withLanguageMode<T>(
    _ mode: AppLanguageMode,
    operation: () throws -> T
  ) rethrows -> T {
    try $scopedLanguageMode.withValue(mode, operation: operation)
  }

  /// Runs an async `operation` with a task-local `AppLanguageMode` override without mutating
  /// process-global localization state.
  public static func withLanguageMode<T>(
    _ mode: AppLanguageMode,
    isolation: isolated (any Actor)? = #isolation,
    operation: () async throws -> T
  ) async rethrows -> T {
    try await $scopedLanguageMode.withValue(mode, operation: operation, isolation: isolation)
  }

  /// Normalizes locale identifiers to a supported PurePT locale
  /// (English, Spanish, or Simplified Chinese).
  public static func normalizeLocale(_ identifier: String) -> String {
    matchedSupportedLocale(identifier) ?? "en"
  }

  /// Resolves the first supported locale from ordered language tags.
  public static func resolvePreferredLocale(from languages: [String]) -> String {
    for language in languages {
      if let supported = matchedSupportedLocale(language) {
        return supported
      }
    }
    return "en"
  }

  private static let systemLanguageCache = SystemPreferredLanguageCache {
    readSystemPreferredLanguagesUncached()
  }

  private static func readSystemPreferredLanguagesUncached() -> [String] {
    #if os(iOS)
      // Honor the app's language without reading the global defaults domain.
      Locale.preferredLanguages
    #else
      systemPreferredLanguages(
        globalDomain: UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain),
        localePreferredLanguages: Locale.preferredLanguages
      )
    #endif
  }

  /// Returns cached macOS global preferred languages without app-domain `AppleLanguages` overrides.
  public static func systemPreferredLanguages() -> [String] {
    systemLanguageCache.preferredLanguages()
  }

  /// Returns the cached supported locale derived from global preferred languages.
  public static func cachedSystemResolvedLocale() -> String {
    systemLanguageCache.resolvedLocale()
  }

  /// Invalidates the cached system preferred languages so the next lookup refreshes.
  public static func invalidateSystemLanguageCache() {
    systemLanguageCache.invalidate()
  }

  /// Reads macOS global preferred languages without app-domain `AppleLanguages` overrides.
  public static func systemPreferredLanguages(
    globalDomain: [String: Any]?,
    localePreferredLanguages: [String] = Locale.preferredLanguages
  ) -> [String] {
    if let globalLanguages = globalDomain?["AppleLanguages"] as? [String],
      !globalLanguages.isEmpty
    {
      return globalLanguages
    }
    return localePreferredLanguages
  }

  private static func matchedSupportedLocale(_ identifier: String) -> String? {
    if identifier == "en" || identifier == "es" || identifier == "zh-Hans" {
      return identifier
    }
    let lowered = identifier.lowercased().replacingOccurrences(of: "_", with: "-")
    if lowered.hasPrefix("zh-hans") || lowered == "zh-cn" || lowered.hasPrefix("zh-cn-")
      || lowered == "zh-sg" || lowered.hasPrefix("zh-sg-")
    {
      return "zh-Hans"
    }
    if lowered == "en" || lowered.hasPrefix("en-") {
      return "en"
    }
    if lowered == "es" || lowered.hasPrefix("es-") {
      return "es"
    }
    return nil
  }

  /// Returns a `Locale` matching the normalized PurePT locale identifier.
  public static func locale(for identifier: String) -> Locale {
    switch identifier {
    case "en":
      return enLocale
    case "es":
      return esLocale
    case "zh-Hans":
      return zhHansLocale
    default:
      return Locale(identifier: identifier)
    }
  }

  /// True when running inside a localized `.app` or `.appex` bundle.
  public static let isRunningInLocalizedAppBundle: Bool =
    isLocalizedBundle(url: Bundle.main.bundleURL, localizations: Bundle.main.localizations)

  /// True when `url` is a localized `.app` or `.appex` bundle with non-English localizations.
  public static func isLocalizedBundle(url: URL, localizations: [String]) -> Bool {
    ["app", "appex"].contains(url.pathExtension.lowercased())
      && supportedLocales.contains { $0 != "en" && localizations.contains($0) }
  }

  /// Preferred localizations cached from `Bundle.main`.
  public static let cachedPreferredLocalizations: [String] = Bundle.main.preferredLocalizations
  /// Primary supported locale derived from `Bundle.main.preferredLocalizations`.
  public static let cachedMainBundleLocale: String? = cachedPreferredLocalizations.first.map(
    normalizeLocale)

  /// Active locale for lookups when no explicit locale is passed.
  ///
  /// Defaults to `"en"` outside a localized `.app` bundle so unit tests remain deterministic.
  public static var currentLocale: String {
    runtime.resolvedLocale(overrideMode: scopedLanguageMode)
  }

  /// Locates `Localizable.xcstrings` or a compiled localization bundle.
  public static func catalogURL(
    mainBundle: Bundle = .main,
    bundles: [Bundle] = BundleResourceLocator.defaultSearchBundles()
  ) -> URL? {
    if let xcstringsURL = BundleResourceLocator.url(
      forResource: "Localizable",
      withExtension: "xcstrings",
      mainBundle: mainBundle,
      bundles: bundles
    ) {
      return xcstringsURL
    }
    return BundleResourceLocator.compiledLocalizationBundleURL(
      mainBundle: mainBundle,
      bundles: bundles
    )
  }

  /// Returns the cached parsed `Localizable.xcstrings` catalog if loaded.
  public static func cachedCatalog() -> StringCatalog? {
    loadedCatalog
  }

  private static func loadCatalogOnce() -> StringCatalog? {
    guard let url = catalogURL() else { return nil }
    do {
      return try StringCatalog.load(from: url)
    } catch {
      let path = url.path
      let detail = error.localizedDescription
      logger.error(
        "Failed to load StringCatalog at \(path, privacy: .public): \(detail, privacy: .public)"
      )
      return nil
    }
  }

  /// Looks up a localized string for `key`.
  public static func string(_ key: String, locale: String? = nil) -> String {
    runtime.string(key, locale: locale, overrideMode: scopedLanguageMode)
  }

  /// Looks up a localized format template for `key` and formats it with `arguments`.
  public static func format(_ key: String, locale: String? = nil, _ arguments: CVarArg...) -> String
  {
    runtime.format(key, locale: locale, overrideMode: scopedLanguageMode, arguments: arguments)
  }

  /// Selects a localized singular or plural format template based on `count` and formats it.
  public static func plural(
    _ count: Int,
    singular: String,
    plural: String,
    locale: String? = nil
  ) -> String {
    let key = count == 1 || count == -1 ? singular : plural
    return format(key, locale: locale, Int64(count))
  }
}
