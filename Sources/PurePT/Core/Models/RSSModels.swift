import CryptoKit
import Foundation

enum RSSMatchMode: String, Codable, CaseIterable, Identifiable, Sendable {
  case keywords
  case regex

  var id: String { rawValue }

  var label: String {
    switch self {
    case .keywords:
      return L10n.string("Keywords")
    case .regex:
      return L10n.string("Regex")
    }
  }
}

struct RSSFilterRule: Identifiable, Codable, Equatable, Hashable, Sendable {
  var id: UUID
  var name: String
  var isEnabled: Bool
  var matchMode: RSSMatchMode
  var includePattern: String
  var excludePattern: String
  var caseSensitive: Bool
  var minSizeBytes: Int64?
  var maxSizeBytes: Int64?
  var downloadDir: String?
  var labels: [String]
  var addPaused: Bool

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case isEnabled
    case matchMode
    case includePattern
    case excludePattern
    case caseSensitive
    case minSizeBytes
    case maxSizeBytes
    case downloadDir
    case labels
    case addPaused
  }

  init(
    id: UUID = UUID(),
    name: String,
    isEnabled: Bool = true,
    matchMode: RSSMatchMode = .keywords,
    includePattern: String = "",
    excludePattern: String = "",
    caseSensitive: Bool = false,
    minSizeBytes: Int64? = nil,
    maxSizeBytes: Int64? = nil,
    downloadDir: String? = nil,
    labels: [String] = [],
    addPaused: Bool = false
  ) {
    self.id = id
    self.name = name
    self.isEnabled = isEnabled
    self.matchMode = matchMode
    self.includePattern = includePattern
    self.excludePattern = excludePattern
    self.caseSensitive = caseSensitive
    self.minSizeBytes = minSizeBytes
    self.maxSizeBytes = maxSizeBytes
    self.downloadDir = downloadDir
    self.labels = labels
    self.addPaused = addPaused
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    if let rawMode = try container.decodeIfPresent(String.self, forKey: .matchMode),
      let decodedMode = RSSMatchMode(rawValue: rawMode)
    {
      matchMode = decodedMode
    } else {
      matchMode = .keywords
    }
    includePattern = try container.decodeIfPresent(String.self, forKey: .includePattern) ?? ""
    excludePattern = try container.decodeIfPresent(String.self, forKey: .excludePattern) ?? ""
    caseSensitive = try container.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    minSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .minSizeBytes)
    maxSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .maxSizeBytes)
    downloadDir = try container.decodeIfPresent(String.self, forKey: .downloadDir)
    labels = try container.decodeIfPresent([String].self, forKey: .labels) ?? []
    addPaused = try container.decodeIfPresent(Bool.self, forKey: .addPaused) ?? false
  }
}

struct RSSFeed: Identifiable, Codable, Equatable, Sendable {
  static let minPollIntervalMinutes: Int = 5
  static let maxPollIntervalMinutes: Int = 1440
  static let defaultPollIntervalMinutes: Int = 15
  static let maxSeenItemKeys: Int = 2000

  var id: UUID
  var name: String
  var redactedURLPreview: String
  var pollIntervalMinutes: Int
  var isEnabled: Bool
  var rules: [RSSFilterRule]
  var seenItemKeys: [String]
  var hasCompletedInitialBaseline: Bool
  var lastFetchedAt: Date?
  var lastErrorMessage: String?

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case redactedURLPreview
    case pollIntervalMinutes
    case isEnabled
    case rules
    case seenItemKeys
    case hasCompletedInitialBaseline
    case lastFetchedAt
    case lastErrorMessage
  }

  init(
    id: UUID = UUID(),
    name: String,
    redactedURLPreview: String,
    pollIntervalMinutes: Int = RSSFeed.defaultPollIntervalMinutes,
    isEnabled: Bool = true,
    rules: [RSSFilterRule] = [],
    seenItemKeys: [String] = [],
    hasCompletedInitialBaseline: Bool = false,
    lastFetchedAt: Date? = nil,
    lastErrorMessage: String? = nil
  ) {
    self.id = id
    self.name = name
    self.redactedURLPreview = redactedURLPreview
    self.pollIntervalMinutes = Self.clampPollInterval(pollIntervalMinutes)
    self.isEnabled = isEnabled
    self.rules = rules
    self.seenItemKeys = Array(seenItemKeys.suffix(Self.maxSeenItemKeys))
    self.hasCompletedInitialBaseline = hasCompletedInitialBaseline
    self.lastFetchedAt = lastFetchedAt
    self.lastErrorMessage = lastErrorMessage
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    redactedURLPreview =
      try container.decodeIfPresent(String.self, forKey: .redactedURLPreview) ?? ""
    let rawInterval =
      try container.decodeIfPresent(Int.self, forKey: .pollIntervalMinutes)
      ?? RSSFeed.defaultPollIntervalMinutes
    pollIntervalMinutes = Self.clampPollInterval(rawInterval)
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    rules = try container.decodeIfPresent([RSSFilterRule].self, forKey: .rules) ?? []
    let decodedSeen =
      try container.decodeIfPresent([String].self, forKey: .seenItemKeys) ?? []
    seenItemKeys = Array(decodedSeen.suffix(Self.maxSeenItemKeys))
    lastFetchedAt = try container.decodeIfPresent(Date.self, forKey: .lastFetchedAt)
    lastErrorMessage = try container.decodeIfPresent(String.self, forKey: .lastErrorMessage)
    hasCompletedInitialBaseline =
      try container.decodeIfPresent(Bool.self, forKey: .hasCompletedInitialBaseline)
      ?? (!seenItemKeys.isEmpty || lastFetchedAt != nil)
  }

  static func clampPollInterval(_ minutes: Int) -> Int {
    min(max(minutes, minPollIntervalMinutes), maxPollIntervalMinutes)
  }

  mutating func recordSeenKey(_ key: String) {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !seenItemKeys.contains(trimmed) else { return }
    seenItemKeys.append(trimmed)
    if seenItemKeys.count > Self.maxSeenItemKeys {
      seenItemKeys.removeFirst(seenItemKeys.count - Self.maxSeenItemKeys)
    }
  }

  mutating func markSeenKeys(_ keys: [String]) {
    var existing = Set(seenItemKeys)
    for key in keys {
      let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, existing.insert(trimmed).inserted else { continue }
      seenItemKeys.append(trimmed)
    }
    if seenItemKeys.count > Self.maxSeenItemKeys {
      seenItemKeys.removeFirst(seenItemKeys.count - Self.maxSeenItemKeys)
    }
  }
}

struct RSSFeedItem: Identifiable, Equatable, Hashable, Sendable {
  let id: String
  let title: String
  let guid: String?
  let link: String?
  let downloadURL: String?
  let sizeBytes: Int64?
  let publishedAt: Date?
  let categories: [String]

  init(
    id: String? = nil,
    title: String,
    guid: String? = nil,
    link: String? = nil,
    downloadURL: String? = nil,
    sizeBytes: Int64? = nil,
    publishedAt: Date? = nil,
    categories: [String] = []
  ) {
    self.title = title
    self.guid = guid
    self.link = link
    self.downloadURL = downloadURL
    self.sizeBytes = sizeBytes
    self.publishedAt = publishedAt
    self.categories = categories
    self.id =
      id
      ?? Self.makeDedupeKey(
        guid: guid,
        downloadURL: downloadURL,
        link: link,
        title: title
      )
  }

  var redactedDownloadURL: String? {
    downloadURL.map { SensitiveTextRedactor.redactTrackerURL($0) }
  }

  var redactedLink: String? {
    link.map { SensitiveTextRedactor.redactTrackerURL($0) }
  }

  static func makeDedupeKey(
    guid: String?,
    downloadURL: String?,
    link: String?,
    title: String
  ) -> String {
    let candidates: [String?] = [guid, downloadURL, link, title]
    let rawIdentity =
      candidates
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first(where: { !$0.isEmpty }) ?? ""
    let redacted = SensitiveTextRedactor.redactTrackerURL(rawIdentity)
    let digest = SHA256.hash(data: Data(redacted.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

struct RSSParsedFeed: Equatable, Sendable {
  let title: String?
  let items: [RSSFeedItem]
}

struct RSSRuleMatch: Equatable, Sendable {
  let item: RSSFeedItem
  let rule: RSSFilterRule
}

struct RSSItemEvaluation: Identifiable, Equatable, Sendable {
  var id: String { item.id }
  let item: RSSFeedItem
  let matchedRule: RSSFilterRule?
  let isSeen: Bool
}

enum RSSRuleValidationError: LocalizedError, Equatable, Sendable {
  case emptyName
  case emptyMatchCriteria
  case invalidIncludeRegex(String)
  case invalidExcludeRegex(String)
  case negativeSizeBound
  case minSizeExceedsMaxSize

  var errorDescription: String? {
    switch self {
    case .emptyName:
      return L10n.string("Rule name cannot be empty.")
    case .emptyMatchCriteria:
      return L10n.string("Specify an include pattern or at least one size bound.")
    case .invalidIncludeRegex(let detail):
      return L10n.format(
        "Invalid include regular expression: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .invalidExcludeRegex(let detail):
      return L10n.format(
        "Invalid exclude regular expression: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .negativeSizeBound:
      return L10n.string("Size bounds cannot be negative.")
    case .minSizeExceedsMaxSize:
      return L10n.string("Minimum size cannot exceed maximum size.")
    }
  }
}

enum RSSFeedURLValidationError: LocalizedError, Equatable, Sendable {
  case emptyURL
  case invalidURL
  case unsupportedScheme

  var errorDescription: String? {
    switch self {
    case .emptyURL:
      return L10n.string("RSS feed URL cannot be empty.")
    case .invalidURL:
      return L10n.string("Enter a valid http:// or https:// RSS feed URL.")
    case .unsupportedScheme:
      return L10n.string("Only http:// and https:// RSS feed URLs are supported.")
    }
  }
}

struct RSSFeedPollResult: Equatable, Sendable {
  let feedID: UUID
  let fetchedCount: Int
  let matchedCount: Int
  let addedCount: Int
  let duplicateCount: Int
  let blockedCount: Int
  let failedCount: Int
}
