import Foundation

enum SidebarFilter: Hashable, Sendable {
  case status(TorrentFilter)
  case tracker(String)
  case label(String)

  var title: String {
    switch self {
    case .status(let filter):
      return filter.localizedTitle
    case .tracker(let host):
      return host
    case .label(let label):
      return label
    }
  }

  var symbolName: String {
    switch self {
    case .status(let filter):
      return filter.symbolName
    case .tracker:
      return "globe"
    case .label:
      return "tag.fill"
    }
  }

  var isAllStatus: Bool {
    self == .status(.all)
  }
}

struct TrackerGroup: Identifiable, Equatable, Hashable, Sendable {
  let host: String
  let torrentCount: Int
  let errorCount: Int

  var id: String { host }
  var hasError: Bool { errorCount > 0 }
}

struct LabelGroup: Identifiable, Equatable, Hashable, Sendable {
  let name: String
  let torrentCount: Int

  var id: String { name.lowercased() }
}

enum TorrentLabelUtility {
  static let suggestedLabels: [String] = [
    "Movies",
    "TV",
    "Music",
    "Cross-Seed",
    "4K",
  ]

  /// Normalizes a single label string, rejecting empty values or commas (disallowed by
  /// Transmission RPC).
  static func normalizeSingleLabel(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(",") else { return nil }
    return trimmed
  }

  /// Splits user-entered comma- or newline-delimited label input into deduplicated, valid labels.
  static func parseInput(_ input: String) -> [String] {
    let separators = CharacterSet(charactersIn: ",\n\r")
    let rawTokens = input.components(separatedBy: separators)
    return normalizeList(rawTokens)
  }

  /// Trims, drops empty or comma-containing labels, and deduplicates case-insensitively while
  /// preserving first-seen order and casing.
  static func normalizeList(_ rawLabels: [String]) -> [String] {
    var seenKeys = Set<String>()
    var result: [String] = []
    for raw in rawLabels {
      guard let normalized = normalizeSingleLabel(raw) else { continue }
      let key = normalized.lowercased()
      if seenKeys.insert(key).inserted {
        result.append(normalized)
      }
    }
    return result
  }

  /// Returns an updated label array with `adding` merged into `existing` without duplicates.
  static func merging(existing: [String], adding: [String]) -> [String] {
    normalizeList(existing + adding)
  }

  /// Returns an updated label array with `label` removed using case-insensitive matching.
  static func removing(_ label: String, from existing: [String]) -> [String] {
    let targetKey = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !targetKey.isEmpty else { return normalizeList(existing) }
    return normalizeList(existing).filter { $0.lowercased() != targetKey }
  }

  /// Deterministic palette index (0..<paletteCount) derived from a stable FNV-1a hash of the
  /// lowercased label so label chip colors remain consistent across launches.
  static func stableColorIndex(for label: String, paletteCount: Int) -> Int {
    guard paletteCount > 0 else { return 0 }
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in label.lowercased().utf8 {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    return Int(hash % UInt64(paletteCount))
  }
}
