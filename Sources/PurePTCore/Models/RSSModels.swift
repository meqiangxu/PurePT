import CryptoKit
import Foundation

/// Pattern matching strategy used by an RSS filter rule.
public enum RSSMatchMode: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Comma- or space-separated keyword matching.
  case keywords
  /// Regular expression pattern matching.
  case regex

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display label for the matching mode.
  public var label: String {
    switch self {
    case .keywords:
      return L10n.string("Keywords")
    case .regex:
      return L10n.string("Regex")
    }
  }
}

/// User-configured rule controlling which RSS feed items match and how they are added.
public struct RSSFilterRule: Identifiable, Codable, Equatable, Hashable, Sendable {
  /// Stable identifier for this rule.
  public var id: UUID
  /// User-facing name of the rule.
  public var name: String
  /// Whether this rule participates in feed evaluation.
  public var isEnabled: Bool
  /// Pattern matching mode (`keywords` or `regex`).
  public var matchMode: RSSMatchMode
  /// Inclusion pattern that matched items must satisfy.
  public var includePattern: String
  /// Exclusion pattern that disqualifies matching items.
  public var excludePattern: String
  /// Whether keyword/regex matching is case sensitive.
  public var caseSensitive: Bool
  /// Optional minimum payload size filter in bytes.
  public var minSizeBytes: Int64?
  /// Optional maximum payload size filter in bytes.
  public var maxSizeBytes: Int64?
  /// Optional download directory override for matched torrents.
  public var downloadDir: String?
  /// Labels applied to torrents added by this rule.
  public var labels: [String]
  /// Whether matched torrents should be added in a paused state.
  public var addPaused: Bool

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

  /// Creates an RSS filter rule.
  public init(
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

  /// Decodes an RSS filter rule with safe defaults for omitted fields.
  public init(from decoder: Decoder) throws {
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

/// Persisted metadata and filtering rules for an RSS feed subscription.
public struct RSSFeed: Identifiable, Codable, Equatable, Sendable {
  /// Minimum allowed feed polling interval in minutes.
  public static let minPollIntervalMinutes: Int = 5
  /// Maximum allowed feed polling interval in minutes.
  public static let maxPollIntervalMinutes: Int = 1440
  /// Default feed polling interval in minutes.
  public static let defaultPollIntervalMinutes: Int = 15
  /// Maximum number of deduplicated item keys retained per feed.
  public static let maxSeenItemKeys: Int = 2000

  /// Stable identifier for this RSS feed (matching its Keychain URL secret).
  public var id: UUID
  /// User-facing feed display name.
  public var name: String
  /// Passkey-redacted URL string safe for display and logs.
  public var redactedURLPreview: String
  /// Polling cadence in minutes clamped to allowed bounds.
  public var pollIntervalMinutes: Int
  /// Whether periodic polling is enabled for this feed.
  public var isEnabled: Bool
  /// Ordered filter rules evaluated against incoming items.
  public var rules: [RSSFilterRule]
  /// Bounded list of previously seen item deduplication keys.
  public var seenItemKeys: [String]
  /// Whether the feed has recorded its initial baseline of existing items.
  public var hasCompletedInitialBaseline: Bool
  /// Timestamp of the last completed poll, if any.
  public var lastFetchedAt: Date?
  /// Sanitized error message from the most recent failed poll, if any.
  public var lastErrorMessage: String?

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

  /// Creates an RSS feed configuration.
  public init(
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

  /// Decodes an RSS feed subscription with bounded polling interval and seen-key history.
  public init(from decoder: Decoder) throws {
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

  /// Clamps a polling interval in minutes into `[minPollIntervalMinutes, maxPollIntervalMinutes]`.
  public static func clampPollInterval(_ minutes: Int) -> Int {
    min(max(minutes, minPollIntervalMinutes), maxPollIntervalMinutes)
  }

  /// Appends a single deduplication key if not already seen, evicting older entries if needed.
  public mutating func recordSeenKey(_ key: String) {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !seenItemKeys.contains(trimmed) else { return }
    seenItemKeys.append(trimmed)
    if seenItemKeys.count > Self.maxSeenItemKeys {
      seenItemKeys.removeFirst(seenItemKeys.count - Self.maxSeenItemKeys)
    }
  }

  /// Appends multiple unseen deduplication keys while preserving the configured capacity cap.
  public mutating func markSeenKeys(_ keys: [String]) {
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

/// Parsed entry from an RSS or Atom feed.
public struct RSSFeedItem: Identifiable, Equatable, Hashable, Sendable {
  /// Stable SHA-256 deduplication key derived from redacted item identity fields.
  public let id: String
  /// Title of the feed entry.
  public let title: String
  /// Optional `<guid>` or `<id>` string.
  public let guid: String?
  /// Optional alternate link URL string.
  public let link: String?
  /// Optional `.torrent` enclosure or download URL string.
  public let downloadURL: String?
  /// Optional payload byte size declared by the feed.
  public let sizeBytes: Int64?
  /// Publication date, if parsed from the feed.
  public let publishedAt: Date?
  /// Category tags attached to the feed entry.
  public let categories: [String]

  /// Creates an RSS feed item, deriving a deduplication ID when omitted.
  public init(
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

  /// Passkey-redacted download URL suitable for logs and UI display.
  public var redactedDownloadURL: String? {
    downloadURL.map { SensitiveTextRedactor.redactTrackerURL($0) }
  }

  /// Passkey-redacted alternate link suitable for logs and UI display.
  public var redactedLink: String? {
    link.map { SensitiveTextRedactor.redactTrackerURL($0) }
  }

  /// Computes a deterministic SHA-256 deduplication key without exposing raw passkeys.
  ///
  /// Preserves non-secret item identifiers (path UUIDs, infohashes, and release slugs) while
  /// stripping volatile credentials. Falls back to subsequent candidates or the item title when
  /// redaction removes all distinguishing components from a URL.
  ///
  /// - Note: When called standalone for a single item, unlabeled high-entropy path passkeys
  ///   (for example `/download/<32-hex>/1.torrent`) cannot be distinguished from release
  ///   identifiers without feed-level context; `RSSFeedParser.parse` automatically detects and
  ///   redacts feed-invariant unlabeled path tokens when computing parsed item IDs.
  public static func makeDedupeKey(
    guid: String?,
    downloadURL: String?,
    link: String?,
    title: String
  ) -> String {
    makeDedupeKey(
      guid: guid,
      downloadURL: downloadURL,
      link: link,
      title: title,
      invariantSlotTokens: [:]
    )
  }

  static func makeDedupeKey(
    guid: String?,
    downloadURL: String?,
    link: String?,
    title: String,
    invariantSlotTokens: [SensitiveTextRedactor.FeedPathSlot: String]
  ) -> String {
    let urlCandidates: [String?] = [guid, downloadURL, link]
    var firstFallback: String?

    for candidate in urlCandidates {
      guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
      else {
        continue
      }
      let (redacted, lostDistinguishing) =
        SensitiveTextRedactor.redactURLPreservingItemIdentity(
          raw,
          invariantSlotTokens: invariantSlotTokens
        )
      if !lostDistinguishing {
        return sha256Hex(redacted)
      }
      if firstFallback == nil {
        firstFallback = redacted
      }
    }

    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let redactedTitle =
      trimmedTitle.isEmpty
      ? ""
      : SensitiveTextRedactor.redactTitlePreservingItemIdentity(trimmedTitle)
    let identity: String
    if let firstFallback {
      identity = redactedTitle.isEmpty ? firstFallback : "\(firstFallback)\n\(redactedTitle)"
    } else {
      identity = redactedTitle
    }
    return sha256Hex(identity)
  }

  private static func sha256Hex(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

/// Parsed RSS or Atom feed document containing an optional channel title and items.
public struct RSSParsedFeed: Equatable, Sendable {
  /// Feed channel title, if present.
  public let title: String?
  /// Parsed feed items in document order.
  public let items: [RSSFeedItem]

  /// Creates a parsed feed snapshot.
  public init(title: String?, items: [RSSFeedItem]) {
    self.title = title
    self.items = items
  }
}

/// Pairing of a matched RSS item and the rule that selected it.
public struct RSSRuleMatch: Equatable, Sendable {
  /// Matched feed item.
  public let item: RSSFeedItem
  /// First enabled rule matching `item`.
  public let rule: RSSFilterRule

  /// Creates a rule match pair.
  public init(item: RSSFeedItem, rule: RSSFilterRule) {
    self.item = item
    self.rule = rule
  }
}

/// Preview evaluation state for an RSS item against a feed's rules and seen history.
public struct RSSItemEvaluation: Identifiable, Equatable, Sendable {
  /// Stable item deduplication identifier.
  public var id: String { item.id }
  /// Evaluated RSS feed item.
  public let item: RSSFeedItem
  /// Matching filter rule, or `nil` if no enabled rule matched.
  public let matchedRule: RSSFilterRule?
  /// Whether this item's key is already recorded as seen.
  public let isSeen: Bool

  /// Creates an item evaluation record.
  public init(item: RSSFeedItem, matchedRule: RSSFilterRule?, isSeen: Bool) {
    self.item = item
    self.matchedRule = matchedRule
    self.isSeen = isSeen
  }
}

/// Validation errors returned when saving or testing an `RSSFilterRule`.
public enum RSSRuleValidationError: LocalizedError, Equatable, Sendable {
  /// Rule name was blank.
  case emptyName
  /// Neither an include pattern nor any size bound was provided.
  case emptyMatchCriteria
  /// Include pattern failed regular expression compilation.
  case invalidIncludeRegex(String)
  /// Exclude pattern failed regular expression compilation.
  case invalidExcludeRegex(String)
  /// Minimum or maximum size bound was negative.
  case negativeSizeBound
  /// Minimum size bound exceeded maximum size bound.
  case minSizeExceedsMaxSize

  /// Localized human-readable error message.
  public var errorDescription: String? {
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

/// Validation errors returned when validating an RSS feed URL.
public enum RSSFeedURLValidationError: LocalizedError, Equatable, Sendable {
  /// Feed URL string was empty.
  case emptyURL
  /// URL failed parsing or lacked a host.
  case invalidURL
  /// URL scheme was neither `http` nor `https`.
  case unsupportedScheme

  /// Localized human-readable error message.
  public var errorDescription: String? {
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

/// Summary counts produced by polling an RSS feed and adding matched torrents.
public struct RSSFeedPollResult: Equatable, Sendable {
  /// Identifier of the polled RSS feed.
  public let feedID: UUID
  /// Total items fetched from the feed document.
  public let fetchedCount: Int
  /// Items matching at least one enabled rule.
  public let matchedCount: Int
  /// New torrents successfully added to the daemon.
  public let addedCount: Int
  /// Torrents rejected by Transmission as duplicates.
  public let duplicateCount: Int
  /// Matches blocked by PT safety or URL policies.
  public let blockedCount: Int
  /// Matches that failed to fetch or add due to an error.
  public let failedCount: Int

  /// Creates a poll result summary.
  public init(
    feedID: UUID,
    fetchedCount: Int,
    matchedCount: Int,
    addedCount: Int,
    duplicateCount: Int,
    blockedCount: Int,
    failedCount: Int
  ) {
    self.feedID = feedID
    self.fetchedCount = fetchedCount
    self.matchedCount = matchedCount
    self.addedCount = addedCount
    self.duplicateCount = duplicateCount
    self.blockedCount = blockedCount
    self.failedCount = failedCount
  }
}
