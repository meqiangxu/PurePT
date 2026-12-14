import Foundation
import OSLog

/// Localized diagnostic output derived offline from `TrackerErrorDictionary.json`.
public struct TrackerErrorDiagnosis: Equatable, Hashable, Sendable {
  /// Identifier of the matched dictionary entry.
  public let entryID: String
  /// Semantic error category tag.
  public let category: String
  /// Tracker architectures known to emit this error pattern.
  public let architectures: [String]
  /// Localized summary title of the diagnosis.
  public let title: String
  /// Localized explanation of the underlying tracker issue.
  public let explanation: String
  /// Localized recommended action for resolving the error.
  public let action: String
  /// Passkey-redacted copy of the original tracker message.
  public let redactedSourceMessage: String

  /// Creates a tracker error diagnosis result.
  public init(
    entryID: String,
    category: String,
    architectures: [String],
    title: String,
    explanation: String,
    action: String,
    redactedSourceMessage: String
  ) {
    self.entryID = entryID
    self.category = category
    self.architectures = architectures
    self.title = title
    self.explanation = explanation
    self.action = action
    self.redactedSourceMessage = redactedSourceMessage
  }
}

/// Decodable entry definition from the bundled static tracker error dictionary.
public struct TrackerErrorDictionaryEntry: Codable, Identifiable, Equatable, Sendable {
  /// Localized title, explanation, and action strings for one dictionary entry.
  public struct LocalizedCopy: Codable, Equatable, Sendable {
    /// Localized short heading.
    public let title: String
    /// Localized detailed explanation.
    public let explanation: String
    /// Localized suggested user action.
    public let action: String

    /// Creates a localized copy entry.
    public init(title: String, explanation: String, action: String) {
      self.title = title
      self.explanation = explanation
      self.action = action
    }
  }

  /// Unique entry identifier.
  public let id: String
  /// Semantic error category name.
  public let category: String
  /// Tracker architectures associated with this error.
  public let architectures: [String]
  /// Case-insensitive substring patterns matched against error text.
  public let patterns: [String]
  /// Optional regular expression patterns matched against error text.
  public let regexPatterns: [String]?
  /// Localized diagnostic copy keyed by normalized language tag.
  public let localizations: [String: LocalizedCopy]

  /// Creates a tracker error dictionary entry.
  public init(
    id: String,
    category: String,
    architectures: [String],
    patterns: [String],
    regexPatterns: [String]? = nil,
    localizations: [String: LocalizedCopy]
  ) {
    self.id = id
    self.category = category
    self.architectures = architectures
    self.patterns = patterns
    self.regexPatterns = regexPatterns
    self.localizations = localizations
  }

  /// Returns localized copy for `locale`, falling back to English (`"en"`).
  public func localizedCopy(for locale: String) -> LocalizedCopy? {
    let normalized = L10n.normalizeLocale(locale)
    return localizations[normalized] ?? localizations["en"]
  }
}

private struct TrackerErrorDictionaryCatalog: Codable, Sendable {
  let version: String
  let entries: [TrackerErrorDictionaryEntry]
}

private struct CompiledTrackerErrorEntry: Sendable {
  let entry: TrackerErrorDictionaryEntry
  let compiledRegexes: [NSRegularExpression]
}

/// Zero-network static tracker error pattern matcher with strict passkey redaction.
public final class TrackerErrorDictionary: @unchecked Sendable {
  private static let logger = Logger(subsystem: "PurePT", category: "TrackerErrorDictionary")

  /// Shared singleton loaded from the bundled `TrackerErrorDictionary.json` resource.
  public static let shared: TrackerErrorDictionary = loadSharedOnce()

  /// Catalog schema version string.
  public let version: String
  /// Dictionary entries loaded in this catalog.
  public let entries: [TrackerErrorDictionaryEntry]
  private let compiledEntries: [CompiledTrackerErrorEntry]

  /// Creates a tracker error dictionary from explicit entries.
  public init(version: String = "1.0", entries: [TrackerErrorDictionaryEntry] = []) {
    self.version = version
    self.entries = entries
    self.compiledEntries = entries.map { entry in
      let regexes = (entry.regexPatterns ?? []).compactMap { pattern in
        try? NSRegularExpression(pattern: pattern)
      }
      return CompiledTrackerErrorEntry(entry: entry, compiledRegexes: regexes)
    }
  }

  /// Locates `TrackerErrorDictionary.json` across the default resource bundles.
  public static func dictionaryURL(
    mainBundle: Bundle = .main,
    bundles: [Bundle] = BundleResourceLocator.defaultSearchBundles()
  ) -> URL? {
    BundleResourceLocator.url(
      forResource: "TrackerErrorDictionary",
      withExtension: "json",
      mainBundle: mainBundle,
      bundles: bundles
    )
  }

  /// Loads and decodes a `TrackerErrorDictionary` from a JSON file URL.
  public static func load(from url: URL) throws -> TrackerErrorDictionary {
    let data = try Data(contentsOf: url)
    return try decode(from: data)
  }

  /// Decodes a `TrackerErrorDictionary` from raw JSON data.
  public static func decode(from data: Data) throws -> TrackerErrorDictionary {
    let catalog = try JSONDecoder().decode(TrackerErrorDictionaryCatalog.self, from: data)
    return TrackerErrorDictionary(version: catalog.version, entries: catalog.entries)
  }

  /// Diagnoses a tracker or torrent error string after redacting any sensitive tokens.
  public func diagnose(
    rawError: String,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    let trimmed = rawError.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let redacted = SensitiveTextRedactor.redactSensitiveText(trimmed)
    guard !redacted.isEmpty else { return nil }

    for item in compiledEntries where matches(item, against: redacted) {
      guard let copy = item.entry.localizedCopy(for: locale) else { continue }
      return TrackerErrorDiagnosis(
        entryID: item.entry.id,
        category: item.entry.category,
        architectures: item.entry.architectures,
        title: copy.title,
        explanation: copy.explanation,
        action: copy.action,
        redactedSourceMessage: redacted
      )
    }

    return nil
  }

  private func matches(_ compiled: CompiledTrackerErrorEntry, against text: String) -> Bool {
    for pattern in compiled.entry.patterns where !pattern.isEmpty {
      if text.localizedCaseInsensitiveContains(pattern) {
        return true
      }
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    for regex in compiled.compiledRegexes {
      if regex.firstMatch(in: text, options: [], range: range) != nil {
        return true
      }
    }
    return false
  }

  private static func loadSharedOnce() -> TrackerErrorDictionary {
    guard let url = dictionaryURL() else {
      logger.error("TrackerErrorDictionary.json could not be located in any bundle.")
      return TrackerErrorDictionary()
    }
    do {
      return try load(from: url)
    } catch {
      let message =
        "Failed to load TrackerErrorDictionary at \(url.path): \(error.localizedDescription)"
      logger.error("\(message, privacy: .public)")
      return TrackerErrorDictionary()
    }
  }
}
