import Foundation

/// How a `TrackerHostRule` matches a normalized tracker host.
public enum TrackerHostMatchKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// Matches only the exact normalized host name or IP literal.
  case exact
  /// Matches subdomains of the normalized host across a dot boundary (`*.<host>`).
  case domainSuffix

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized short label for pickers and badges.
  public var shortLabel: String {
    switch self {
    case .exact:
      return L10n.string("Exact")
    case .domainSuffix:
      return L10n.string("Domain Suffix (*.)")
    }
  }
}

/// Errors produced when parsing or validating a `TrackerHostRule`.
public enum TrackerHostRuleError: LocalizedError, Equatable, Hashable, Sendable {
  /// Input did not produce a valid DNS host name or IP literal.
  case invalidHost(String)
  /// IPv4 and IPv6 literals cannot be configured as domain suffix rules.
  case ipLiteralCannotUseSuffix(String)
  /// Single-label hosts such as TLDs cannot be configured as domain suffix rules.
  case singleLabelCannotUseSuffix(String)

  /// Localized error description with sensitive text redacted.
  public var errorDescription: String? {
    switch self {
    case .invalidHost(let raw):
      let preview = TrackerHostRule.redactedDisplayInput(raw)
      if preview.isEmpty {
        return L10n.string("Enter a valid tracker host name or IP literal.")
      }
      return L10n.format("\"%@\" is not a valid tracker host name or IP literal.", preview)
    case .ipLiteralCannotUseSuffix(let host):
      return L10n.format(
        "IP address \"%@\" cannot use domain suffix matching. Use Exact matching instead.",
        SensitiveTextRedactor.redactSensitiveText(host)
      )
    case .singleLabelCannotUseSuffix(let host):
      return L10n.format(
        "Single-label host \"%@\" cannot use domain suffix matching. Use a multi-label domain.",
        SensitiveTextRedactor.redactSensitiveText(host)
      )
    }
  }
}

/// Normalized host-only matching rule belonging to a `TrackerProfile`.
public struct TrackerHostRule: Codable, Hashable, Sendable {
  /// Lowercase normalized host name or IP literal without scheme, credentials, port, or path.
  public var host: String {
    didSet {
      let normalized = TrackerHitAndRunOverride.normalizeHost(host)
      if host != normalized {
        host = normalized
      }
    }
  }

  /// Matching mode applied to `host`.
  public var matchKind: TrackerHostMatchKind

  /// Coding keys for serializing `TrackerHostRule`.
  public enum CodingKeys: String, CodingKey {
    /// Normalized host key.
    case host
    /// Match kind key.
    case matchKind
  }

  /// Creates a normalized tracker host rule, downgrading invalid suffix rules to `.exact`.
  public init(host: String, matchKind: TrackerHostMatchKind = .exact) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(host)
    self.host = normalized
    if matchKind == .domainSuffix && !Self.isValidSuffixHost(normalized) {
      self.matchKind = .exact
    } else {
      self.matchKind = matchKind
    }
  }

  /// Decodes a host rule while re-normalizing `host` and downgrading invalid suffix rules.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawHost = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
    let decodedKind =
      try container.decodeIfPresent(TrackerHostMatchKind.self, forKey: .matchKind) ?? .exact
    let detectedWildcard = Self.hasExplicitWildcardPrefix(rawHost)
    let normalized = TrackerHitAndRunOverride.normalizeHost(rawHost)
    let effectiveKind: TrackerHostMatchKind
    if decodedKind == .domainSuffix || detectedWildcard {
      effectiveKind = Self.isValidSuffixHost(normalized) ? .domainSuffix : .exact
    } else {
      effectiveKind = .exact
    }
    self.host = normalized
    self.matchKind = effectiveKind
  }

  /// User-facing host pattern (`*.<host>` for suffix rules, otherwise `<host>`).
  public var displayPattern: String {
    guard !host.isEmpty else { return "" }
    return matchKind == .domainSuffix ? "*.\(host)" : host
  }

  /// Returns `true` when `host` is non-empty and valid for its configured `matchKind`.
  public var isValid: Bool {
    guard !host.isEmpty else { return false }
    if matchKind == .domainSuffix {
      return Self.isValidSuffixHost(host)
    }
    return true
  }

  /// Parses a user-supplied host or full announce URL into a safe host-only `TrackerHostRule`.
  public static func parse(
    _ raw: String,
    explicitMatchKind: TrackerHostMatchKind? = nil
  ) -> Result<TrackerHostRule, TrackerHostRuleError> {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .failure(.invalidHost(raw))
    }

    let inferredSuffix = hasExplicitWildcardPrefix(trimmed)
    let resolvedKind = explicitMatchKind ?? (inferredSuffix ? .domainSuffix : .exact)
    let normalized = TrackerHitAndRunOverride.normalizeHost(trimmed)

    guard !normalized.isEmpty else {
      return .failure(.invalidHost(""))
    }

    if resolvedKind == .domainSuffix {
      if TrackerHitAndRunOverride.isIPLiteral(normalized) {
        return .failure(.ipLiteralCannotUseSuffix(normalized))
      }
      if !normalized.contains(".") {
        return .failure(.singleLabelCannotUseSuffix(normalized))
      }
    }

    return .success(TrackerHostRule(host: normalized, matchKind: resolvedKind))
  }

  /// Returns `true` when the normalized candidate host matches this rule across a dot boundary.
  public func matches(normalizedHost: String) -> Bool {
    let candidate = TrackerHitAndRunOverride.normalizeHost(normalizedHost)
    guard !candidate.isEmpty, !host.isEmpty else { return false }
    switch matchKind {
    case .exact:
      return candidate == host
    case .domainSuffix:
      guard Self.isValidSuffixHost(host),
        !TrackerHitAndRunOverride.isIPLiteral(candidate)
      else {
        return false
      }
      return candidate.hasSuffix(".\(host)")
    }
  }

  /// Returns `true` when `normalizedHost` is a multi-label non-IP domain eligible for suffix match.
  public static func isValidSuffixHost(_ normalizedHost: String) -> Bool {
    !normalizedHost.isEmpty
      && normalizedHost.contains(".")
      && !TrackerHitAndRunOverride.isIPLiteral(normalizedHost)
  }

  /// Strips schemes, credentials, paths, and queries before formatting invalid user input.
  public static func redactedDisplayInput(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let normalized = TrackerHitAndRunOverride.normalizeHost(trimmed)
    if !normalized.isEmpty {
      return hasExplicitWildcardPrefix(trimmed) ? "*.\(normalized)" : normalized
    }
    return ""
  }

  private static func hasExplicitWildcardPrefix(_ raw: String) -> Bool {
    var candidate = TrackerHitAndRunOverride.hostInputWithoutScheme(raw)
    if let boundary = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      candidate = String(candidate[..<boundary])
    }
    if let atIndex = candidate.lastIndex(of: "@") {
      candidate = String(candidate[candidate.index(after: atIndex)...])
    }
    return candidate.hasPrefix("*.")
  }
}

/// Per-tracker default paused state preference when importing torrents.
public enum TrackerPausedPreference: String, Codable, CaseIterable, Identifiable, Hashable, Sendable
{
  /// Inherit the add dialog or global default paused state.
  case inherit
  /// Start newly imported torrents immediately.
  case startImmediately
  /// Add newly imported torrents in a paused state.
  case addPaused

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display label for pickers and summaries.
  public var localizedLabel: String {
    switch self {
    case .inherit:
      return L10n.string("Inherit Default")
    case .startImmediately:
      return L10n.string("Start Immediately")
    case .addPaused:
      return L10n.string("Add Paused")
    }
  }
}

/// Persisted hold reasons that block unattended routing until repaired and confirmed.
public enum TrackerRoutingHoldReason: String, Codable, CaseIterable, Hashable, Sendable {
  /// Profile was restored from an archive and has not yet been reviewed by the user.
  case restoredPendingReview
  /// Profile's server or directory was remapped during archive restore.
  case remappedDestination
  /// Target server was deleted or target directory preset is missing or changed.
  case unresolvedDestination

  /// Localized human-readable description of this hold reason.
  public var localizedDescription: String {
    switch self {
    case .restoredPendingReview:
      return L10n.string("Restored from backup and pending review.")
    case .remappedDestination:
      return L10n.string("Destination was remapped during restore and needs confirmation.")
    case .unresolvedDestination:
      return L10n.string("Target server or directory preset is missing or changed.")
    }
  }
}

/// Site profile binding normalized tracker hosts and aliases to import defaults and H&R policy.
public struct TrackerProfile: Codable, Identifiable, Hashable, Sendable {
  /// Stable unique identifier for this tracker profile.
  public let id: UUID
  /// Human-readable site display name sanitized against pasted secrets or URLs.
  public var displayName: String {
    didSet {
      let sanitized = Self.sanitizeDisplayName(displayName)
      if displayName != sanitized {
        displayName = sanitized
      }
    }
  }
  /// Ordered host rules; the first entry is the primary host and remaining entries are aliases.
  public var hostRules: [TrackerHostRule]
  /// Optional target home server profile ID.
  public var serverID: UUID?
  /// Optional normalized directory preset path on the target server (`nil` uses server default).
  public var downloadDirectoryPreset: String?
  /// Normalized, case-preserving deduplicated labels applied on import.
  public var labels: [String]
  /// Optional daemon category name (e.g., for qBittorrent) exposed independently of `labels`.
  public var category: String? {
    didSet {
      let normalized = TorrentCategoryUtility.normalizeName(category)
      if category != normalized {
        category = normalized
      }
    }
  }
  /// Default paused behavior for imports matching this profile.
  public var pausedPreference: TrackerPausedPreference
  /// Optional link to an existing `TrackerHitAndRunOverride.id`.
  public var linkedHitAndRunOverrideID: UUID?
  /// Opt-in flag allowing future unattended import routing when destination is healthy.
  public var unattendedRoutingEnabled: Bool
  /// Persisted hold reasons blocking unattended routing across relaunches until repaired.
  public var routingHoldReasons: [TrackerRoutingHoldReason]

  /// Coding keys for serializing `TrackerProfile`.
  public enum CodingKeys: String, CodingKey {
    /// Identifier key.
    case id
    /// Display name key.
    case displayName
    /// Ordered host rules key.
    case hostRules
    /// Home server ID key.
    case serverID
    /// Directory preset path key.
    case downloadDirectoryPreset
    /// Default labels key.
    case labels
    /// Optional category key.
    case category
    /// Paused preference key.
    case pausedPreference
    /// Linked H&R override ID key.
    case linkedHitAndRunOverrideID
    /// Unattended routing opt-in key.
    case unattendedRoutingEnabled
    /// Persisted routing hold reasons key.
    case routingHoldReasons
  }

  /// Creates a sanitized tracker profile.
  public init(
    id: UUID = UUID(),
    displayName: String,
    hostRules: [TrackerHostRule],
    serverID: UUID? = nil,
    downloadDirectoryPreset: String? = nil,
    labels: [String] = [],
    category: String? = nil,
    pausedPreference: TrackerPausedPreference = .inherit,
    linkedHitAndRunOverrideID: UUID? = nil,
    unattendedRoutingEnabled: Bool = false,
    routingHoldReasons: [TrackerRoutingHoldReason] = []
  ) {
    self.id = id
    self.displayName = Self.sanitizeDisplayName(displayName)
    self.hostRules = hostRules
    self.serverID = serverID
    self.downloadDirectoryPreset = Self.normalizePresetPath(downloadDirectoryPreset)
    self.labels = Self.normalizeLabels(labels)
    self.category = TorrentCategoryUtility.normalizeName(category)
    self.pausedPreference = pausedPreference
    self.linkedHitAndRunOverrideID = linkedHitAndRunOverrideID
    let uniqueHolds = Self.deduplicateHoldReasons(routingHoldReasons)
    self.routingHoldReasons = uniqueHolds
    self.unattendedRoutingEnabled = uniqueHolds.isEmpty ? unattendedRoutingEnabled : false
  }

  /// Decodes a tracker profile while sanitizing names, hosts, presets, labels, and hold invariants.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try container.decode(UUID.self, forKey: .id)
    let rawName = try container.decode(String.self, forKey: .displayName)
    self.displayName = Self.sanitizeDisplayName(rawName)
    guard !displayName.isEmpty else {
      throw DecodingError.dataCorruptedError(
        forKey: .displayName, in: container, debugDescription: "Empty tracker profile name"
      )
    }
    // Dropping even one malformed rule could silently remove an alias's H&R protection.
    self.hostRules = try container.decode([TrackerHostRule].self, forKey: .hostRules)
    guard !hostRules.isEmpty, hostRules.allSatisfy(\.isValid) else {
      throw DecodingError.dataCorruptedError(
        forKey: .hostRules, in: container, debugDescription: "Missing or invalid tracker hosts"
      )
    }
    self.serverID = try container.decodeIfPresent(UUID.self, forKey: .serverID)
    let rawPreset = try container.decodeIfPresent(String.self, forKey: .downloadDirectoryPreset)
    self.downloadDirectoryPreset = Self.normalizePresetPath(rawPreset)
    let rawLabels = try container.decodeIfPresent([String].self, forKey: .labels) ?? []
    self.labels = Self.normalizeLabels(rawLabels)
    let rawCategory = try container.decodeIfPresent(String.self, forKey: .category)
    self.category = TorrentCategoryUtility.normalizeName(rawCategory)
    self.pausedPreference =
      try container.decodeIfPresent(TrackerPausedPreference.self, forKey: .pausedPreference)
      ?? .inherit
    self.linkedHitAndRunOverrideID = try container.decodeIfPresent(
      UUID.self,
      forKey: .linkedHitAndRunOverrideID
    )
    let rawHolds =
      try container.decodeIfPresent([TrackerRoutingHoldReason].self, forKey: .routingHoldReasons)
      ?? []
    let uniqueHolds = Self.deduplicateHoldReasons(rawHolds)
    self.routingHoldReasons = uniqueHolds
    let rawUnattended =
      try container.decodeIfPresent(Bool.self, forKey: .unattendedRoutingEnabled) ?? false
    self.unattendedRoutingEnabled = uniqueHolds.isEmpty ? rawUnattended : false
  }

  /// Primary host rule (the first entry in `hostRules`), if present.
  public var primaryHostRule: TrackerHostRule? {
    hostRules.first
  }

  /// Secondary alias host rules following the primary entry.
  public var aliasHostRules: [TrackerHostRule] {
    Array(hostRules.dropFirst())
  }

  /// Returns `true` when any persisted hold reason blocks unattended routing.
  public var hasRoutingHold: Bool {
    !routingHoldReasons.isEmpty
  }

  /// Trims and redacts any accidental secrets or URL query strings from a profile display name.
  public static func sanitizeDisplayName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return SensitiveTextRedactor.redactSensitiveText(trimmed)
  }

  /// Normalizes an optional download directory preset path.
  public static func normalizePresetPath(_ raw: String?) -> String? {
    guard let raw else { return nil }
    return DownloadDirectoryCatalog.normalizePath(raw)
  }

  /// Trims and case-insensitively deduplicates labels while preserving first-seen casing.
  public static func normalizeLabels(_ rawLabels: [String]) -> [String] {
    var result: [String] = []
    var seen = Set<String>()
    for raw in rawLabels {
      guard let normalized = TorrentLabelUtility.normalizeSingleLabel(raw), !normalized.isEmpty
      else {
        continue
      }
      let key = normalized.lowercased()
      if seen.insert(key).inserted {
        result.append(normalized)
      }
    }
    return result
  }

  /// Deduplicates routing hold reasons while preserving order.
  public static func deduplicateHoldReasons(
    _ reasons: [TrackerRoutingHoldReason]
  ) -> [TrackerRoutingHoldReason] {
    var result: [TrackerRoutingHoldReason] = []
    var seen = Set<TrackerRoutingHoldReason>()
    for reason in reasons where seen.insert(reason).inserted {
      result.append(reason)
    }
    return result
  }
}
