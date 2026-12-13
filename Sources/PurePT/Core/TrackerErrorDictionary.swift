import Foundation
import OSLog

/// Localized diagnostic output derived offline from `TrackerErrorDictionary.json`.
struct TrackerErrorDiagnosis: Equatable, Hashable, Sendable {
  let entryID: String
  let category: String
  let architectures: [String]
  let title: String
  let explanation: String
  let action: String
  let redactedSourceMessage: String
}

/// Decodable entry definition from the bundled static tracker error dictionary.
struct TrackerErrorDictionaryEntry: Codable, Identifiable, Equatable, Sendable {
  struct LocalizedCopy: Codable, Equatable, Sendable {
    let title: String
    let explanation: String
    let action: String
  }

  let id: String
  let category: String
  let architectures: [String]
  let patterns: [String]
  let regexPatterns: [String]?
  let localizations: [String: LocalizedCopy]

  func localizedCopy(for locale: String) -> LocalizedCopy? {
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
final class TrackerErrorDictionary: @unchecked Sendable {
  private static let logger = Logger(subsystem: "PurePT", category: "TrackerErrorDictionary")

  static let shared: TrackerErrorDictionary = loadSharedOnce()

  let version: String
  let entries: [TrackerErrorDictionaryEntry]
  private let compiledEntries: [CompiledTrackerErrorEntry]

  init(version: String = "1.0", entries: [TrackerErrorDictionaryEntry] = []) {
    self.version = version
    self.entries = entries
    self.compiledEntries = entries.map { entry in
      let regexes = (entry.regexPatterns ?? []).compactMap { pattern in
        try? NSRegularExpression(pattern: pattern)
      }
      return CompiledTrackerErrorEntry(entry: entry, compiledRegexes: regexes)
    }
  }

  static func dictionaryURL(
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

  static func load(from url: URL) throws -> TrackerErrorDictionary {
    let data = try Data(contentsOf: url)
    return try decode(from: data)
  }

  static func decode(from data: Data) throws -> TrackerErrorDictionary {
    let catalog = try JSONDecoder().decode(TrackerErrorDictionaryCatalog.self, from: data)
    return TrackerErrorDictionary(version: catalog.version, entries: catalog.entries)
  }

  /// Diagnoses a tracker or torrent error string after redacting any sensitive tokens.
  func diagnose(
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
