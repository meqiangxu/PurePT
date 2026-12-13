import Foundation

enum ReclaimInactivityPreset: Int, CaseIterable, Identifiable, Hashable, Sendable {
  case any = 0
  case days14 = 14
  case days30 = 30
  case days60 = 60
  case days90 = 90

  var id: Int { rawValue }
  var days: Int { rawValue }

  var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("%lldd", rawValue)
  }
}

enum ReclaimMinSizePreset: Int64, CaseIterable, Identifiable, Hashable, Sendable {
  case any = 0
  case gib1 = 1_073_741_824
  case gib5 = 5_368_709_120
  case gib20 = 21_474_836_480
  case gib50 = 53_687_091_200
  case gib100 = 107_374_182_400

  var id: Int64 { rawValue }
  var bytes: Int64 { rawValue }

  var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return Formatters.bytes(rawValue)
  }
}

enum ReclaimMinSeedersPreset: Int, CaseIterable, Identifiable, Hashable, Sendable {
  case any = 0
  case three = 3
  case five = 5
  case ten = 10
  case twenty = 20

  var id: Int { rawValue }
  var count: Int { rawValue }

  var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("≥ %lld", rawValue)
  }
}

enum ReclaimMinRatioPreset: Double, CaseIterable, Identifiable, Hashable, Sendable {
  case any = 0.0
  case one = 1.0
  case two = 2.0
  case three = 3.0
  case five = 5.0

  var id: Double { rawValue }
  var ratio: Double { rawValue }

  var localizedTitle: String {
    if rawValue == 0 {
      return L10n.string("Any")
    }
    return L10n.format("≥ %@", String(format: "%.1f", rawValue))
  }
}

enum ReclaimSortOption: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case score
  case size
  case inactivity
  case seeders
  case ratio

  var id: String { rawValue }

  var localizedTitle: String {
    switch self {
    case .score: return L10n.string("Reclaim Score")
    case .size: return L10n.string("Size")
    case .inactivity: return L10n.string("Inactive Age")
    case .seeders: return L10n.string("Seeders")
    case .ratio: return L10n.string("Ratio")
    }
  }

  var defaultAscending: Bool {
    false
  }
}

struct ReclaimCriteria: Codable, Equatable, Hashable, Sendable {
  static let defaultMinInactiveDays = 30
  static let defaultMinSizeBytes: Int64 = 5 * 1_073_741_824
  static let defaultMinSeeders = 5
  static let defaultMinRatio = 1.0
  static let maxInactiveDays = 36_500
  static let maxMinSeeders = 1_000_000
  static let maxMinRatio = 10_000.0

  var minInactiveDays: Int {
    didSet {
      let sanitized = Self.sanitizeInactiveDays(minInactiveDays)
      if minInactiveDays != sanitized {
        minInactiveDays = sanitized
      }
    }
  }

  var minSizeBytes: Int64 {
    didSet {
      let sanitized = Self.sanitizeSizeBytes(minSizeBytes)
      if minSizeBytes != sanitized {
        minSizeBytes = sanitized
      }
    }
  }

  var minSeeders: Int {
    didSet {
      let sanitized = Self.sanitizeSeeders(minSeeders)
      if minSeeders != sanitized {
        minSeeders = sanitized
      }
    }
  }

  var includeUnknownSeederCount: Bool

  var minRatio: Double {
    didSet {
      let sanitized = Self.sanitizeRatio(minRatio)
      if minRatio != sanitized {
        minRatio = sanitized
      }
    }
  }

  var trackerHostFilter: String? {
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

  static let `default` = ReclaimCriteria()

  init(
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

  init(from decoder: Decoder) throws {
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

  var isDefaultIgnoringTrackerFilter: Bool {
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

struct ReclaimCandidate: Identifiable, Equatable, Hashable, Sendable {
  let id: Int
  let torrent: Torrent
  let displayTrackerHost: String?
  let reclaimableBytes: Int64
  let inactiveSeconds: Int64?
  let seederCount: Int?
  let normalizedRatio: Double
  let hitAndRunEvaluation: HitAndRunEvaluation
  let score: Double
  let payloadGroupID: Int
  let crossSeedSiblingCount: Int
  let hasProtectedCrossSeedSibling: Bool
  let nonCandidateSiblingCount: Int

  var inactiveDays: Double? {
    inactiveSeconds.map { Double(max(0, $0)) / 86_400.0 }
  }

  var isInfiniteRatio: Bool {
    normalizedRatio.isInfinite
  }

  var hasCrossSeedSiblings: Bool {
    crossSeedSiblingCount > 0
  }
}

struct ReclaimLockedTorrent: Identifiable, Equatable, Hashable, Sendable {
  let id: Int
  let torrent: Torrent
  let displayTrackerHost: String?
  let reclaimableBytes: Int64
  let hitAndRunEvaluation: HitAndRunEvaluation
}

struct ReclaimExclusionSummary: Equatable, Hashable, Sendable {
  let totalTorrentCount: Int
  let downloadingOrVerifyingCount: Int
  let hitAndRunProtectedCount: Int
  let filteredOutCount: Int

  var totalExcludedCount: Int {
    downloadingOrVerifyingCount + hitAndRunProtectedCount + filteredOutCount
  }
}

struct ReclaimReport: Equatable, Hashable, Sendable {
  let criteria: ReclaimCriteria
  let candidates: [ReclaimCandidate]
  let lockedHitAndRun: [ReclaimLockedTorrent]
  let exclusions: ReclaimExclusionSummary
  let availableTrackerHosts: [String]
  let totalReclaimableBytes: Int64
  let lockedHitAndRunBytes: Int64
  let payloadGroupFootprints: [Int: [Int: Int64]]

  var crossSeedCandidateCount: Int {
    candidates.filter(\.hasCrossSeedSiblings).count
  }

  var protectedCrossSeedSiblingCandidateCount: Int {
    candidates.filter(\.hasProtectedCrossSeedSibling).count
  }

  func sortedCandidates(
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

  func selectedReclaimableBytes(for selectedIDs: Set<Int>) -> Int64 {
    SeedingReclaimer.deduplicatedReclaimableBytes(
      for: selectedIDs,
      groupFootprints: payloadGroupFootprints
    )
  }

  func projectedFreeSpaceBytes(
    currentFreeBytes: Int64?,
    selectedIDs: Set<Int>
  ) -> Int64? {
    guard let currentFreeBytes, currentFreeBytes >= 0 else { return nil }
    let reclaimable = selectedReclaimableBytes(for: selectedIDs)
    return SeedingAnalyticsBuilder.saturatingAdd(currentFreeBytes, reclaimable)
  }
}

enum SeedingReclaimer {
  private static let ratioComparisonEpsilon = 0.0001
  private static let secondsPerDay = 86_400.0
  private static let baselineSizeBytes = 104_857_600.0  // 100 MiB

  static func evaluate(
    torrents: [Torrent],
    hitAndRunPolicy: HitAndRunPolicy,
    criteria: ReclaimCriteria = ReclaimCriteria(),
    now: Date = Date(),
    hitAndRunEvaluationsByID: [Int: HitAndRunEvaluation]? = nil
  ) -> ReclaimReport {
    struct DraftCandidate {
      let torrent: Torrent
      let displayTrackerHost: String?
      let reclaimableBytes: Int64
      let inactiveSeconds: Int64?
      let seederCount: Int?
      let normalizedRatio: Double
      let hitAndRunEvaluation: HitAndRunEvaluation
      let score: Double
      let payloadGroupID: Int
    }

    let groupsByTorrentID = PayloadCollisionDetector.payloadGroups(for: torrents)
    var groupFootprints: [Int: [Int: Int64]] = [:]
    var groupMemberCount: [Int: Int] = [:]
    var candidateCountByGroup: [Int: Int] = [:]
    var protectedGroupIDs = Set<Int>()

    var draftCandidates: [DraftCandidate] = []
    var lockedHitAndRun: [ReclaimLockedTorrent] = []
    var downloadingOrVerifyingCount = 0
    var hitAndRunProtectedCount = 0
    var filteredOutCount = 0
    var trackerHostsSet = Set<String>()

    for torrent in torrents {
      let groupID = groupsByTorrentID[torrent.id] ?? torrent.id
      let reclaimableBytes = max(0, torrent.completedBytes)
      groupFootprints[groupID, default: [:]][torrent.id] = reclaimableBytes
      groupMemberCount[groupID, default: 0] += 1

      let displayHost = sanitizedTrackerHost(for: torrent)
      if let displayHost {
        trackerHostsSet.insert(displayHost)
      }

      let isIncompleteOrVerifying =
        !torrent.isCompleted
        || torrent.status.isDownloadingGroup
        || torrent.hasAllFilesUnwanted
        || reclaimableBytes == 0
      if isIncompleteOrVerifying {
        downloadingOrVerifyingCount += 1
        continue
      }

      // Fail-closed H&R protection: any protected or pendingCompletion torrent is locked out.
      let hnrEvaluation: HitAndRunEvaluation
      if let cached = hitAndRunEvaluationsByID?[torrent.id],
        cached.secondsSeeding == max(0, torrent.secondsSeeding),
        cached.currentRatio.bitPattern == torrent.uploadRatio.bitPattern
      {
        hnrEvaluation = cached
      } else {
        hnrEvaluation = hitAndRunPolicy.evaluate(for: torrent)
      }
      if hnrEvaluation.requiresRemovalWarning
        || hnrEvaluation.status == .protected
        || hnrEvaluation.status == .pendingCompletion
      {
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

  static func deduplicatedReclaimableBytes(
    for selectedIDs: Set<Int>,
    groupFootprints: [Int: [Int: Int64]]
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

  static func estimatedReclaimableBytes(
    for targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [Int: [TorrentFile]] = [:]
  ) -> Int64 {
    guard !targets.isEmpty else { return 0 }
    let universe = allTorrents.isEmpty ? targets : allTorrents
    let groupsByTorrentID = PayloadCollisionDetector.payloadGroups(
      for: universe,
      filesByTorrentID: filesByTorrentID
    )
    var groupFootprints: [Int: [Int: Int64]] = [:]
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

  static func bestTrackerSeederCount(for torrent: Torrent) -> Int? {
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

  static func inactivitySeconds(for torrent: Torrent, now: Date = Date()) -> Int64? {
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

  static func normalizedRatio(for torrent: Torrent) -> Double {
    if torrent.uploadRatio == -2 || torrent.uploadRatio.isInfinite {
      return .infinity
    }
    if torrent.uploadRatio < 0 || torrent.uploadRatio.isNaN {
      return 0.0
    }
    return torrent.uploadRatio
  }

  static func computeScore(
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

  static func primaryStoragePath(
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

  static func compare(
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

  static func candidateTieBreakOrder(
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
