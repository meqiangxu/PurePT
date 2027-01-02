import Foundation

/// Calendar bucket grouping forecasted local Hit & Run milestones.
public enum HitAndRunForecastBucket: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Target is projected to be reached before local midnight tonight.
  case today
  /// Target is projected to be reached during the next local calendar day.
  case tomorrow
  /// Target is projected to be reached within the remaining seven-day window.
  case nextSevenDays
  /// Target date cannot be deterministically projected inside the window.
  case unknown

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display title for this forecast bucket.
  public var localizedTitle: String {
    switch self {
    case .today: return L10n.string("Today")
    case .tomorrow: return L10n.string("Tomorrow")
    case .nextSevenDays: return L10n.string("Next 7 Days")
    case .unknown: return L10n.string("Unknown")
    }
  }

  /// SF Symbol name representing this forecast bucket.
  public var symbolName: String {
    switch self {
    case .today: return "sun.max"
    case .tomorrow: return "sunrise"
    case .nextSevenDays: return "calendar"
    case .unknown: return "questionmark.circle"
    }
  }
}

/// Explicit reason a Hit & Run forecast item is uncertain or unprojectable.
public enum HitAndRunForecastUncertaintyReason: String, Equatable, Hashable, Sendable {
  /// Global Hit & Run protection is disabled or no active target applies.
  case disabledProtection
  /// Torrent download has not completed yet.
  case incompleteDownload
  /// Torrent is currently paused and not accumulating seed time.
  case paused
  /// Torrent is queued to seed and not actively seeding.
  case queuedToSeed
  /// Torrent is verifying local data and not actively seeding.
  case verifying
  /// Telemetry snapshot is missing, expired, or clock-skewed.
  case staleTelemetry
  /// Rule specifies only a ratio target with no duration target.
  case ratioOnlyTarget
  /// Rule requires both duration and ratio while ratio remains unmet.
  case unmetRequiredRatio
  /// Projected duration target falls beyond the seven-day forecast window.
  case beyondHorizon
  /// Server snapshot lacks torrent-level Hit & Run telemetry.
  case unavailableSnapshot

  /// Localized short label describing this uncertainty reason.
  public var localizedTitle: String {
    switch self {
    case .disabledProtection: return L10n.string("Protection disabled")
    case .incompleteDownload: return L10n.string("Incomplete download")
    case .paused: return L10n.string("Paused")
    case .queuedToSeed: return L10n.string("Queued to seed")
    case .verifying: return L10n.string("Verifying")
    case .staleTelemetry: return L10n.string("Stale telemetry")
    case .ratioOnlyTarget: return L10n.string("Ratio-only target")
    case .unmetRequiredRatio: return L10n.string("Required ratio unmet")
    case .beyondHorizon: return L10n.string("Beyond 7 days")
    case .unavailableSnapshot: return L10n.string("Snapshot unavailable")
    }
  }
}

/// Single torrent input paired with server context for forecast planning.
public struct HitAndRunForecastTaskInput: Sendable {
  /// Torrent snapshot evaluated against the local Hit & Run policy.
  public let torrent: Torrent
  /// Identifier of the server profile owning this torrent.
  public let serverID: UUID
  /// Display name of the server profile owning this torrent.
  public let serverName: String
  /// Timestamp when this torrent snapshot was last observed from the daemon.
  public let observedAt: Date?
  /// Indicates the caller already knows this server telemetry is stale.
  public let isTelemetryStale: Bool
  /// Indicates the server snapshot lacks required torrent-level H&R evidence.
  public let hasUnavailableSnapshot: Bool
  /// Optional verified reclaimable byte estimate separate from logical size.
  public let reclaimableBytes: Int64?

  /// Creates a forecast input entry for one torrent.
  public init(
    torrent: Torrent,
    serverID: UUID,
    serverName: String,
    observedAt: Date?,
    isTelemetryStale: Bool = false,
    hasUnavailableSnapshot: Bool = false,
    reclaimableBytes: Int64? = nil
  ) {
    self.torrent = torrent
    self.serverID = serverID
    self.serverName = serverName
    self.observedAt = observedAt
    self.isTelemetryStale = isTelemetryStale
    self.hasUnavailableSnapshot = hasUnavailableSnapshot
    self.reclaimableBytes = reclaimableBytes
  }
}

/// Forecast entry describing one torrent approaching a local Hit & Run target.
public struct HitAndRunForecastItem: Identifiable, Equatable, Hashable, Sendable {
  /// Stable composite identifier scoped to server and torrent identity.
  public let id: String
  /// Identifier of the server profile owning this torrent.
  public let serverID: UUID
  /// Display name of the server profile owning this torrent.
  public let serverName: String
  /// Canonical torrent identifier within its server.
  public let torrentID: TorrentID
  /// Display name of the torrent.
  public let torrentName: String
  /// Normalized and redacted tracker host representing the site.
  public let siteHost: String?
  /// Direct policy evaluation result produced by the local policy evaluator.
  public let evaluation: HitAndRunEvaluation
  /// Localized summary of the matched local rule.
  public let matchedRuleSummary: String
  /// Localized label naming the default rule or matched tracker override.
  public let ruleSourceLabel: String
  /// Assigned calendar bucket for this forecast entry.
  public let bucket: HitAndRunForecastBucket
  /// Projected local completion timestamp when deterministic duration applies.
  public let projectedDate: Date?
  /// Remaining seeding duration in seconds from the local policy evaluation.
  public let remainingSeedSeconds: Int64
  /// Current share ratio reported by the daemon.
  public let currentRatio: Double
  /// Target share ratio from the matched local rule when configured.
  public let requiredRatio: Double?
  /// Remaining share ratio delta needed to meet the target ratio.
  public let remainingRatio: Double
  /// Normalized share ratio progress in the unit interval when a ratio applies.
  public let ratioProgress: Double?
  /// Total logical payload size reported for this torrent.
  public let logicalBytes: Int64
  /// Verified reclaimable bytes when known separately from logical bytes.
  public let reclaimableBytes: Int64?
  /// Timestamp when this torrent snapshot was last observed.
  public let observedAt: Date?
  /// Whether this item relies on stale, missing, or clock-skewed telemetry.
  public let isTelemetryStale: Bool
  /// Whether this torrent is currently paused.
  public let isPaused: Bool
  /// Whether this torrent is actively seeding and eligible for time projection.
  public let isActivelySeeding: Bool
  /// Explicit reasons why the projected completion date is uncertain or absent.
  public let uncertaintyReasons: [HitAndRunForecastUncertaintyReason]

  /// Creates a Hit & Run forecast item.
  public init(
    id: String,
    serverID: UUID,
    serverName: String,
    torrentID: TorrentID,
    torrentName: String,
    siteHost: String?,
    evaluation: HitAndRunEvaluation,
    matchedRuleSummary: String,
    ruleSourceLabel: String,
    bucket: HitAndRunForecastBucket,
    projectedDate: Date?,
    remainingSeedSeconds: Int64,
    currentRatio: Double,
    requiredRatio: Double?,
    remainingRatio: Double,
    ratioProgress: Double?,
    logicalBytes: Int64,
    reclaimableBytes: Int64?,
    observedAt: Date?,
    isTelemetryStale: Bool,
    isPaused: Bool,
    isActivelySeeding: Bool,
    uncertaintyReasons: [HitAndRunForecastUncertaintyReason]
  ) {
    self.id = id
    self.serverID = serverID
    self.serverName = serverName
    self.torrentID = torrentID
    self.torrentName = torrentName
    self.siteHost = siteHost
    self.evaluation = evaluation
    self.matchedRuleSummary = matchedRuleSummary
    self.ruleSourceLabel = ruleSourceLabel
    self.bucket = bucket
    self.projectedDate = projectedDate
    self.remainingSeedSeconds = remainingSeedSeconds
    self.currentRatio = currentRatio
    self.requiredRatio = requiredRatio
    self.remainingRatio = remainingRatio
    self.ratioProgress = ratioProgress
    self.logicalBytes = logicalBytes
    self.reclaimableBytes = reclaimableBytes
    self.observedAt = observedAt
    self.isTelemetryStale = isTelemetryStale
    self.isPaused = isPaused
    self.isActivelySeeding = isActivelySeeding
    self.uncertaintyReasons = uncertaintyReasons
  }

  /// True when the item has a deterministic projection within a calendar bucket.
  public var isProjected: Bool {
    projectedDate != nil && bucket != .unknown
  }

  /// Localized remaining seed time text derived from the local policy evaluation.
  public var remainingSeedTimeText: String {
    guard evaluation.requiredSeedSeconds != nil else {
      return L10n.string("No time target")
    }
    if evaluation.isDurationMet {
      return L10n.string("Time met")
    }
    return Formatters.hoursDuration(remainingSeedSeconds)
  }

  /// Localized ratio progress text suitable for compact row display.
  public var ratioProgressText: String {
    let currentText = evaluation.formattedCurrentRatio
    guard let requiredRatio else {
      return L10n.format("R %@", currentText)
    }
    let targetText = Formatters.ratio(requiredRatio)
    if evaluation.isRatioMet {
      return L10n.format("R %@ / %@ (met)", currentText, targetText)
    }
    return L10n.format("R %@ / %@", currentText, targetText)
  }
}

/// Group of forecast items assigned to a single calendar bucket.
public struct HitAndRunForecastGroup: Identifiable, Equatable, Hashable, Sendable {
  /// Calendar bucket represented by this group.
  public let bucket: HitAndRunForecastBucket
  /// Sorted forecast items belonging to this bucket.
  public let items: [HitAndRunForecastItem]

  /// Stable identifier matching the bucket raw value.
  public var id: String { bucket.id }

  /// Sum of logical bytes across all items in this group.
  public var totalLogicalBytes: Int64 {
    items.reduce(0) { partial, item in
      let (sum, overflow) = partial.addingReportingOverflow(item.logicalBytes)
      return overflow ? Int64.max : sum
    }
  }

  /// Sum of verified reclaimable bytes across items with reclaim estimates.
  public var knownReclaimableBytes: Int64 {
    items.reduce(0) { partial, item in
      guard let reclaimable = item.reclaimableBytes else { return partial }
      let (sum, overflow) = partial.addingReportingOverflow(max(0, reclaimable))
      return overflow ? Int64.max : sum
    }
  }

  /// Count of items lacking a verified reclaimable byte estimate.
  public var unverifiedReclaimableCount: Int {
    items.reduce(0) { $0 + ($1.reclaimableBytes == nil ? 1 : 0) }
  }

  /// True when at least one item in this group has a verified reclaim estimate.
  public var hasAnyReclaimableEstimate: Bool {
    items.contains { $0.reclaimableBytes != nil }
  }

  /// Set of canonical torrent identifiers present in this group.
  public var torrentIDs: Set<TorrentID> {
    Set(items.map(\.torrentID))
  }

  /// Set of server profile identifiers represented in this group.
  public var serverIDs: Set<UUID> {
    Set(items.map(\.serverID))
  }

  /// Creates a forecast group for a calendar bucket.
  public init(bucket: HitAndRunForecastBucket, items: [HitAndRunForecastItem]) {
    self.bucket = bucket
    self.items = items
  }
}

/// Complete read-only Hit & Run forecast snapshot generated at a point in time.
public struct HitAndRunForecastSnapshot: Equatable, Sendable {
  /// Reference clock timestamp used to compute this forecast.
  public let generatedAt: Date
  /// Identifier of the calendar time zone used for day bucketing.
  public let timeZoneIdentifier: String
  /// Whether global Hit & Run protection was enabled when building the snapshot.
  public let isPolicyEnabled: Bool
  /// Maximum allowed observation age in seconds before telemetry is stale.
  public let stalenessThreshold: TimeInterval
  /// Ordered forecast groups for today, tomorrow, next seven days, and unknown.
  public let groups: [HitAndRunForecastGroup]

  /// Creates a Hit & Run forecast snapshot.
  public init(
    generatedAt: Date,
    timeZoneIdentifier: String,
    isPolicyEnabled: Bool,
    stalenessThreshold: TimeInterval,
    groups: [HitAndRunForecastGroup]
  ) {
    self.generatedAt = generatedAt
    self.timeZoneIdentifier = timeZoneIdentifier
    self.isPolicyEnabled = isPolicyEnabled
    self.stalenessThreshold = stalenessThreshold
    self.groups = groups
  }

  /// Flattened list of all forecasted items across all groups.
  public var allItems: [HitAndRunForecastItem] {
    groups.flatMap(\.items)
  }

  /// Total number of forecasted torrents across all buckets.
  public var totalCount: Int {
    groups.reduce(0) { $0 + $1.items.count }
  }

  /// Total logical bytes across all forecasted torrents.
  public var totalLogicalBytes: Int64 {
    groups.reduce(0) { partial, group in
      let (sum, overflow) = partial.addingReportingOverflow(group.totalLogicalBytes)
      return overflow ? Int64.max : sum
    }
  }

  /// Total verified reclaimable bytes across all forecasted torrents.
  public var totalKnownReclaimableBytes: Int64 {
    groups.reduce(0) { partial, group in
      let (sum, overflow) = partial.addingReportingOverflow(group.knownReclaimableBytes)
      return overflow ? Int64.max : sum
    }
  }

  /// Count of forecasted torrents lacking a verified reclaimable byte estimate.
  public var unverifiedReclaimableCount: Int {
    groups.reduce(0) { $0 + $1.unverifiedReclaimableCount }
  }

  /// True when at least one forecasted torrent has a verified reclaim estimate.
  public var hasAnyReclaimableEstimate: Bool {
    groups.contains { $0.hasAnyReclaimableEstimate }
  }

  /// Returns the forecast group matching the requested calendar bucket.
  public func group(for bucket: HitAndRunForecastBucket) -> HitAndRunForecastGroup? {
    groups.first { $0.bucket == bucket }
  }

  /// Returns torrent identifiers in a bucket, optionally scoped to one server.
  public func filteredTorrentIDs(
    for bucket: HitAndRunForecastBucket,
    serverID: UUID? = nil
  ) -> Set<TorrentID> {
    guard let group = group(for: bucket) else { return [] }
    if let serverID {
      return Set(group.items.filter { $0.serverID == serverID }.map(\.torrentID))
    }
    return group.torrentIDs
  }
}

/// Pure read-only planner computing local Hit & Run milestone forecasts.
public enum HitAndRunForecastPlanner {
  /// Default maximum age in seconds before daemon telemetry is considered stale.
  public static let defaultStalenessThreshold: TimeInterval = 5 * 60

  /// Builds a deterministic forecast snapshot from torrent inputs and local policy.
  public static func buildForecast(
    inputs: [HitAndRunForecastTaskInput],
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = [],
    precomputedEvaluations: [TorrentID: HitAndRunEvaluation]? = nil,
    now: Date = Date(),
    calendar: Calendar = .autoupdatingCurrent,
    stalenessThreshold: TimeInterval = defaultStalenessThreshold
  ) -> HitAndRunForecastSnapshot {
    let safeThreshold =
      stalenessThreshold.isFinite && stalenessThreshold > 0
      ? stalenessThreshold : defaultStalenessThreshold

    guard policy.isEnabled else {
      let emptyGroups = HitAndRunForecastBucket.allCases.map {
        HitAndRunForecastGroup(bucket: $0, items: [])
      }
      return HitAndRunForecastSnapshot(
        generatedAt: now,
        timeZoneIdentifier: calendar.timeZone.identifier,
        isPolicyEnabled: false,
        stalenessThreshold: safeThreshold,
        groups: emptyGroups
      )
    }

    let boundaries = DayBoundaries.make(for: now, calendar: calendar)
    var bucketedItems: [HitAndRunForecastBucket: [HitAndRunForecastItem]] = [:]
    for bucket in HitAndRunForecastBucket.allCases {
      bucketedItems[bucket] = []
    }

    for input in inputs {
      let evaluation: HitAndRunEvaluation
      if !input.hasUnavailableSnapshot,
        let cached = precomputedEvaluations?[input.torrent.id],
        cached.secondsSeeding == max(0, input.torrent.secondsSeeding),
        cached.currentRatio.bitPattern == input.torrent.uploadRatio.bitPattern,
        cached.status == .notApplicable
          || (cached.status == .pendingCompletion) == !input.torrent.isCompleted
      {
        evaluation = cached
      } else {
        evaluation = policy.evaluate(for: input.torrent, trackerProfiles: trackerProfiles)
      }
      guard
        input.hasUnavailableSnapshot
          || evaluation.status == .protected
          || evaluation.status == .pendingCompletion
      else {
        continue
      }
      let item = buildItem(
        input: input,
        evaluation: evaluation,
        now: now,
        boundaries: boundaries,
        stalenessThreshold: safeThreshold
      )
      bucketedItems[item.bucket, default: []].append(item)
    }

    let groups = HitAndRunForecastBucket.allCases.map { bucket in
      let sorted = (bucketedItems[bucket] ?? []).sorted(by: sortItems)
      return HitAndRunForecastGroup(bucket: bucket, items: sorted)
    }

    return HitAndRunForecastSnapshot(
      generatedAt: now,
      timeZoneIdentifier: calendar.timeZone.identifier,
      isPolicyEnabled: true,
      stalenessThreshold: safeThreshold,
      groups: groups
    )
  }

  private struct DayBoundaries {
    let startOfTomorrow: Date
    let startOfDayAfterTomorrow: Date
    let endOfNextSevenDays: Date

    static func make(for now: Date, calendar: Calendar) -> DayBoundaries {
      let startOfToday = calendar.startOfDay(for: now)
      let startOfTomorrow =
        calendar.date(byAdding: .day, value: 1, to: startOfToday)
        ?? startOfToday.addingTimeInterval(86_400)
      let startOfDayAfterTomorrow =
        calendar.date(byAdding: .day, value: 2, to: startOfToday)
        ?? startOfTomorrow.addingTimeInterval(86_400)
      let endOfNextSevenDays =
        calendar.date(byAdding: .day, value: 8, to: startOfToday)
        ?? startOfToday.addingTimeInterval(8 * 86_400)
      return DayBoundaries(
        startOfTomorrow: startOfTomorrow,
        startOfDayAfterTomorrow: startOfDayAfterTomorrow,
        endOfNextSevenDays: endOfNextSevenDays
      )
    }

    func bucket(for projectedDate: Date) -> HitAndRunForecastBucket {
      if projectedDate < startOfTomorrow {
        return .today
      }
      if projectedDate < startOfDayAfterTomorrow {
        return .tomorrow
      }
      if projectedDate < endOfNextSevenDays {
        return .nextSevenDays
      }
      return .unknown
    }
  }

  private static func buildItem(
    input: HitAndRunForecastTaskInput,
    evaluation: HitAndRunEvaluation,
    now: Date,
    boundaries: DayBoundaries,
    stalenessThreshold: TimeInterval
  ) -> HitAndRunForecastItem {
    let torrent = input.torrent
    let isStale = isSnapshotStale(
      input: input,
      now: now,
      stalenessThreshold: stalenessThreshold
    )
    let isPaused = torrent.status.isPaused
    let isActivelySeeding = torrent.status == .seed
    let hasUnavailableSnapshot =
      input.hasUnavailableSnapshot
      || hasMissingRequiredTelemetry(torrent: torrent, evaluation: evaluation)

    var reasons: [HitAndRunForecastUncertaintyReason] = []
    if hasUnavailableSnapshot {
      reasons.append(.unavailableSnapshot)
    }
    if isStale {
      reasons.append(.staleTelemetry)
    }
    if !hasUnavailableSnapshot {
      if evaluation.status == .pendingCompletion {
        reasons.append(.incompleteDownload)
      } else if isPaused {
        reasons.append(.paused)
      } else if torrent.status == .seedWait {
        reasons.append(.queuedToSeed)
      } else if torrent.status == .check || torrent.status == .checkWait {
        reasons.append(.verifying)
      }
    }

    let hasDuration = evaluation.requiredSeedSeconds != nil
    let hasRatio = evaluation.requiredRatio != nil
    let conditionMode = evaluation.appliedRule?.conditionMode ?? .either

    var canProjectDuration = false
    if !hasUnavailableSnapshot && evaluation.status == .protected {
      if !hasDuration && hasRatio {
        reasons.append(.ratioOnlyTarget)
      } else if hasDuration && hasRatio {
        switch conditionMode {
        case .both:
          if !evaluation.isRatioMet {
            reasons.append(.unmetRequiredRatio)
          } else if !evaluation.isDurationMet {
            canProjectDuration = true
          }
        case .either:
          if !evaluation.isDurationMet {
            canProjectDuration = true
          }
        }
      } else if hasDuration && !evaluation.isDurationMet {
        canProjectDuration = true
      }
    }

    let projectedDate: Date?
    let bucket: HitAndRunForecastBucket
    if canProjectDuration && isActivelySeeding && !isStale && !hasUnavailableSnapshot {
      let remaining = max(0, evaluation.remainingSeedSeconds)
      let candidateDate = now.addingTimeInterval(Double(remaining))
      projectedDate = candidateDate
      let assigned = boundaries.bucket(for: candidateDate)
      if assigned == .unknown {
        reasons.append(.beyondHorizon)
      }
      bucket = assigned
    } else {
      projectedDate = nil
      bucket = .unknown
    }

    let ratioProgress = computeRatioProgress(evaluation: evaluation)
    let siteHost = normalizedSiteHost(
      matchedHost: evaluation.matchedTrackerHost,
      primaryHost: torrent.primaryTrackerHost
    )
    let safeReclaimable = input.reclaimableBytes.map { max(0, $0) }
    let logicalBytes = max(0, torrent.totalSize)
    let compositeID: String
    if let txID = torrent.transmissionID {
      compositeID = "\(input.serverID.uuidString):\(torrent.stableIdentityKey):tx:\(txID)"
    } else {
      compositeID = "\(input.serverID.uuidString):\(torrent.stableIdentityKey)"
    }

    return HitAndRunForecastItem(
      id: compositeID,
      serverID: input.serverID,
      serverName: input.serverName,
      torrentID: torrent.id,
      torrentName: torrent.name,
      siteHost: siteHost,
      evaluation: evaluation,
      matchedRuleSummary: evaluation.appliedRule?.summaryLabel ?? L10n.string("Off"),
      ruleSourceLabel: evaluation.ruleSourceLabel,
      bucket: bucket,
      projectedDate: projectedDate,
      remainingSeedSeconds: max(0, evaluation.remainingSeedSeconds),
      currentRatio: evaluation.currentRatio,
      requiredRatio: evaluation.requiredRatio,
      remainingRatio: evaluation.remainingRatio,
      ratioProgress: ratioProgress,
      logicalBytes: logicalBytes,
      reclaimableBytes: safeReclaimable,
      observedAt: input.observedAt,
      isTelemetryStale: isStale,
      isPaused: isPaused,
      isActivelySeeding: isActivelySeeding,
      uncertaintyReasons: reasons
    )
  }

  private static func hasMissingRequiredTelemetry(
    torrent: Torrent,
    evaluation: HitAndRunEvaluation
  ) -> Bool {
    guard evaluation.status == .protected else {
      return false
    }
    if evaluation.requiredSeedSeconds != nil && !torrent.telemetry.seedingTime {
      return true
    }
    if evaluation.requiredRatio != nil && !torrent.telemetry.ratio {
      return true
    }
    return false
  }

  private static func isSnapshotStale(
    input: HitAndRunForecastTaskInput,
    now: Date,
    stalenessThreshold: TimeInterval
  ) -> Bool {
    if input.isTelemetryStale {
      return true
    }
    guard let observedAt = input.observedAt else {
      return true
    }
    let age = now.timeIntervalSince(observedAt)
    guard age.isFinite else { return true }
    return age > stalenessThreshold || age < -stalenessThreshold
  }

  private static func computeRatioProgress(evaluation: HitAndRunEvaluation) -> Double? {
    guard let requiredRatio = evaluation.requiredRatio, requiredRatio > 0 else {
      return nil
    }
    if evaluation.isRatioMet || evaluation.currentRatio == -2
      || evaluation.currentRatio.isInfinite
    {
      return 1.0
    }
    guard evaluation.currentRatio.isFinite, evaluation.currentRatio >= 0 else {
      return 0.0
    }
    return min(max(evaluation.currentRatio / requiredRatio, 0), 1)
  }

  private static func normalizedSiteHost(matchedHost: String?, primaryHost: String?) -> String? {
    let raw = matchedHost ?? primaryHost
    guard let raw, !raw.isEmpty else { return nil }
    let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
    if !normalized.isEmpty {
      return SensitiveTextRedactor.redactSensitiveText(normalized)
    }
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }

  private static func sortItems(
    _ lhs: HitAndRunForecastItem,
    _ rhs: HitAndRunForecastItem
  ) -> Bool {
    switch (lhs.projectedDate, rhs.projectedDate) {
    case (let lhsDate?, let rhsDate?) where lhsDate != rhsDate:
      return lhsDate < rhsDate
    case (.some, .none):
      return true
    case (.none, .some):
      return false
    default:
      break
    }
    if lhs.remainingSeedSeconds != rhs.remainingSeedSeconds {
      return lhs.remainingSeedSeconds < rhs.remainingSeedSeconds
    }
    let nameOrder = lhs.torrentName.localizedCaseInsensitiveCompare(rhs.torrentName)
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    return lhs.id < rhs.id
  }
}
