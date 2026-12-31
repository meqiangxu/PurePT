import Foundation

/// Keyword matching semantics for a `MobileAutoCategoryRule`.
public enum MobileAutoRuleKeywordMatchMode: String, Codable, CaseIterable, Identifiable, Hashable,
  Sendable
{
  /// Matches when any configured keyword appears in the torrent name or file paths.
  case any
  /// Matches only when every configured keyword appears in the torrent name or file paths.
  case all

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized short display label.
  public var displayLabel: String {
    switch self {
    case .any:
      return L10n.string("Match Any Keyword")
    case .all:
      return L10n.string("Match All Keywords")
    }
  }
}

/// Validation errors returned when saving or verifying a `MobileAutoCategoryRule`.
public enum MobileAutoCategoryRuleError: LocalizedError, Equatable, Sendable {
  /// Rule name was empty after trimming and redaction.
  case emptyName
  /// Rule did not specify either a tracker host or at least one keyword.
  case missingMatchCriteria
  /// Rule did not specify a category, label, or directory preset assignment.
  case missingAction
  /// Configured tracker host or suffix pattern was invalid.
  case invalidTrackerHost(String)
  /// Configured directory preset failed remote path safety validation.
  case invalidDirectoryPreset(String)

  /// Localized, redacted error description suitable for UI alerts.
  public var errorDescription: String? {
    switch self {
    case .emptyName:
      return L10n.string("Enter a rule name.")
    case .missingMatchCriteria:
      return L10n.string("Add a tracker host or at least one keyword for this rule.")
    case .missingAction:
      return L10n.string("Choose a category, at least one label, or a directory preset.")
    case .invalidTrackerHost(let host):
      return L10n.format(
        "Tracker host \"%@\" is invalid for this match mode.",
        SensitiveTextRedactor.redactSensitiveText(host)
      )
    case .invalidDirectoryPreset(let path):
      return L10n.format(
        "Directory preset \"%@\" is invalid or unsafe.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    }
  }
}

/// User-defined automatic categorization, labeling, and preset routing rule for mobile imports.
public struct MobileAutoCategoryRule: Codable, Identifiable, Equatable, Hashable, Sendable {
  /// Stable unique identifier for this rule.
  public let id: UUID
  /// Human-readable display name sanitized against pasted secrets.
  public var name: String {
    didSet {
      let sanitized = Self.sanitizeName(name)
      if name != sanitized {
        name = sanitized
      }
    }
  }
  /// Whether this rule participates in preview classification.
  public var isEnabled: Bool
  /// Ordering priority where smaller values win deterministically over larger values.
  public var priority: Int
  /// Optional target server UUID (`nil` applies globally across saved servers).
  public var serverID: UUID?
  /// Optional normalized tracker host (never contains schemes, queries, or passkeys).
  public var trackerHost: String? {
    didSet {
      let normalized = Self.normalizeTrackerHost(trackerHost)
      if trackerHost != normalized {
        trackerHost = normalized
      }
    }
  }
  /// Exact or domain-suffix (`*.`) matching mode for `trackerHost`.
  public var trackerMatchKind: TrackerHostMatchKind
  /// Case-, diacritic-, and width-insensitive keywords matched against torrent name and file paths.
  public var nameKeywords: [String] {
    didSet {
      let normalized = Self.normalizeKeywords(nameKeywords)
      if nameKeywords != normalized {
        nameKeywords = normalized
      }
    }
  }
  /// Whether any or all configured keywords must match.
  public var keywordMatchMode: MobileAutoRuleKeywordMatchMode
  /// Optional daemon category name (applied on backends with `supportsCategories`).
  public var category: String? {
    didSet {
      let normalized = TorrentCategoryUtility.normalizeName(category)
      if category != normalized {
        category = normalized
      }
    }
  }
  /// Normalized labels applied when this rule wins.
  public var labels: [String] {
    didSet {
      let normalized = TorrentLabelUtility.normalizeList(labels)
      if labels != normalized {
        labels = normalized
      }
    }
  }
  /// Optional label substituted when `category` is requested on a backend without categories.
  public var fallbackLabelWhenCategoryUnsupported: String? {
    didSet {
      let normalized = Self.normalizeOptionalLabel(fallbackLabelWhenCategoryUnsupported)
      if fallbackLabelWhenCategoryUnsupported != normalized {
        fallbackLabelWhenCategoryUnsupported = normalized
      }
    }
  }
  /// Optional saved remote directory preset path for this rule.
  public var directoryPreset: String? {
    didSet {
      let normalized = Self.normalizeOptionalPreset(directoryPreset)
      if directoryPreset != normalized {
        directoryPreset = normalized
      }
    }
  }

  /// Coding keys serialized into `UserDefaults`.
  public enum CodingKeys: String, CodingKey {
    case id
    case name
    case isEnabled
    case priority
    case serverID
    case trackerHost
    case trackerMatchKind
    case nameKeywords
    case keywordMatchMode
    case category
    case labels
    case fallbackLabelWhenCategoryUnsupported
    case directoryPreset
  }

  /// Creates a sanitized automatic category rule.
  public init(
    id: UUID = UUID(),
    name: String,
    isEnabled: Bool = true,
    priority: Int = 100,
    serverID: UUID? = nil,
    trackerHost: String? = nil,
    trackerMatchKind: TrackerHostMatchKind = .exact,
    nameKeywords: [String] = [],
    keywordMatchMode: MobileAutoRuleKeywordMatchMode = .any,
    category: String? = nil,
    labels: [String] = [],
    fallbackLabelWhenCategoryUnsupported: String? = nil,
    directoryPreset: String? = nil
  ) {
    self.id = id
    self.name = Self.sanitizeName(name)
    self.isEnabled = isEnabled
    self.priority = priority
    self.serverID = serverID
    self.trackerHost = Self.normalizeTrackerHost(trackerHost)
    self.trackerMatchKind = trackerMatchKind
    self.nameKeywords = Self.normalizeKeywords(nameKeywords)
    self.keywordMatchMode = keywordMatchMode
    self.category = TorrentCategoryUtility.normalizeName(category)
    self.labels = TorrentLabelUtility.normalizeList(labels)
    self.fallbackLabelWhenCategoryUnsupported = Self.normalizeOptionalLabel(
      fallbackLabelWhenCategoryUnsupported
    )
    self.directoryPreset = Self.normalizeOptionalPreset(directoryPreset)
  }

  /// Decodes a rule while failing closed on empty names or missing match criteria.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(UUID.self, forKey: .id)
    let rawName = try container.decode(String.self, forKey: .name)
    let sanitizedName = Self.sanitizeName(rawName)
    guard !sanitizedName.isEmpty else {
      throw DecodingError.dataCorruptedError(
        forKey: .name,
        in: container,
        debugDescription: "Empty auto-category rule name"
      )
    }
    let rawTracker = try container.decodeIfPresent(String.self, forKey: .trackerHost)
    let normalizedTracker = Self.normalizeTrackerHost(rawTracker)
    guard normalizedTracker != "" else {
      throw DecodingError.dataCorruptedError(
        forKey: .trackerHost, in: container, debugDescription: "Invalid tracker host")
    }
    let rawKeywords = try container.decodeIfPresent([String].self, forKey: .nameKeywords) ?? []
    let normalizedKeywords = Self.normalizeKeywords(rawKeywords)
    guard normalizedTracker != nil || !normalizedKeywords.isEmpty else {
      throw DecodingError.dataCorruptedError(
        forKey: .nameKeywords,
        in: container,
        debugDescription: "Auto-category rule missing match criteria"
      )
    }

    self.id = id
    self.name = sanitizedName
    self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    self.priority = try container.decodeIfPresent(Int.self, forKey: .priority) ?? 100
    self.serverID = try container.decodeIfPresent(UUID.self, forKey: .serverID)
    self.trackerHost = normalizedTracker
    self.trackerMatchKind =
      try container.decodeIfPresent(TrackerHostMatchKind.self, forKey: .trackerMatchKind) ?? .exact
    self.nameKeywords = normalizedKeywords
    self.keywordMatchMode =
      try container.decodeIfPresent(
        MobileAutoRuleKeywordMatchMode.self,
        forKey: .keywordMatchMode
      ) ?? .any
    let rawCategory = try container.decodeIfPresent(String.self, forKey: .category)
    self.category = TorrentCategoryUtility.normalizeName(rawCategory)
    let rawLabels = try container.decodeIfPresent([String].self, forKey: .labels) ?? []
    self.labels = TorrentLabelUtility.normalizeList(rawLabels)
    let rawFallback = try container.decodeIfPresent(
      String.self,
      forKey: .fallbackLabelWhenCategoryUnsupported
    )
    self.fallbackLabelWhenCategoryUnsupported = Self.normalizeOptionalLabel(rawFallback)
    let rawPreset = try container.decodeIfPresent(String.self, forKey: .directoryPreset)
    self.directoryPreset = Self.normalizeOptionalPreset(rawPreset)
  }

  /// Validates rule fields before persistence.
  public func validate() throws(MobileAutoCategoryRuleError) {
    guard !name.isEmpty else {
      throw .emptyName
    }
    guard trackerHost != nil || !nameKeywords.isEmpty else {
      throw .missingMatchCriteria
    }
    guard category != nil || !labels.isEmpty || directoryPreset != nil else {
      throw .missingAction
    }
    if let trackerHost,
      trackerHost.isEmpty
        || (trackerMatchKind == .domainSuffix && !TrackerHostRule.isValidSuffixHost(trackerHost))
    {
      throw .invalidTrackerHost(trackerHost)
    }
    if let directoryPreset, ImportRoutingResolver.validatePathSafety(directoryPreset) == nil {
      throw .invalidDirectoryPreset(directoryPreset)
    }
  }

  /// Parses comma-separated keywords into normalized deduplicated entries.
  public static func normalizeKeywords(_ rawKeywords: [String]) -> [String] {
    var result: [String] = []
    var seen = Set<String>()
    for raw in rawKeywords {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let key = trimmed.folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        locale: Locale(identifier: "en_US_POSIX")
      )
      if seen.insert(key).inserted {
        result.append(trimmed)
      }
    }
    return result
  }

  private static func sanitizeName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return SensitiveTextRedactor.redactSensitiveText(trimmed)
  }

  private static func normalizeTrackerHost(_ raw: String?) -> String? {
    guard let raw else { return nil }
    // Preserve invalid input as an empty host, not a missing filter. Never retain raw secrets.
    return TrackerHitAndRunOverride.normalizeHost(raw)
  }

  private static func normalizeOptionalLabel(_ raw: String?) -> String? {
    guard let raw else { return nil }
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(raw), !normalized.isEmpty else {
      return nil
    }
    return normalized
  }

  private static func normalizeOptionalPreset(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : (DownloadDirectoryCatalog.normalizePath(trimmed) ?? trimmed)
  }
}

/// Resolution status for an automatic category assignment relative to live server capabilities.
public enum MobileAutoCategoryStatus: Equatable, Sendable {
  /// No enabled rule matched this import.
  case noRuleMatched
  /// Matched rule assigned a category verified present on the target server.
  case matchedAvailable(category: String, savePath: String?)
  /// Matched rule requested a category that does not exist on the target server.
  case unavailableOnServer(requestedCategory: String, availableCategories: [String])
  /// Server supports categories, but the live category list could not be fetched for verification.
  case unverifiedServerCategories(requestedCategory: String)
  /// Target backend does not support categories (fell back deterministically to label/none).
  case unsupportedByBackend(requestedCategory: String, fallbackLabel: String?)
}

/// Deterministic preview result produced by `MobileAutoCategoryResolver`.
public struct MobileAutoCategoryPreview: Equatable, Sendable {
  /// Empty preview used when no rules apply or auto-classification is disabled.
  public static let none = MobileAutoCategoryPreview(
    winningRuleID: nil,
    winningRuleName: nil,
    shadowedRuleNames: [],
    resolvedCategory: nil,
    resolvedLabels: [],
    resolvedDirectoryPreset: nil,
    categoryStatus: .noRuleMatched,
    presetStatus: .serverDefault,
    availableCategories: [],
    categoriesLoaded: false,
    notices: []
  )

  /// Identifier of the winning rule, if any.
  public let winningRuleID: UUID?
  /// Sanitized name of the winning rule, if any.
  public let winningRuleName: String?
  /// Names of lower-precedence matching rules shadowed by the winner.
  public let shadowedRuleNames: [String]
  /// Resolved category name safe to submit (or `nil` when fallback/uncategorized applies).
  public let resolvedCategory: String?
  /// Resolved normalized labels including any Transmission category fallback label.
  public let resolvedLabels: [String]
  /// False when the server explicitly reports no support for labels.
  public let supportsLabels: Bool
  /// Resolved saved preset path verified present on the target server, if any.
  public private(set) var resolvedDirectoryPreset: String?
  /// Category capability and availability status.
  public let categoryStatus: MobileAutoCategoryStatus
  /// Preset verification status for any rule-requested destination preset.
  public private(set) var presetStatus: MobilePresetResolutionStatus
  /// Dedicated localized warning when the winning rule's preset is missing on the target server.
  public private(set) var missingPresetNotice: String?
  /// Server-reported categories available for pre-submit override pickers.
  public let availableCategories: [TorrentCategory]
  /// True when the server's category list was loaded successfully during preview.
  public let categoriesLoaded: Bool
  /// Redacted, localized explanation notices covering overlaps and category fallbacks.
  public private(set) var notices: [String]

  /// True when more than one enabled rule matched and a deterministic winner was chosen.
  public var hasOverlappingRules: Bool {
    !shadowedRuleNames.isEmpty
  }

  mutating func resolvePreset(_ path: String, profile: ServerProfile, defaultDir: String?) {
    if let previous = missingPresetNotice { notices.removeAll { $0 == previous } }
    if profile.downloadDirPresets.compactMap(DownloadDirectoryCatalog.normalizePath).contains(path)
    {
      resolvedDirectoryPreset = path
      presetStatus = .matchedPreset(path: path)
      missingPresetNotice = nil
    } else {
      resolvedDirectoryPreset = nil
      presetStatus = .missingPreset(requestedPath: path, fallbackDir: defaultDir)
      let notice = L10n.format(
        "Preset \"%@\" is missing on %@.",
        SafetyRedactor.redactText(path, secrets: [profile.password]),
        SafetyRedactor.redactText(profile.name, secrets: [profile.password]))
      missingPresetNotice = notice
      notices.append(notice)
    }
  }

  /// Creates a `MobileAutoCategoryPreview`.
  public init(
    winningRuleID: UUID?,
    winningRuleName: String?,
    shadowedRuleNames: [String],
    resolvedCategory: String?,
    resolvedLabels: [String],
    resolvedDirectoryPreset: String?,
    categoryStatus: MobileAutoCategoryStatus,
    presetStatus: MobilePresetResolutionStatus,
    missingPresetNotice: String? = nil,
    availableCategories: [TorrentCategory],
    categoriesLoaded: Bool,
    notices: [String],
    supportsLabels: Bool = true
  ) {
    self.supportsLabels = supportsLabels
    self.winningRuleID = winningRuleID
    self.winningRuleName = winningRuleName
    self.shadowedRuleNames = shadowedRuleNames
    self.resolvedCategory = resolvedCategory
    self.resolvedLabels = resolvedLabels
    self.resolvedDirectoryPreset = resolvedDirectoryPreset
    self.categoryStatus = categoryStatus
    self.presetStatus = presetStatus
    self.missingPresetNotice = missingPresetNotice
    self.availableCategories = availableCategories
    self.categoriesLoaded = categoriesLoaded
    self.notices = notices
  }
}

/// Pure deterministic resolver evaluating automatic categories, labels, and presets for imports.
public enum MobileAutoCategoryResolver: Sendable {
  private struct MatchedCandidate {
    let rule: MobileAutoCategoryRule
    let originalIndex: Int
    let isServerScoped: Bool
    let hasTracker: Bool
    let hasKeywords: Bool
    let isExactHost: Bool
    let trackerHostLength: Int
    let matchedKeywordCount: Int
  }

  /// Evaluates enabled rules for a transfer using trusted tracker metadata and file paths only.
  public static func resolve(
    trackerHosts: [String],
    torrentName: String,
    filePaths: [String],
    serverProfile: ServerProfile,
    capabilities: BackendCapabilities,
    sessionDownloadDir: String?,
    availableCategories: [TorrentCategory]?,
    rules: [MobileAutoCategoryRule],
    supportsLabels: Bool = true
  ) -> MobileAutoCategoryPreview {
    let normalizedTrackers = TrackerProfileResolver.normalizeStructuredHosts(trackerHosts)
    let normalizedSessionDir = sessionDownloadDir.flatMap(DownloadDirectoryCatalog.normalizePath)
    let sortedAvailable = (availableCategories ?? []).sorted { lhs, rhs in
      let compared = lhs.name.localizedStandardCompare(rhs.name)
      if compared != .orderedSame { return compared == .orderedAscending }
      return lhs.name < rhs.name
    }
    let categoriesLoaded = availableCategories != nil

    let foldLocale = Locale(identifier: "en_US_POSIX")
    let haystackParts = ([torrentName] + filePaths).map {
      $0.folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        locale: foldLocale
      )
    }

    var matches: [MatchedCandidate] = []
    for (index, rule) in rules.enumerated() {
      guard rule.isEnabled else { continue }
      if let scopedServerID = rule.serverID, scopedServerID != serverProfile.id {
        continue
      }
      if let candidate = evaluateMatch(
        rule: rule,
        originalIndex: index,
        normalizedTrackers: normalizedTrackers,
        haystackParts: haystackParts,
        foldLocale: foldLocale
      ) {
        matches.append(candidate)
      }
    }

    guard !matches.isEmpty else {
      return MobileAutoCategoryPreview(
        winningRuleID: nil,
        winningRuleName: nil,
        shadowedRuleNames: [],
        resolvedCategory: nil,
        resolvedLabels: [],
        resolvedDirectoryPreset: nil,
        categoryStatus: .noRuleMatched,
        presetStatus: .serverDefault,
        availableCategories: sortedAvailable,
        categoriesLoaded: categoriesLoaded,
        notices: [], supportsLabels: supportsLabels
      )
    }

    matches.sort(by: compareMatches)
    let winner = matches[0].rule
    let shadowedNames = matches.dropFirst().map(\.rule.name)
    var notices: [String] = []

    if !shadowedNames.isEmpty {
      notices.append(
        L10n.format(
          "Multiple rules matched. Using \"%@\" over: %@.",
          winner.name,
          shadowedNames.joined(separator: ", ")
        )
      )
    }

    var resolvedLabels = supportsLabels ? TorrentLabelUtility.normalizeList(winner.labels) : []
    if !supportsLabels && (!winner.labels.isEmpty || winner.category != nil) {
      notices.append(L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"))
    }
    var resolvedCategory: String?
    let categoryStatus: MobileAutoCategoryStatus

    if let requestedCategory = winner.category {
      if !capabilities.supportsCategories {
        let fallbackLabel =
          supportsLabels
          ? (winner.fallbackLabelWhenCategoryUnsupported
            ?? TorrentLabelUtility.normalizeSingleLabel(requestedCategory)) : nil
        if let fallbackLabel, !fallbackLabel.isEmpty {
          resolvedLabels = TorrentLabelUtility.normalizeList(resolvedLabels + [fallbackLabel])
          notices.append(
            L10n.format(
              "%@ does not support categories. Applied label \"%@\" instead of category \"%@\".",
              serverProfile.engine.displayName,
              fallbackLabel,
              requestedCategory
            )
          )
        } else {
          notices.append(
            L10n.format(
              "%@ does not support categories. Skipped category \"%@\".",
              serverProfile.engine.displayName,
              requestedCategory
            )
          )
        }
        categoryStatus = .unsupportedByBackend(
          requestedCategory: requestedCategory,
          fallbackLabel: fallbackLabel
        )
      } else if let availableCategories {
        if let matched = availableCategories.first(where: { $0.name == requestedCategory }) {
          resolvedCategory = matched.name
          categoryStatus = .matchedAvailable(
            category: matched.name,
            savePath: matched.savePath.isEmpty ? nil : matched.savePath
          )
        } else {
          let availableNames = sortedAvailable.map(\.name)
          categoryStatus = .unavailableOnServer(
            requestedCategory: requestedCategory,
            availableCategories: availableNames
          )
          notices.append(
            L10n.format(
              "Category \"%@\" is not available on %@. Falling back to uncategorized.",
              requestedCategory,
              SensitiveTextRedactor.redactSensitiveText(serverProfile.name)
            )
          )
        }
      } else {
        categoryStatus = .unverifiedServerCategories(requestedCategory: requestedCategory)
        notices.append(
          L10n.format(
            "Could not verify whether category \"%@\" exists on %@. Falling back to uncategorized.",
            requestedCategory,
            SensitiveTextRedactor.redactSensitiveText(serverProfile.name)
          )
        )
      }
    } else {
      categoryStatus = .noRuleMatched
    }

    var result = MobileAutoCategoryPreview(
      winningRuleID: winner.id,
      winningRuleName: winner.name,
      shadowedRuleNames: shadowedNames,
      resolvedCategory: resolvedCategory,
      resolvedLabels: resolvedLabels,
      resolvedDirectoryPreset: nil,
      categoryStatus: categoryStatus,
      presetStatus: .serverDefault,
      availableCategories: sortedAvailable,
      categoriesLoaded: categoriesLoaded,
      notices: notices, supportsLabels: supportsLabels
    )
    if let raw = winner.directoryPreset, let path = DownloadDirectoryCatalog.normalizePath(raw) {
      result.resolvePreset(path, profile: serverProfile, defaultDir: normalizedSessionDir)
    }
    return result
  }

  private static func evaluateMatch(
    rule: MobileAutoCategoryRule,
    originalIndex: Int,
    normalizedTrackers: [String],
    haystackParts: [String],
    foldLocale: Locale
  ) -> MatchedCandidate? {
    let hasTracker = rule.trackerHost != nil
    let hasKeywords = !rule.nameKeywords.isEmpty
    guard hasTracker || hasKeywords else { return nil }

    var matchedExact = false
    var trackerLength = 0
    if let host = rule.trackerHost {
      let hostRule = TrackerHostRule(host: host, matchKind: rule.trackerMatchKind)
      guard hostRule.isValid else { return nil }
      guard normalizedTrackers.contains(where: { hostRule.matches(normalizedHost: $0) }) else {
        return nil
      }
      matchedExact = hostRule.matchKind == .exact
      trackerLength = hostRule.host.count
    }

    var matchedKeywordCount = 0
    if hasKeywords {
      for keyword in rule.nameKeywords {
        let foldedKeyword = keyword.folding(
          options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
          locale: foldLocale
        )
        guard !foldedKeyword.isEmpty else { continue }
        if haystackParts.contains(where: { $0.contains(foldedKeyword) }) {
          matchedKeywordCount += 1
        }
      }
      switch rule.keywordMatchMode {
      case .any:
        guard matchedKeywordCount > 0 else { return nil }
      case .all:
        guard matchedKeywordCount == rule.nameKeywords.count else { return nil }
      }
    }

    return MatchedCandidate(
      rule: rule,
      originalIndex: originalIndex,
      isServerScoped: rule.serverID != nil,
      hasTracker: hasTracker,
      hasKeywords: hasKeywords,
      isExactHost: matchedExact,
      trackerHostLength: trackerLength,
      matchedKeywordCount: matchedKeywordCount
    )
  }

  private static func compareMatches(_ lhs: MatchedCandidate, _ rhs: MatchedCandidate) -> Bool {
    if lhs.rule.priority != rhs.rule.priority {
      return lhs.rule.priority < rhs.rule.priority
    }
    if lhs.isServerScoped != rhs.isServerScoped {
      return lhs.isServerScoped
    }
    let lhsSpecificity = specificityRank(lhs)
    let rhsSpecificity = specificityRank(rhs)
    if lhsSpecificity != rhsSpecificity {
      return lhsSpecificity > rhsSpecificity
    }
    if lhs.isExactHost != rhs.isExactHost {
      return lhs.isExactHost
    }
    if lhs.trackerHostLength != rhs.trackerHostLength {
      return lhs.trackerHostLength > rhs.trackerHostLength
    }
    if lhs.matchedKeywordCount != rhs.matchedKeywordCount {
      return lhs.matchedKeywordCount > rhs.matchedKeywordCount
    }
    if lhs.originalIndex != rhs.originalIndex {
      return lhs.originalIndex < rhs.originalIndex
    }
    return lhs.rule.id.uuidString < rhs.rule.id.uuidString
  }

  private static func specificityRank(_ candidate: MatchedCandidate) -> Int {
    if candidate.hasTracker && candidate.hasKeywords {
      return 3
    }
    if candidate.hasTracker {
      return 2
    }
    return 1
  }
}
