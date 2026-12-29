import Foundation

/// Preset minimum inactivity age thresholds for disk reclaiming.
public enum ReclaimInactivityPreset: Int, CaseIterable, Identifiable, Hashable, Sendable {
  /// No minimum inactivity requirement.
  case any = 0
  /// At least 14 inactive days.
  case days14 = 14
  /// At least 30 inactive days.
  case days30 = 30
  /// At least 60 inactive days.
  case days60 = 60
  /// At least 90 inactive days.
  case days90 = 90

  /// Raw day count identifier.
  public var id: Int { rawValue }
  /// Minimum inactivity days.
  public var days: Int { rawValue }

  /// Localized preset label.
  public var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("%lldd", rawValue)
  }
}

/// Preset minimum torrent size thresholds for disk reclaiming.
public enum ReclaimMinSizePreset: Int64, CaseIterable, Identifiable, Hashable, Sendable {
  /// No minimum size requirement.
  case any = 0
  /// At least 1 GiB.
  case gib1 = 1_073_741_824
  /// At least 5 GiB.
  case gib5 = 5_368_709_120
  /// At least 20 GiB.
  case gib20 = 21_474_836_480
  /// At least 50 GiB.
  case gib50 = 53_687_091_200
  /// At least 100 GiB.
  case gib100 = 107_374_182_400

  /// Raw byte threshold identifier.
  public var id: Int64 { rawValue }
  /// Minimum size in bytes.
  public var bytes: Int64 { rawValue }

  /// Localized preset label.
  public var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return Formatters.bytes(rawValue)
  }
}

/// Preset minimum tracker seeder count thresholds for disk reclaiming.
public enum ReclaimMinSeedersPreset: Int, CaseIterable, Identifiable, Hashable, Sendable {
  /// No minimum seeder requirement.
  case any = 0
  /// At least 3 seeders.
  case three = 3
  /// At least 5 seeders.
  case five = 5
  /// At least 10 seeders.
  case ten = 10
  /// At least 20 seeders.
  case twenty = 20

  /// Raw seeder count identifier.
  public var id: Int { rawValue }
  /// Minimum seeder count.
  public var count: Int { rawValue }

  /// Localized preset label.
  public var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("≥ %lld", rawValue)
  }
}

/// Preset minimum share ratio thresholds for disk reclaiming.
public enum ReclaimMinRatioPreset: Double, CaseIterable, Identifiable, Hashable, Sendable {
  /// No minimum ratio requirement.
  case any = 0.0
  /// Ratio at least 1.0.
  case one = 1.0
  /// Ratio at least 2.0.
  case two = 2.0
  /// Ratio at least 3.0.
  case three = 3.0
  /// Ratio at least 5.0.
  case five = 5.0

  /// Raw ratio identifier.
  public var id: Double { rawValue }
  /// Minimum share ratio.
  public var ratio: Double { rawValue }

  /// Localized preset label.
  public var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("≥ %@", String(format: "%.1f", rawValue))
  }
}

/// Sort options for ordering reclaimable seeding candidates.
public enum ReclaimSortOption: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// Sort by composite reclaim score.
  case score
  /// Sort by reclaimable payload size.
  case size
  /// Sort by inactive age.
  case inactivity
  /// Sort by tracker seeder count.
  case seeders
  /// Sort by share ratio.
  case ratio

  /// Raw string identifier.
  public var id: String { rawValue }

  /// Localized display title for this sort option.
  public var localizedTitle: String {
    switch self {
    case .score: return L10n.string("Reclaim Score")
    case .size: return L10n.string("Size")
    case .inactivity: return L10n.string("Inactive Age")
    case .seeders: return L10n.string("Seeders")
    case .ratio: return L10n.string("Ratio")
    }
  }

  /// Default sort direction (`false` for descending).
  public var defaultAscending: Bool {
    false
  }
}

/// Sanitized filtering criteria used by `SeedingReclaimer`.
public struct ReclaimCriteria: Codable, Equatable, Hashable, Sendable {
  /// Default minimum inactive days (`30`).
  public static let defaultMinInactiveDays = 30
  /// Default minimum payload size (`5 GiB`).
  public static let defaultMinSizeBytes: Int64 = 5 * 1_073_741_824
  /// Default minimum tracker seeders (`5`).
  public static let defaultMinSeeders = 5
  /// Default minimum share ratio (`1.0`).
  public static let defaultMinRatio = 1.0
  /// Upper bound on configurable inactivity days (`36,500`).
  public static let maxInactiveDays = 36_500
  /// Upper bound on configurable minimum seeders (`1,000,000`).
  public static let maxMinSeeders = 1_000_000
  /// Upper bound on configurable minimum ratio (`10,000.0`).
  public static let maxMinRatio = 10_000.0

  /// Minimum days since last activity.
  public var minInactiveDays: Int {
    didSet {
      let sanitized = Self.sanitizeInactiveDays(minInactiveDays)
      if minInactiveDays != sanitized {
        minInactiveDays = sanitized
      }
    }
  }

  /// Minimum completed payload size in bytes.
  public var minSizeBytes: Int64 {
    didSet {
      let sanitized = Self.sanitizeSizeBytes(minSizeBytes)
      if minSizeBytes != sanitized {
        minSizeBytes = sanitized
      }
    }
  }

  /// Minimum tracker seeder count.
  public var minSeeders: Int {
    didSet {
      let sanitized = Self.sanitizeSeeders(minSeeders)
      if minSeeders != sanitized {
        minSeeders = sanitized
      }
    }
  }

  /// Whether torrents with unknown/unscraped seeder counts may be considered.
  public var includeUnknownSeederCount: Bool

  /// Minimum share ratio.
  public var minRatio: Double {
    didSet {
      let sanitized = Self.sanitizeRatio(minRatio)
      if minRatio != sanitized {
        minRatio = sanitized
      }
    }
  }

  /// Optional normalized tracker host filter.
  public var trackerHostFilter: String? {
    didSet {
      let sanitized = Self.sanitizeTrackerHostFilter(trackerHostFilter)
      if trackerHostFilter != sanitized {
        trackerHostFilter = sanitized
      }
    }
  }

  enum CodingKeys: String, CodingKey {
    case minInactiveDays
    case minSizeBytes
    case minSeeders
    case includeUnknownSeederCount
    case minRatio
  }

  /// Default reclaim criteria preset.
  public static let `default` = ReclaimCriteria()

  /// Creates sanitized `ReclaimCriteria`.
  public init(
    minInactiveDays: Int = ReclaimCriteria.defaultMinInactiveDays,
    minSizeBytes: Int64 = ReclaimCriteria.defaultMinSizeBytes,
    minSeeders: Int = ReclaimCriteria.defaultMinSeeders,
    includeUnknownSeederCount: Bool = false,
    minRatio: Double = ReclaimCriteria.defaultMinRatio,
    trackerHostFilter: String? = nil
  ) {
    self.minInactiveDays = Self.sanitizeInactiveDays(minInactiveDays)
    self.minSizeBytes = Self.sanitizeSizeBytes(minSizeBytes)
    self.minSeeders = Self.sanitizeSeeders(minSeeders)
    self.includeUnknownSeederCount = includeUnknownSeederCount
    self.minRatio = Self.sanitizeRatio(minRatio)
    self.trackerHostFilter = Self.sanitizeTrackerHostFilter(trackerHostFilter)
  }

  /// Decodes `ReclaimCriteria` with defaults for missing keys.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let rawDays =
      try c.decodeIfPresent(Int.self, forKey: .minInactiveDays)
      ?? Self.defaultMinInactiveDays
    let rawSize =
      try c.decodeIfPresent(Int64.self, forKey: .minSizeBytes)
      ?? Self.defaultMinSizeBytes
    let rawSeeders =
      try c.decodeIfPresent(Int.self, forKey: .minSeeders)
      ?? Self.defaultMinSeeders
    let rawIncludeUnknown =
      try c.decodeIfPresent(Bool.self, forKey: .includeUnknownSeederCount)
      ?? false
    let rawRatio =
      try c.decodeIfPresent(Double.self, forKey: .minRatio)
      ?? Self.defaultMinRatio

    self.init(
      minInactiveDays: rawDays,
      minSizeBytes: rawSize,
      minSeeders: rawSeeders,
      includeUnknownSeederCount: rawIncludeUnknown,
      minRatio: rawRatio,
      trackerHostFilter: nil
    )
  }

  /// True when all non-tracker filter settings match defaults.
  public var isDefaultIgnoringTrackerFilter: Bool {
    minInactiveDays == Self.defaultMinInactiveDays
      && minSizeBytes == Self.defaultMinSizeBytes
      && minSeeders == Self.defaultMinSeeders
      && includeUnknownSeederCount == false
      && abs(minRatio - Self.defaultMinRatio) < 0.0001
  }

  private static func sanitizeInactiveDays(_ value: Int) -> Int {
    min(max(0, value), maxInactiveDays)
  }

  private static func sanitizeSizeBytes(_ value: Int64) -> Int64 {
    max(0, value)
  }

  private static func sanitizeSeeders(_ value: Int) -> Int {
    min(max(0, value), maxMinSeeders)
  }

  private static func sanitizeRatio(_ value: Double) -> Double {
    guard value.isFinite, value > 0 else { return 0.0 }
    return min(value, maxMinRatio)
  }

  private static func sanitizeTrackerHostFilter(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
    return normalized.isEmpty ? nil : normalized
  }
}

/// Candidate torrent eligible for disk space reclamation.
public struct ReclaimCandidate: Identifiable, Equatable, Hashable, Sendable {
  /// Canonical identifier matching `torrent.id`.
  public let id: TorrentID
  /// Underlying torrent model.
  public let torrent: Torrent
  /// Normalized primary tracker host, if available.
  public let displayTrackerHost: String?
  /// Completed payload size in bytes.
  public let reclaimableBytes: Int64
  /// Elapsed seconds since last activity, or `nil` if timestamps are unavailable.
  public let inactiveSeconds: Int64?
  /// Best tracker seeder count, or `nil` if unscraped.
  public let seederCount: Int?
  /// Normalized share ratio (`.infinity` when uploaded with zero downloaded).
  public let normalizedRatio: Double
  /// Evaluated Hit & Run status.
  public let hitAndRunEvaluation: HitAndRunEvaluation
  /// Composite reclaim priority score in `0...100`.
  public let score: Double
  /// Shared payload group representative identifier.
  public let payloadGroupID: TorrentID
  /// Number of other torrents sharing the same payload group.
  public let crossSeedSiblingCount: Int
  /// True when at least one sibling in the payload group is H&R protected.
  public let hasProtectedCrossSeedSibling: Bool
  /// Number of payload group siblings that are not eligible reclaim candidates.
  public let nonCandidateSiblingCount: Int

  /// Inactive duration expressed in days.
  public var inactiveDays: Double? {
    inactiveSeconds.map { Double(max(0, $0)) / 86_400.0 }
  }

  /// True when `normalizedRatio` is infinite.
  public var isInfiniteRatio: Bool {
    normalizedRatio.isInfinite
  }

  /// True when the torrent shares its payload with one or more cross-seed siblings.
  public var hasCrossSeedSiblings: Bool {
    crossSeedSiblingCount > 0
  }
}

/// Completed torrent excluded from disk reclamation due to Hit & Run protection.
public struct ReclaimLockedTorrent: Identifiable, Equatable, Hashable, Sendable {
  /// Canonical identifier matching `torrent.id`.
  public let id: TorrentID
  /// Underlying protected torrent.
  public let torrent: Torrent
  /// Normalized primary tracker host, if available.
  public let displayTrackerHost: String?
  /// Completed byte footprint locked by H&R rules.
  public let reclaimableBytes: Int64
  /// Evaluated Hit & Run status explaining the lock.
  public let hitAndRunEvaluation: HitAndRunEvaluation
}

/// Counts of torrents excluded from reclamation by stage.
public struct ReclaimExclusionSummary: Equatable, Hashable, Sendable {
  /// Total torrents evaluated.
  public let totalTorrentCount: Int
  /// Torrents excluded because they are incomplete, downloading, or verifying.
  public let downloadingOrVerifyingCount: Int
  /// Torrents locked out due to Hit & Run protection.
  public let hitAndRunProtectedCount: Int
  /// Torrents excluded by user criteria thresholds.
  public let filteredOutCount: Int

  /// Total number of non-candidate torrents across all exclusion reasons.
  public var totalExcludedCount: Int {
    downloadingOrVerifyingCount + hitAndRunProtectedCount + filteredOutCount
  }
}

/// Complete disk reclamation analysis report produced by `SeedingReclaimer`.
public struct ReclaimReport: Equatable, Hashable, Sendable {
  /// Filter criteria used to produce the report.
  public let criteria: ReclaimCriteria
  /// Ranked reclaimable candidates.
  public let candidates: [ReclaimCandidate]
  /// Torrents locked by Hit & Run rules.
  public let lockedHitAndRun: [ReclaimLockedTorrent]
  /// Exclusion count breakdown.
  public let exclusions: ReclaimExclusionSummary
  /// Sorted tracker hosts observed across evaluated torrents.
  public let availableTrackerHosts: [String]
  /// Deduplicated total reclaimable bytes across all `candidates`.
  public let totalReclaimableBytes: Int64
  /// Total bytes locked by Hit & Run protection.
  public let lockedHitAndRunBytes: Int64
  /// Per-payload-group member byte footprints keyed by group ID and torrent ID.
  public let payloadGroupFootprints: [TorrentID: [TorrentID: Int64]]

  /// Count of candidates that have cross-seed siblings.
  public var crossSeedCandidateCount: Int {
    candidates.filter(\.hasCrossSeedSiblings).count
  }

  /// Count of candidates with an H&R-protected cross-seed sibling.
  public var protectedCrossSeedSiblingCandidateCount: Int {
    candidates.filter(\.hasProtectedCrossSeedSibling).count
  }

  /// Returns `candidates` sorted by `option` and direction.
  public func sortedCandidates(
    by option: ReclaimSortOption,
    ascending: Bool
  ) -> [ReclaimCandidate] {
    candidates.sorted { lhs, rhs in
      let comparison = SeedingReclaimer.compare(lhs, rhs, by: option)
      if comparison == .orderedSame {
        return SeedingReclaimer.candidateTieBreakOrder(lhs, rhs)
      }
      return ascending
        ? (comparison == .orderedAscending)
        : (comparison == .orderedDescending)
    }
  }

  /// Computes deduplicated bytes freed by deleting `selectedIDs`.
  public func selectedReclaimableBytes(for selectedIDs: Set<TorrentID>) -> Int64 {
    SeedingReclaimer.deduplicatedReclaimableBytes(
      for: selectedIDs,
      groupFootprints: payloadGroupFootprints
    )
  }

  /// Estimates free disk space after deleting `selectedIDs`.
  public func projectedFreeSpaceBytes(
    currentFreeBytes: Int64?,
    selectedIDs: Set<TorrentID>
  ) -> Int64? {
    guard let currentFreeBytes, currentFreeBytes >= 0 else { return nil }
    let reclaimable = selectedReclaimableBytes(for: selectedIDs)
    return SeedingAnalyticsBuilder.saturatingAdd(currentFreeBytes, reclaimable)
  }
}

/// Evaluates seeding torrents to recommend safe disk-space reclamation candidates.
public enum SeedingReclaimer {
  private static let ratioComparisonEpsilon = 0.0001
  private static let secondsPerDay = 86_400.0
  private static let baselineSizeBytes = 104_857_600.0  // 100 MiB

  /// Evaluates `torrents` against `hitAndRunPolicy` and `criteria`, returning a `ReclaimReport`.
  public static func evaluate(
    torrents: [Torrent],
    hitAndRunPolicy: HitAndRunPolicy,
    criteria: ReclaimCriteria = ReclaimCriteria(),
    now: Date = Date(),
    hitAndRunEvaluationsByID: [TorrentID: HitAndRunEvaluation]? = nil,
    precomputedPayloadGroups: [TorrentID: TorrentID]? = nil,
    trackerProfiles: [TrackerProfile] = []
  ) -> ReclaimReport {
    evaluate(
      torrents: torrents,
      hitAndRunPolicy: hitAndRunPolicy,
      criteria: criteria,
      now: now,
      hitAndRunEvaluationsByID: hitAndRunEvaluationsByID,
      precomputedPayloadGroups: precomputedPayloadGroups,
      trackerProfiles: trackerProfiles,
      checkCancellation: {}
    )
  }

  /// Cancellable variant of `evaluate(...)`.
  public static func evaluate(
    torrents: [Torrent],
    hitAndRunPolicy: HitAndRunPolicy,
    criteria: ReclaimCriteria = ReclaimCriteria(),
    now: Date = Date(),
    hitAndRunEvaluationsByID: [TorrentID: HitAndRunEvaluation]? = nil,
    precomputedPayloadGroups: [TorrentID: TorrentID]? = nil,
    trackerProfiles: [TrackerProfile] = [],
    checkCancellation: () throws -> Void
  ) rethrows -> ReclaimReport {
    try checkCancellation()
    struct DraftCandidate {
      let torrent: Torrent
      let displayTrackerHost: String?
      let reclaimableBytes: Int64
      let inactiveSeconds: Int64?
      let seederCount: Int?
      let normalizedRatio: Double
      let hitAndRunEvaluation: HitAndRunEvaluation
      let score: Double
      let payloadGroupID: TorrentID
    }

    let groupsByTorrentID: [TorrentID: TorrentID]
    if let precomputedPayloadGroups {
      groupsByTorrentID = precomputedPayloadGroups
    } else {
      groupsByTorrentID = try PayloadCollisionDetector.payloadGroups(
        for: torrents,
        checkCancellation: checkCancellation
      )
    }
    var groupFootprints: [TorrentID: [TorrentID: Int64]] = [:]
    var groupMemberCount: [TorrentID: Int] = [:]
    var candidateCountByGroup: [TorrentID: Int] = [:]
    var protectedGroupIDs = Set<TorrentID>()

    var draftCandidates: [DraftCandidate] = []
    var lockedHitAndRun: [ReclaimLockedTorrent] = []
    var downloadingOrVerifyingCount = 0
    var hitAndRunProtectedCount = 0
    var filteredOutCount = 0
    var trackerHostsSet = Set<String>()

    for torrent in torrents {
      try checkCancellation()
      let groupID = groupsByTorrentID[torrent.id] ?? torrent.id
      let reclaimableBytes = max(0, torrent.completedBytes)
      groupFootprints[groupID, default: [:]][torrent.id] = reclaimableBytes
      groupMemberCount[groupID, default: 0] += 1

      let displayHost = sanitizedTrackerHost(for: torrent)
      if let displayHost {
        trackerHostsSet.insert(displayHost)
      }

      // Fail-closed H&R protection: evaluate before skipping incomplete/verifying torrents
      // so cross-seed siblings still record `protectedGroupIDs` without double counting.
      let hnrEvaluation: HitAndRunEvaluation
      if let cached = hitAndRunEvaluationsByID?[torrent.id],
        cached.secondsSeeding == max(0, torrent.secondsSeeding),
        cached.currentRatio.bitPattern == torrent.uploadRatio.bitPattern
      {
        hnrEvaluation = cached
      } else {
        hnrEvaluation = hitAndRunPolicy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      }
      let isHitAndRunLocked =
        hnrEvaluation.requiresRemovalWarning
        || hnrEvaluation.status == .protected
        || hnrEvaluation.status == .pendingCompletion

      let isIncompleteOrVerifying =
        !torrent.isCompleted
        || torrent.status.isDownloadingGroup
        || torrent.hasAllFilesUnwanted
        || reclaimableBytes == 0
      if isIncompleteOrVerifying {
        downloadingOrVerifyingCount += 1
        if isHitAndRunLocked {
          protectedGroupIDs.insert(groupID)
        }
        continue
      }

      if isHitAndRunLocked {
        hitAndRunProtectedCount += 1
        protectedGroupIDs.insert(groupID)
        lockedHitAndRun.append(
          ReclaimLockedTorrent(
            id: torrent.id,
            torrent: torrent,
            displayTrackerHost: displayHost,
            reclaimableBytes: reclaimableBytes,
            hitAndRunEvaluation: hnrEvaluation
          )
        )
        continue
      }

      if let hostFilter = criteria.trackerHostFilter {
        guard displayHost?.caseInsensitiveCompare(hostFilter) == .orderedSame else {
          filteredOutCount += 1
          continue
        }
      }

      guard reclaimableBytes >= criteria.minSizeBytes else {
        filteredOutCount += 1
        continue
      }

      let inactiveSecs = inactivitySeconds(for: torrent, now: now)
      if criteria.minInactiveDays > 0 {
        guard let inactiveSecs else {
          // Fail-closed when timestamps are missing/zero so 1970 epoch is never treated as old.
          filteredOutCount += 1
          continue
        }
        let requiredSeconds = Double(criteria.minInactiveDays) * secondsPerDay
        guard Double(inactiveSecs) >= requiredSeconds else {
          filteredOutCount += 1
          continue
        }
      }

      let seederCount = bestTrackerSeederCount(for: torrent)
      if criteria.minSeeders > 0 {
        if let seederCount {
          guard seederCount >= criteria.minSeeders else {
            filteredOutCount += 1
            continue
          }
        } else if !criteria.includeUnknownSeederCount {
          // Fail-closed orphan protection: unscraped/unknown seeders are excluded by default.
          filteredOutCount += 1
          continue
        }
      }

      let ratio = normalizedRatio(for: torrent)
      if criteria.minRatio > 0 {
        if !ratio.isInfinite {
          guard ratio + ratioComparisonEpsilon >= criteria.minRatio else {
            filteredOutCount += 1
            continue
          }
        }
      }

      let score = computeScore(
        reclaimableBytes: reclaimableBytes,
        inactiveSeconds: inactiveSecs,
        seederCount: seederCount,
        normalizedRatio: ratio
      )

      candidateCountByGroup[groupID, default: 0] += 1
      draftCandidates.append(
        DraftCandidate(
          torrent: torrent,
          displayTrackerHost: displayHost,
          reclaimableBytes: reclaimableBytes,
          inactiveSeconds: inactiveSecs,
          seederCount: seederCount,
          normalizedRatio: ratio,
          hitAndRunEvaluation: hnrEvaluation,
          score: score,
          payloadGroupID: groupID
        )
      )
    }

    var candidates = draftCandidates.map { draft in
      let totalInGroup = groupMemberCount[draft.payloadGroupID] ?? 1
      let candidatesInGroup = candidateCountByGroup[draft.payloadGroupID] ?? 1
      return ReclaimCandidate(
        id: draft.torrent.id,
        torrent: draft.torrent,
        displayTrackerHost: draft.displayTrackerHost,
        reclaimableBytes: draft.reclaimableBytes,
        inactiveSeconds: draft.inactiveSeconds,
        seederCount: draft.seederCount,
        normalizedRatio: draft.normalizedRatio,
        hitAndRunEvaluation: draft.hitAndRunEvaluation,
        score: draft.score,
        payloadGroupID: draft.payloadGroupID,
        crossSeedSiblingCount: max(0, totalInGroup - 1),
        hasProtectedCrossSeedSibling: protectedGroupIDs.contains(draft.payloadGroupID),
        nonCandidateSiblingCount: max(0, totalInGroup - candidatesInGroup)
      )
    }

    candidates.sort { lhs, rhs in
      if lhs.score != rhs.score {
        return lhs.score > rhs.score
      }
      return candidateTieBreakOrder(lhs, rhs)
    }

    lockedHitAndRun.sort { lhs, rhs in
      if lhs.reclaimableBytes != rhs.reclaimableBytes {
        return lhs.reclaimableBytes > rhs.reclaimableBytes
      }
      let nameOrder = lhs.torrent.name.localizedCaseInsensitiveCompare(rhs.torrent.name)
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id < rhs.id
    }

    let totalReclaimable = deduplicatedReclaimableBytes(
      for: Set(candidates.map(\.id)),
      groupFootprints: groupFootprints
    )
    let lockedBytes = lockedHitAndRun.reduce(Int64(0)) { total, locked in
      SeedingAnalyticsBuilder.saturatingAdd(total, locked.reclaimableBytes)
    }
    let availableHosts = trackerHostsSet.sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

    return ReclaimReport(
      criteria: criteria,
      candidates: candidates,
      lockedHitAndRun: lockedHitAndRun,
      exclusions: ReclaimExclusionSummary(
        totalTorrentCount: torrents.count,
        downloadingOrVerifyingCount: downloadingOrVerifyingCount,
        hitAndRunProtectedCount: hitAndRunProtectedCount,
        filteredOutCount: filteredOutCount
      ),
      availableTrackerHosts: availableHosts,
      totalReclaimableBytes: totalReclaimable,
      lockedHitAndRunBytes: lockedBytes,
      payloadGroupFootprints: groupFootprints
    )
  }

  /// Returns `true` when two snapshots of the same torrent share identical payload-grouping inputs.
  public static func payloadGroupingFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    guard lhs.id == rhs.id,
      lhs.hashString == rhs.hashString,
      lhs.downloadDir == rhs.downloadDir,
      lhs.name == rhs.name,
      lhs.files.count == rhs.files.count
    else {
      return false
    }
    for index in lhs.files.indices where lhs.files[index].name != rhs.files[index].name {
      return false
    }
    return true
  }

  /// Returns `true` when two snapshots of the same torrent yield identical reclaim inputs.
  public static func reclaimRelevantFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    guard payloadGroupingFieldsMatch(lhs, rhs),
      lhs.completedBytes == rhs.completedBytes,
      lhs.isCompleted == rhs.isCompleted,
      lhs.status == rhs.status,
      lhs.hasAllFilesUnwanted == rhs.hasAllFilesUnwanted,
      lhs.isActive == rhs.isActive,
      lhs.activityDate.bitPattern == rhs.activityDate.bitPattern,
      lhs.doneDate.bitPattern == rhs.doneDate.bitPattern,
      lhs.addedDate.bitPattern == rhs.addedDate.bitPattern,
      lhs.uploadRatio.bitPattern == rhs.uploadRatio.bitPattern,
      lhs.secondsSeeding == rhs.secondsSeeding,
      lhs.isPrivate == rhs.isPrivate,
      lhs.isPrivateUnknown == rhs.isPrivateUnknown,
      lhs.trackerStats.count == rhs.trackerStats.count
    else {
      return false
    }
    for index in lhs.trackerStats.indices {
      let left = lhs.trackerStats[index]
      let right = rhs.trackerStats[index]
      if left.tier != right.tier
        || left.seederCount != right.seederCount
        || left.announce != right.announce
        || left.host != right.host
      {
        return false
      }
    }
    return true
  }

  /// Computes deduplicated bytes actually freed when removing `selectedIDs` from payload groups.
  public static func deduplicatedReclaimableBytes(
    for selectedIDs: Set<TorrentID>,
    groupFootprints: [TorrentID: [TorrentID: Int64]]
  ) -> Int64 {
    guard !selectedIDs.isEmpty else { return 0 }
    var total: Int64 = 0
    for members in groupFootprints.values {
      var selectedMax: Int64 = 0
      var remainingMax: Int64 = 0
      for (torrentID, bytes) in members {
        if selectedIDs.contains(torrentID) {
          selectedMax = max(selectedMax, bytes)
        } else {
          remainingMax = max(remainingMax, bytes)
        }
      }
      let contribution = max(0, selectedMax - remainingMax)
      if contribution > 0 {
        total = SeedingAnalyticsBuilder.saturatingAdd(total, contribution)
      }
    }
    return total
  }

  /// Estimates deduplicated bytes freed by deleting `targets` given all active torrents.
  public static func estimatedReclaimableBytes(
    for targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> Int64 {
    estimatedReclaimableBytes(
      for: targets,
      allTorrents: allTorrents,
      filesByTorrentID: filesByTorrentID,
      checkCancellation: {}
    )
  }

  /// Estimates deduplicated bytes freed while stopping if `checkCancellation` throws.
  public static func estimatedReclaimableBytes(
    for targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:],
    checkCancellation: () throws -> Void
  ) rethrows -> Int64 {
    try checkCancellation()
    guard !targets.isEmpty else { return 0 }
    let universe = allTorrents.isEmpty ? targets : allTorrents
    let groupsByTorrentID = try PayloadCollisionDetector.payloadGroups(
      for: universe,
      filesByTorrentID: filesByTorrentID,
      checkCancellation: checkCancellation
    )
    try checkCancellation()
    var groupFootprints: [TorrentID: [TorrentID: Int64]] = [:]
    for torrent in universe {
      let groupID = groupsByTorrentID[torrent.id] ?? torrent.id
      groupFootprints[groupID, default: [:]][torrent.id] = max(0, torrent.completedBytes)
    }
    for target in targets {
      let groupID = groupsByTorrentID[target.id] ?? target.id
      if groupFootprints[groupID]?[target.id] == nil {
        groupFootprints[groupID, default: [:]][target.id] = max(0, target.completedBytes)
      }
    }
    return deduplicatedReclaimableBytes(
      for: Set(targets.map(\.id)),
      groupFootprints: groupFootprints
    )
  }

  /// Returns the highest reported seeder count across all trackers on `torrent`.
  public static func bestTrackerSeederCount(for torrent: Torrent) -> Int? {
    var best: Int?
    for stat in torrent.trackerStats where stat.seederCount >= 0 {
      if let currentBest = best {
        best = max(currentBest, stat.seederCount)
      } else {
        best = stat.seederCount
      }
    }
    return best
  }

  /// Computes elapsed seconds since last activity, completion, or addition.
  public static func inactivitySeconds(for torrent: Torrent, now: Date = Date()) -> Int64? {
    if torrent.isActive {
      return 0
    }
    let referenceTimestamp: TimeInterval?
    if torrent.activityDate.isFinite && torrent.activityDate > 0 {
      referenceTimestamp = torrent.activityDate
    } else if torrent.doneDate.isFinite && torrent.doneDate > 0 {
      referenceTimestamp = torrent.doneDate
    } else if torrent.addedDate.isFinite && torrent.addedDate > 0 {
      referenceTimestamp = torrent.addedDate
    } else {
      referenceTimestamp = nil
    }
    guard let referenceTimestamp else { return nil }

    let nowTimestamp = now.timeIntervalSince1970
    guard nowTimestamp.isFinite else { return nil }
    let rawElapsed = max(0, nowTimestamp - referenceTimestamp)
    guard rawElapsed.isFinite else { return nil }

    let maxConvertible = Double(Int64.max).nextDown
    return rawElapsed >= maxConvertible ? Int64.max : Int64(rawElapsed)
  }

  /// Normalizes `torrent.uploadRatio` (`-2` or infinite maps to `.infinity`).
  public static func normalizedRatio(for torrent: Torrent) -> Double {
    if torrent.uploadRatio == -2 || torrent.uploadRatio.isInfinite {
      return .infinity
    }
    if torrent.uploadRatio < 0 || torrent.uploadRatio.isNaN {
      return 0.0
    }
    return torrent.uploadRatio
  }

  /// Computes a composite 0–100 reclaim score from size, age, seeders, and ratio.
  public static func computeScore(
    reclaimableBytes: Int64,
    inactiveSeconds: Int64?,
    seederCount: Int?,
    normalizedRatio: Double
  ) -> Double {
    let clampedBytes = max(0, reclaimableBytes)
    let sizeRatio = max(1.0, Double(clampedBytes) / baselineSizeBytes)
    let sizeFactor = min(1.0, max(0.0, log10(sizeRatio) / log10(1024.0)))

    let inactivityFactor: Double
    if let inactiveSeconds {
      let days = Double(max(0, inactiveSeconds)) / secondsPerDay
      inactivityFactor = min(1.0, max(0.0, days / 90.0))
    } else {
      inactivityFactor = 0.0
    }

    let seederFactor: Double
    if let seederCount {
      let clampedSeeders = max(1, seederCount)
      seederFactor = min(1.0, max(0.0, log10(Double(clampedSeeders)) / log10(50.0)))
    } else {
      seederFactor = 0.0
    }

    let ratioFactor: Double
    if normalizedRatio.isInfinite {
      ratioFactor = 1.0
    } else if normalizedRatio.isNaN || normalizedRatio <= 0 {
      ratioFactor = 0.0
    } else {
      ratioFactor = min(1.0, max(0.0, normalizedRatio / 5.0))
    }

    let raw =
      (0.40 * sizeFactor + 0.30 * inactivityFactor + 0.20 * seederFactor + 0.10 * ratioFactor)
      * 100.0
    guard raw.isFinite else { return 0.0 }
    return min(max(raw, 0.0), 100.0)
  }

  /// Infers the primary storage directory path from session config, completed torrents, or presets.
  public static func primaryStoragePath(
    sessionDownloadDir: String?,
    torrents: [Torrent],
    presets: [String]
  ) -> String? {
    if let sessionDir = sessionDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines),
      !sessionDir.isEmpty
    {
      return sessionDir
    }

    var countsByDir: [String: Int] = [:]
    for torrent in torrents where torrent.isCompleted {
      let normalized = normalizedDirectoryKey(torrent.downloadDir)
      if !normalized.isEmpty {
        countsByDir[normalized, default: 0] += 1
      }
    }
    if let bestDir = countsByDir.max(by: { lhs, rhs in
      if lhs.value != rhs.value {
        return lhs.value < rhs.value
      }
      return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedDescending
    })?.key {
      return bestDir
    }

    for preset in presets {
      let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
    }
    return nil
  }

  /// Compares two reclaim candidates according to `option`.
  public static func compare(
    _ lhs: ReclaimCandidate,
    _ rhs: ReclaimCandidate,
    by option: ReclaimSortOption
  ) -> ComparisonResult {
    switch option {
    case .score:
      return compareDoubles(lhs.score, rhs.score)
    case .size:
      return compareInt64(lhs.reclaimableBytes, rhs.reclaimableBytes)
    case .inactivity:
      return compareOptionalInt64(lhs.inactiveSeconds, rhs.inactiveSeconds)
    case .seeders:
      return compareOptionalInt(lhs.seederCount, rhs.seederCount)
    case .ratio:
      return compareRatios(lhs.normalizedRatio, rhs.normalizedRatio)
    }
  }

  /// Deterministic tie-breaker ordering reclaim candidates by size, inactivity, name, and ID.
  public static func candidateTieBreakOrder(
    _ lhs: ReclaimCandidate,
    _ rhs: ReclaimCandidate
  ) -> Bool {
    if lhs.reclaimableBytes != rhs.reclaimableBytes {
      return lhs.reclaimableBytes > rhs.reclaimableBytes
    }
    let lhsInactive = lhs.inactiveSeconds ?? -1
    let rhsInactive = rhs.inactiveSeconds ?? -1
    if lhsInactive != rhsInactive {
      return lhsInactive > rhsInactive
    }
    let nameOrder = lhs.torrent.name.localizedCaseInsensitiveCompare(rhs.torrent.name)
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    return lhs.id < rhs.id
  }

  private static func sanitizedTrackerHost(for torrent: Torrent) -> String? {
    guard let raw = torrent.primaryTrackerHost else { return nil }
    let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
    return normalized.isEmpty ? nil : normalized
  }

  private static func compareInt64(_ lhs: Int64, _ rhs: Int64) -> ComparisonResult {
    if lhs == rhs { return .orderedSame }
    return lhs < rhs ? .orderedAscending : .orderedDescending
  }

  private static func compareOptionalInt64(_ lhs: Int64?, _ rhs: Int64?) -> ComparisonResult {
    switch (lhs, rhs) {
    case (.none, .none): return .orderedSame
    case (.none, .some): return .orderedAscending
    case (.some, .none): return .orderedDescending
    case (.some(let l), .some(let r)): return compareInt64(l, r)
    }
  }

  private static func compareOptionalInt(_ lhs: Int?, _ rhs: Int?) -> ComparisonResult {
    switch (lhs, rhs) {
    case (.none, .none): return .orderedSame
    case (.none, .some): return .orderedAscending
    case (.some, .none): return .orderedDescending
    case (.some(let l), .some(let r)):
      if l == r { return .orderedSame }
      return l < r ? .orderedAscending : .orderedDescending
    }
  }

  private static func compareDoubles(_ lhs: Double, _ rhs: Double) -> ComparisonResult {
    if lhs == rhs { return .orderedSame }
    return lhs < rhs ? .orderedAscending : .orderedDescending
  }

  private static func compareRatios(_ lhs: Double, _ rhs: Double) -> ComparisonResult {
    if lhs.isInfinite && rhs.isInfinite { return .orderedSame }
    if lhs.isInfinite { return .orderedDescending }
    if rhs.isInfinite { return .orderedAscending }
    return compareDoubles(lhs, rhs)
  }

  private static func normalizedDirectoryKey(_ rawDir: String) -> String {
    let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if trimmed.hasPrefix("/"),
      let normalized = LocalFilePathResolver.normalizePOSIXPath(trimmed, expandTilde: false)
    {
      return normalized
    }
    var result = trimmed
    while result.count > 1 && result.hasSuffix("/") {
      result.removeLast()
    }
    return result
  }
}
