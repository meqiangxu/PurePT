import Foundation

/// Live/freshness availability state of a server profile in the cross-server browser.
public enum FleetServerAvailability: String, CaseIterable, Equatable, Hashable, Sendable {
  /// Background monitoring is explicitly disabled for this unselected profile.
  case unmonitored
  /// Initial poll or reconnect is in flight with no snapshot yet.
  case connecting
  /// Snapshot is connected and refreshed within the freshness threshold.
  case live
  /// Snapshot was connected previously but is older than the freshness threshold.
  case stale
  /// Server is unreachable or returned an RPC failure.
  case disconnected
}

extension FleetServerTelemetry {
  /// Default freshness window (seconds) before a connected snapshot is classified as stale.
  public static let defaultStaleAfterInterval: TimeInterval = 45.0

  /// Classifies availability using `now` and `staleAfter`, never treating stale data as live.
  public func availability(
    now: Date,
    staleAfter: TimeInterval = defaultStaleAfterInterval
  ) -> FleetServerAvailability {
    if !isSelected && !isMonitoringEnabled {
      return .unmonitored
    }
    guard isConnected else {
      return health == .error ? .disconnected : .connecting
    }
    let threshold =
      staleAfter.isFinite && staleAfter > 0 ? staleAfter : Self.defaultStaleAfterInterval
    guard let lastUpdatedAt else {
      return .stale
    }
    let age = now.timeIntervalSince(lastUpdatedAt)
    if !age.isFinite || age > threshold {
      return .stale
    }
    return .live
  }
}

extension FleetServerSnapshot {
  /// Classifies availability using `now` and `staleAfter`, never treating stale data as live.
  public func availability(
    now: Date,
    staleAfter: TimeInterval = FleetServerTelemetry.defaultStaleAfterInterval
  ) -> FleetServerAvailability {
    FleetServerTelemetry(snapshot: self).availability(now: now, staleAfter: staleAfter)
  }
}

/// Separate availability counts and live-only aggregate totals for the cross-server browser.
public struct FleetBrowserAvailabilityCounts: Equatable, Sendable {
  /// Number of live (freshly connected) servers.
  public let liveCount: Int
  /// Number of stale servers excluded from live totals.
  public let staleCount: Int
  /// Number of connecting servers.
  public let connectingCount: Int
  /// Number of disconnected/error servers.
  public let disconnectedCount: Int
  /// Number of unmonitored servers (opt-out background monitoring).
  public let unmonitoredCount: Int
  /// Combined download speed across live servers only.
  public let liveDownloadSpeed: Int64
  /// Combined upload speed across live servers only.
  public let liveUploadSpeed: Int64
  /// Combined active torrent count across live servers only.
  public let liveActiveTorrentCount: Int
  /// Combined total torrent count across live servers only.
  public let liveTotalTorrentCount: Int
  /// Combined error torrent count across live servers only.
  public let liveErrorTorrentCount: Int
  /// Number of live servers with PT Safe Mode disabled.
  public let unsafeLiveServerCount: Int

  /// Total number of configured profiles across all availability states.
  public var totalCount: Int {
    liveCount + staleCount + connectingCount + disconnectedCount + unmonitoredCount
  }

  /// Empty availability counts.
  public static let empty = FleetBrowserAvailabilityCounts(
    liveCount: 0,
    staleCount: 0,
    connectingCount: 0,
    disconnectedCount: 0,
    unmonitoredCount: 0,
    liveDownloadSpeed: 0,
    liveUploadSpeed: 0,
    liveActiveTorrentCount: 0,
    liveTotalTorrentCount: 0,
    liveErrorTorrentCount: 0,
    unsafeLiveServerCount: 0
  )

  /// Creates a `FleetBrowserAvailabilityCounts`.
  public init(
    liveCount: Int,
    staleCount: Int,
    connectingCount: Int,
    disconnectedCount: Int,
    unmonitoredCount: Int,
    liveDownloadSpeed: Int64,
    liveUploadSpeed: Int64,
    liveActiveTorrentCount: Int,
    liveTotalTorrentCount: Int,
    liveErrorTorrentCount: Int,
    unsafeLiveServerCount: Int
  ) {
    self.liveCount = max(0, liveCount)
    self.staleCount = max(0, staleCount)
    self.connectingCount = max(0, connectingCount)
    self.disconnectedCount = max(0, disconnectedCount)
    self.unmonitoredCount = max(0, unmonitoredCount)
    self.liveDownloadSpeed = max(0, liveDownloadSpeed)
    self.liveUploadSpeed = max(0, liveUploadSpeed)
    self.liveActiveTorrentCount = max(0, liveActiveTorrentCount)
    self.liveTotalTorrentCount = max(0, liveTotalTorrentCount)
    self.liveErrorTorrentCount = max(0, liveErrorTorrentCount)
    self.unsafeLiveServerCount = max(0, unsafeLiveServerCount)
  }

  /// Computes counts and live-only totals from `inputs`, excluding stale and offline servers.
  public static func compute(from inputs: [FleetBrowserServerInput]) -> Self {
    var live = 0
    var stale = 0
    var connecting = 0
    var disconnected = 0
    var unmonitored = 0
    var downSpeed: Int64 = 0
    var upSpeed: Int64 = 0
    var activeCount = 0
    var totalCount = 0
    var errorCount = 0
    var unsafeLive = 0

    for input in inputs {
      let snap = input.snapshot
      switch input.availability {
      case .live:
        live += 1
        downSpeed = saturatingAdd(downSpeed, max(0, snap.downloadSpeed))
        upSpeed = saturatingAdd(upSpeed, max(0, snap.uploadSpeed))
        activeCount = saturatingAdd(activeCount, max(0, snap.activeTorrentCount))
        totalCount = saturatingAdd(totalCount, max(0, snap.totalTorrentCount))
        errorCount = saturatingAdd(errorCount, max(0, snap.errorTorrentCount))
        if snap.isPTSafe == false {
          unsafeLive += 1
        }
      case .stale:
        stale += 1
      case .connecting:
        connecting += 1
      case .disconnected:
        disconnected += 1
      case .unmonitored:
        unmonitored += 1
      }
    }

    return FleetBrowserAvailabilityCounts(
      liveCount: live,
      staleCount: stale,
      connectingCount: connecting,
      disconnectedCount: disconnected,
      unmonitoredCount: unmonitored,
      liveDownloadSpeed: downSpeed,
      liveUploadSpeed: upSpeed,
      liveActiveTorrentCount: activeCount,
      liveTotalTorrentCount: totalCount,
      liveErrorTorrentCount: errorCount,
      unsafeLiveServerCount: unsafeLive
    )
  }

  private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let result = lhs.addingReportingOverflow(rhs)
    return result.overflow ? Int64.max : result.partialValue
  }

  private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
    let result = lhs.addingReportingOverflow(rhs)
    return result.overflow ? Int.max : result.partialValue
  }
}

/// Composite row identity scoping a torrent to one server profile and connection generation.
public struct FleetRowID: Hashable, Comparable, Sendable {
  /// Server profile ID owning this row.
  public let serverID: UUID
  /// Monotonic connection generation of the server endpoint/session that produced this row.
  public let connectionGeneration: UInt64
  /// Canonical torrent identifier (infohash-first with numeric fallback).
  public let torrentID: TorrentID
  /// Optional numeric disambiguator for duplicate hashes or fallback IDs within a single server.
  public let disambiguator: Int?

  /// Creates a `FleetRowID`.
  public init(
    serverID: UUID,
    connectionGeneration: UInt64,
    torrentID: TorrentID,
    disambiguator: Int? = nil
  ) {
    self.serverID = serverID
    self.connectionGeneration = connectionGeneration
    self.torrentID = torrentID
    self.disambiguator = disambiguator
  }

  /// Stable human-readable key suitable for diagnostics and accessibility identifiers.
  public var stableDisplayKey: String {
    if let disambiguator {
      let base = "\(serverID.uuidString)#\(connectionGeneration)"
      return "\(base)::\(torrentID.stableIdentityKey):\(disambiguator)"
    }
    return "\(serverID.uuidString)#\(connectionGeneration)::\(torrentID.stableIdentityKey)"
  }

  /// Provides deterministic total ordering across server, generation, torrent, and disambiguator.
  public static func < (lhs: FleetRowID, rhs: FleetRowID) -> Bool {
    if lhs.serverID.uuidString != rhs.serverID.uuidString {
      return lhs.serverID.uuidString < rhs.serverID.uuidString
    }
    if lhs.connectionGeneration != rhs.connectionGeneration {
      return lhs.connectionGeneration < rhs.connectionGeneration
    }
    if lhs.torrentID != rhs.torrentID {
      return lhs.torrentID < rhs.torrentID
    }
    return (lhs.disambiguator ?? -1) < (rhs.disambiguator ?? -1)
  }
}

/// Evidence-aware Hit & Run evaluation state derived from a compact fleet summary.
public enum FleetHitAndRunState: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
  /// An H&R rule applies and the completed torrent has not yet satisfied its target.
  case protected
  /// An H&R rule applies once downloading completes.
  case pendingCompletion
  /// An H&R rule applies and its target is satisfied.
  case satisfied
  /// No H&R rule applies (policy off, empty targets, or public torrent under private-only mode).
  case notApplicable
  /// Required evidence (privacy, completion, tracker, ratio, or seed time) is missing.
  case unknown

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Sort rank placing urgent/protected items first when sorted ascending.
  public var sortRank: Int {
    switch self {
    case .protected: return 0
    case .pendingCompletion: return 1
    case .unknown: return 2
    case .satisfied: return 3
    case .notApplicable: return 4
    }
  }
}

/// Evaluates Hit & Run status from compact `FleetTorrentSummary` evidence without guessing.
public enum FleetHitAndRunEvaluator: Sendable {
  /// Evaluates `summary` against `policy` and `trackerProfiles`, returning `.unknown` if missing.
  public static func evaluate(
    summary: FleetTorrentSummary,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = []
  ) -> FleetHitAndRunState {
    guard policy.isEnabled else {
      return .notApplicable
    }

    let resolvedRule: HitAndRunRule?
    if summary.hasTrackerEvidence {
      if let directOverride = policy.matchedOverride(for: summary.allTrackerHosts) {
        resolvedRule = directOverride.rule.hasActiveTargets ? directOverride.rule : nil
      } else {
        resolvedRule = resolveRuleWithProfiles(
          summary: summary,
          policy: policy,
          trackerProfiles: trackerProfiles
        )
        if resolvedRule == nil && policy.privateTorrentsOnly
          && policy.defaultRule.hasActiveTargets && summary.isPrivate == nil
        {
          return .unknown
        }
      }
    } else {
      let hasLinkedOverrides = trackerProfiles.contains { $0.linkedHitAndRunOverrideID != nil }
      if !policy.trackerOverrides.isEmpty || hasLinkedOverrides {
        return .unknown
      }
      if policy.privateTorrentsOnly {
        guard let isPrivate = summary.isPrivate else { return .unknown }
        guard isPrivate else { return .notApplicable }
      }
      resolvedRule = policy.defaultRule.hasActiveTargets ? policy.defaultRule : nil
    }

    guard let rule = resolvedRule, rule.hasActiveTargets else {
      return .notApplicable
    }
    return evaluate(summary: summary, rule: rule)
  }

  private static func resolveRuleWithProfiles(
    summary: FleetTorrentSummary,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile]
  ) -> HitAndRunRule? {
    let defaultApplies =
      (!policy.privateTorrentsOnly || summary.isPrivate == true)
      && policy.defaultRule.hasActiveTargets

    if !trackerProfiles.isEmpty {
      let resolution = TrackerProfileResolver.resolve(
        rawTrackers: summary.allTrackerHosts,
        profiles: trackerProfiles,
        servers: [],
        hitAndRunPolicy: policy
      )
      let matches: [TrackerProfileMatch]
      switch resolution {
      case .unmatched:
        matches = []
      case .matched(let match):
        matches = [match]
      case .conflict(_, let conflicting):
        matches = conflicting
      }

      var bestLinked: HitAndRunRule?
      var bestState: FleetHitAndRunState?
      for match in matches {
        guard let linkedID = match.profile.linkedHitAndRunOverrideID,
          let link = policy.trackerOverrides.first(where: { $0.id == linkedID }),
          link.rule.hasActiveTargets
        else { continue }
        if defaultApplies && link.rule.couldRelaxProtection(comparedTo: policy.defaultRule) {
          continue
        }
        let candidateState = evaluate(summary: summary, rule: link.rule)
        if candidateState == .protected || candidateState == .pendingCompletion {
          return link.rule
        }
        if bestLinked == nil || (bestState == .satisfied && candidateState == .unknown) {
          bestLinked = link.rule
          bestState = candidateState
        }
      }
      if let bestLinked {
        return bestLinked
      }
    }

    return defaultApplies ? policy.defaultRule : nil
  }

  private static func evaluate(
    summary: FleetTorrentSummary,
    rule: HitAndRunRule
  ) -> FleetHitAndRunState {
    guard let isCompleted = summary.isCompleted else {
      return .unknown
    }
    if !isCompleted {
      return .pendingCompletion
    }

    let requiredSeconds = rule.effectiveMinimumSeedSeconds
    let durationMet: Bool?
    if let requiredSeconds, requiredSeconds > 0 {
      if let seeded = summary.secondsSeeding {
        durationMet = seeded >= requiredSeconds
      } else {
        durationMet = nil
      }
    } else {
      durationMet = nil
    }

    let requiredRatio = rule.effectiveTargetRatio
    let ratioMet: Bool?
    if let requiredRatio {
      if let ratio = summary.uploadRatio {
        if ratio == -2 || ratio.isInfinite {
          ratioMet = true
        } else {
          ratioMet = max(0, ratio.isNaN ? 0 : ratio) + 0.0001 >= requiredRatio
        }
      } else {
        ratioMet = nil
      }
    } else {
      ratioMet = nil
    }

    let hasDuration = requiredSeconds != nil
    let hasRatio = requiredRatio != nil
    if hasDuration && hasRatio {
      switch rule.conditionMode {
      case .either:
        if durationMet == true || ratioMet == true { return .satisfied }
        if durationMet == nil || ratioMet == nil { return .unknown }
        return .protected
      case .both:
        if durationMet == false || ratioMet == false { return .protected }
        if durationMet == nil || ratioMet == nil { return .unknown }
        return .satisfied
      }
    }
    if hasDuration {
      guard let durationMet else { return .unknown }
      return durationMet ? .satisfied : .protected
    }
    if hasRatio {
      guard let ratioMet else { return .unknown }
      return ratioMet ? .satisfied : .protected
    }
    return .notApplicable
  }
}

/// Activity lifecycle filter for the cross-server browser.
public enum FleetActivityFilter: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
  /// Show all activity states.
  case all
  /// Show torrents with non-zero upload or download rate.
  case active
  /// Show downloading or queued-to-download torrents.
  case downloading
  /// Show seeding or queued-to-seed torrents.
  case seeding
  /// Show paused torrents.
  case paused
  /// Show verifying or queued-to-verify torrents.
  case verifying

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Returns `true` when `summary` matches this activity filter.
  public func matches(_ summary: FleetTorrentSummary) -> Bool {
    switch self {
    case .all:
      return true
    case .active:
      return summary.isActive
    case .downloading:
      return summary.status == .download || summary.status == .downloadWait
    case .seeding:
      return summary.status.isSeedingGroup
    case .paused:
      return summary.status.isPaused
    case .verifying:
      return summary.status == .check || summary.status == .checkWait
    }
  }
}

/// Facet filter supporting exact matches, explicit empty values, and missing-evidence unknowns.
public enum FleetFacetFilter: Equatable, Hashable, Sendable {
  /// Do not filter on this facet.
  case any
  /// Match a specific normalized value.
  case value(String)
  /// Match rows with evidence confirming no value (e.g., uncategorized or no tracker).
  case none
  /// Match rows whose summary lacked evidence for this facet.
  case unknown
}

/// Hit & Run filter for the cross-server browser.
public enum FleetHitAndRunFilter: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable
{
  /// Show all H&R states.
  case all
  /// Show protected or pending-completion rows.
  case atRisk
  /// Show completed rows still protected by H&R.
  case protected
  /// Show incomplete rows that will be protected on completion.
  case pendingCompletion
  /// Show rows that have satisfied H&R.
  case satisfied
  /// Show rows exempt from H&R.
  case notApplicable
  /// Show rows lacking enough evidence to evaluate H&R.
  case unknown

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Returns `true` when `state` matches this filter.
  public func matches(_ state: FleetHitAndRunState) -> Bool {
    switch self {
    case .all:
      return true
    case .atRisk:
      return state == .protected || state == .pendingCompletion
    case .protected:
      return state == .protected
    case .pendingCompletion:
      return state == .pendingCompletion
    case .satisfied:
      return state == .satisfied
    case .notApplicable:
      return state == .notApplicable
    case .unknown:
      return state == .unknown
    }
  }
}

/// Sortable columns supported by the cross-server torrent table.
public enum FleetBrowserSortColumn: String, CaseIterable, Identifiable, Equatable, Hashable,
  Sendable
{
  /// Torrent display name.
  case name
  /// Server profile display name.
  case server
  /// Total payload size.
  case size
  /// Completion fraction.
  case progress
  /// Lifecycle or error status.
  case status
  /// Current download speed.
  case downloadSpeed
  /// Current upload speed.
  case uploadSpeed
  /// Share ratio (unknown values sort last).
  case ratio
  /// Cumulative seeding time (unknown values sort last).
  case seedingTime
  /// Lifetime uploaded bytes (unknown values sort last).
  case uploaded
  /// Connected peer count (unknown values sort last).
  case peers
  /// Primary tracker host (unknown values sort last).
  case tracker
  /// Category name (unknown values sort last).
  case category
  /// Download directory (unknown values sort last).
  case directory
  /// Added timestamp (unknown values sort last).
  case addedDate
  /// Hit & Run evaluation state.
  case hitAndRun
  /// Number of distinct servers sharing the same canonical infohash.
  case sameHash

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// True when values in this column change during speed-only poll ticks.
  public var isLiveVolatile: Bool {
    switch self {
    case .downloadSpeed, .uploadSpeed, .progress, .peers:
      return true
    default:
      return false
    }
  }
}

/// Complete filter and sort configuration for the cross-server torrent browser.
public struct FleetBrowserFilter: Equatable, Sendable {
  /// Free-text multi-token AND search query.
  public var query: String
  /// Optional server profile ID scope.
  public var serverID: UUID?
  /// Activity lifecycle filter.
  public var activity: FleetActivityFilter
  /// Tracker host filter.
  public var tracker: FleetFacetFilter
  /// Label/tag filter.
  public var label: FleetFacetFilter
  /// Category filter.
  public var category: FleetFacetFilter
  /// Download directory filter.
  public var directory: FleetFacetFilter
  /// Restrict results to torrents reporting errors.
  public var errorsOnly: Bool
  /// Hit & Run status filter.
  public var hitAndRun: FleetHitAndRunFilter
  /// Restrict results to canonical infohashes present on two or more servers.
  public var sameHashOnly: Bool
  /// Active sort column.
  public var sortColumn: FleetBrowserSortColumn
  /// Active sort direction (`true` for ascending).
  public var sortAscending: Bool

  /// Default unfiltered state sorted by torrent name ascending.
  public static let defaultFilter = FleetBrowserFilter()

  /// True when any filter criterion other than sort order is active.
  public var hasActiveFilters: Bool {
    !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || serverID != nil
      || activity != .all
      || tracker != .any
      || label != .any
      || category != .any
      || directory != .any
      || errorsOnly
      || hitAndRun != .all
      || sameHashOnly
  }

  /// Creates a `FleetBrowserFilter`.
  public init(
    query: String = "",
    serverID: UUID? = nil,
    activity: FleetActivityFilter = .all,
    tracker: FleetFacetFilter = .any,
    label: FleetFacetFilter = .any,
    category: FleetFacetFilter = .any,
    directory: FleetFacetFilter = .any,
    errorsOnly: Bool = false,
    hitAndRun: FleetHitAndRunFilter = .all,
    sameHashOnly: Bool = false,
    sortColumn: FleetBrowserSortColumn = .name,
    sortAscending: Bool = true
  ) {
    self.query = query
    self.serverID = serverID
    self.activity = activity
    self.tracker = tracker
    self.label = label
    self.category = category
    self.directory = directory
    self.errorsOnly = errorsOnly
    self.hitAndRun = hitAndRun
    self.sameHashOnly = sameHashOnly
    self.sortColumn = sortColumn
    self.sortAscending = sortAscending
  }
}

/// Distinct filter facet values extracted once per dataset build.
public struct FleetBrowserFacets: Equatable, Sendable {
  /// Sorted unique normalized tracker hostnames.
  public let trackers: [String]
  /// True when at least one row confirmed having no tracker.
  public let hasNoTracker: Bool
  /// True when at least one row lacked tracker evidence.
  public let hasUnknownTracker: Bool
  /// Sorted unique normalized labels.
  public let labels: [String]
  /// True when at least one row has no labels.
  public let hasNoLabel: Bool
  /// Sorted unique normalized category names.
  public let categories: [String]
  /// True when at least one row confirmed being uncategorized.
  public let hasUncategorized: Bool
  /// True when at least one row lacked category evidence.
  public let hasUnknownCategory: Bool
  /// Sorted unique redacted download directories.
  public let directories: [String]
  /// True when at least one row lacked download directory evidence.
  public let hasUnknownDirectory: Bool
  /// True when at least one row has an `.unknown` Hit & Run state.
  public let hasUnknownHitAndRun: Bool
  /// Number of rows whose canonical infohash appears on two or more servers.
  public let sameHashRowCount: Int

  /// Empty facets.
  public static let empty = FleetBrowserFacets(
    trackers: [],
    hasNoTracker: false,
    hasUnknownTracker: false,
    labels: [],
    hasNoLabel: false,
    categories: [],
    hasUncategorized: false,
    hasUnknownCategory: false,
    directories: [],
    hasUnknownDirectory: false,
    hasUnknownHitAndRun: false,
    sameHashRowCount: 0
  )

  /// Creates a `FleetBrowserFacets`.
  public init(
    trackers: [String],
    hasNoTracker: Bool,
    hasUnknownTracker: Bool,
    labels: [String],
    hasNoLabel: Bool,
    categories: [String],
    hasUncategorized: Bool,
    hasUnknownCategory: Bool,
    directories: [String],
    hasUnknownDirectory: Bool,
    hasUnknownHitAndRun: Bool,
    sameHashRowCount: Int
  ) {
    self.trackers = trackers
    self.hasNoTracker = hasNoTracker
    self.hasUnknownTracker = hasUnknownTracker
    self.labels = labels
    self.hasNoLabel = hasNoLabel
    self.categories = categories
    self.hasUncategorized = hasUncategorized
    self.hasUnknownCategory = hasUnknownCategory
    self.directories = directories
    self.hasUnknownDirectory = hasUnknownDirectory
    self.hasUnknownHitAndRun = hasUnknownHitAndRun
    self.sameHashRowCount = sameHashRowCount
  }
}

/// Server snapshot bundled with its monotonic connection generation and freshness state.
public struct FleetBrowserServerInput: Sendable {
  /// Snapshot telemetry and compact torrent summaries for this server.
  public let snapshot: FleetServerSnapshot
  /// Current connection token identifying endpoint/auth configuration.
  public let connectionToken: String
  /// Monotonic connection generation assigned for this endpoint/session.
  public let connectionGeneration: UInt64
  /// Evaluated availability state (live, stale, connecting, disconnected, unmonitored).
  public let availability: FleetServerAvailability

  /// Creates a `FleetBrowserServerInput`.
  public init(
    snapshot: FleetServerSnapshot,
    connectionToken: String = "",
    connectionGeneration: UInt64? = nil,
    availability: FleetServerAvailability
  ) {
    self.snapshot = snapshot
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration ?? snapshot.connectionGeneration
    self.availability = availability
  }
}

/// Read-only cross-server table row identified by `FleetRowID`.
public struct FleetBrowserRow: Identifiable, Equatable, Sendable {
  /// Composite server + generation + torrent identity.
  public let id: FleetRowID
  /// Owning server profile ID.
  public let serverID: UUID
  /// Redacted owning server profile name.
  public let serverName: String
  /// Daemon engine kind of the owning server.
  public let serverEngine: EngineKind
  /// Freshness state of the owning server snapshot.
  public let serverAvailability: FleetServerAvailability
  /// Connection token captured when this row was produced.
  public let connectionToken: String
  /// Connection generation captured when this row was produced.
  public let connectionGeneration: UInt64
  /// Compact torrent summary payload.
  public let summary: FleetTorrentSummary
  /// Evaluated Hit & Run status (`.unknown` when evidence is missing).
  public let hitAndRunState: FleetHitAndRunState
  /// Number of distinct servers containing this row's canonical infohash (`0` for fallback IDs).
  public let sameHashServerCount: Int

  /// True when the same canonical infohash appears on at least two servers (no storage claim).
  public var isSameHashAcrossServers: Bool {
    sameHashServerCount >= 2
  }

  /// True when this row belongs to a stale server snapshot.
  public var isStale: Bool {
    serverAvailability == .stale
  }

  /// True when this row's torrent identifier is a fallback numeric Transmission ID.
  public var isFallbackID: Bool {
    summary.id.isFallbackTransmissionID
  }

  /// Creates a `FleetBrowserRow`.
  public init(
    id: FleetRowID,
    serverID: UUID,
    serverName: String,
    serverEngine: EngineKind,
    serverAvailability: FleetServerAvailability,
    connectionToken: String,
    connectionGeneration: UInt64,
    summary: FleetTorrentSummary,
    hitAndRunState: FleetHitAndRunState,
    sameHashServerCount: Int
  ) {
    self.id = id
    self.serverID = serverID
    self.serverName = serverName
    self.serverEngine = serverEngine
    self.serverAvailability = serverAvailability
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration
    self.summary = summary
    self.hitAndRunState = hitAndRunState
    self.sameHashServerCount = max(0, sameHashServerCount)
  }

  /// Returns a copy with only volatile rate/progress/peer fields updated in place.
  public func updatingRates(
    rateDownload: Int64,
    rateUpload: Int64,
    percentDone: Double? = nil,
    peersConnected: Int?? = nil
  ) -> FleetBrowserRow {
    FleetBrowserRow(
      id: id,
      serverID: serverID,
      serverName: serverName,
      serverEngine: serverEngine,
      serverAvailability: serverAvailability,
      connectionToken: connectionToken,
      connectionGeneration: connectionGeneration,
      summary: summary.updatingRates(
        rateDownload: rateDownload,
        rateUpload: rateUpload,
        percentDone: percentDone,
        peersConnected: peersConnected
      ),
      hitAndRunState: hitAndRunState,
      sameHashServerCount: sameHashServerCount
    )
  }
}

/// Lightweight rate-only patch targeting one row in a cached `FleetBrowserDataset`.
public struct FleetBrowserRatePatch: Sendable {
  /// Target row identity.
  public let rowID: FleetRowID
  /// Updated download speed in bytes per second.
  public let rateDownload: Int64
  /// Updated upload speed in bytes per second.
  public let rateUpload: Int64
  /// Optional updated completion fraction.
  public let percentDone: Double?
  /// Optional peer-count update where `.none` keeps the current value and `.some(nil)` clears it.
  public let peersConnected: Int??

  /// Creates a `FleetBrowserRatePatch`.
  public init(
    rowID: FleetRowID,
    rateDownload: Int64,
    rateUpload: Int64,
    percentDone: Double? = nil,
    peersConnected: Int?? = nil
  ) {
    self.rowID = rowID
    self.rateDownload = rateDownload
    self.rateUpload = rateUpload
    self.percentDone = percentDone
    self.peersConnected = peersConnected
  }
}

/// Pre-indexed cross-server dataset keeping repeated filtering, search, and rate updates fast.
public struct FleetBrowserDataset: Sendable {
  /// All materialized read-only rows across eligible monitored/stale servers.
  public private(set) var rows: [FleetBrowserRow]
  /// Precomputed index from composite row ID to array position in `rows`.
  public let rowIndexByID: [FleetRowID: Int]
  /// Pre-folded search haystack parallel to `rows`.
  let foldedHaystacks: [String]
  /// Distinct filter facets extracted during dataset construction.
  public let facets: FleetBrowserFacets
  /// Availability counts and live-only totals across all configured server inputs.
  public private(set) var availabilityCounts: FleetBrowserAvailabilityCounts
  /// Locale identifier used to fold `foldedHaystacks`.
  public let localeIdentifier: String

  /// Empty dataset.
  public static let empty = FleetBrowserDataset(
    rows: [],
    rowIndexByID: [:],
    foldedHaystacks: [],
    facets: .empty,
    availabilityCounts: .empty,
    localeIdentifier: Locale.current.identifier
  )

  /// Applies volatile rate/progress patches in place without rebuilding facets or search text.
  public mutating func applyRatePatches(_ patches: [FleetBrowserRatePatch]) -> [FleetRowID] {
    applyRatePatchesWithActivity(patches).changedIDs
  }

  /// Applies volatile rate patches in place, returning changed IDs and active-state transitions.
  public mutating func applyRatePatchesWithActivity(
    _ patches: [FleetBrowserRatePatch]
  ) -> (changedIDs: [FleetRowID], anyBecameActive: Bool, anyBecameInactive: Bool) {
    guard !patches.isEmpty else { return ([], false, false) }
    var changed: [FleetRowID] = []
    var liveDownDelta: Int64 = 0
    var liveUpDelta: Int64 = 0
    var anyBecameActive = false
    var anyBecameInactive = false
    changed.reserveCapacity(patches.count)
    for patch in patches {
      guard let index = rowIndexByID[patch.rowID] else { continue }
      let current = rows[index]
      let updated = current.updatingRates(
        rateDownload: patch.rateDownload,
        rateUpload: patch.rateUpload,
        percentDone: patch.percentDone,
        peersConnected: patch.peersConnected
      )
      guard
        updated.summary.rateDownload != current.summary.rateDownload
          || updated.summary.rateUpload != current.summary.rateUpload
          || updated.summary.percentDone != current.summary.percentDone
          || updated.summary.peersConnected != current.summary.peersConnected
      else { continue }
      if !current.summary.isActive && updated.summary.isActive {
        anyBecameActive = true
      } else if current.summary.isActive && !updated.summary.isActive {
        anyBecameInactive = true
      }
      if current.serverAvailability == .live {
        liveDownDelta =
          liveDownDelta.addingReportingOverflow(
            updated.summary.rateDownload - current.summary.rateDownload
          ).partialValue
        liveUpDelta =
          liveUpDelta.addingReportingOverflow(
            updated.summary.rateUpload - current.summary.rateUpload
          ).partialValue
      }
      rows[index] = updated
      changed.append(patch.rowID)
    }
    guard !changed.isEmpty else { return ([], false, false) }
    if liveDownDelta != 0 || liveUpDelta != 0 {
      let c = availabilityCounts
      let nextDown = max(0, c.liveDownloadSpeed.addingReportingOverflow(liveDownDelta).partialValue)
      let nextUp = max(0, c.liveUploadSpeed.addingReportingOverflow(liveUpDelta).partialValue)
      availabilityCounts = FleetBrowserAvailabilityCounts(
        liveCount: c.liveCount,
        staleCount: c.staleCount,
        connectingCount: c.connectingCount,
        disconnectedCount: c.disconnectedCount,
        unmonitoredCount: c.unmonitoredCount,
        liveDownloadSpeed: nextDown,
        liveUploadSpeed: nextUp,
        liveActiveTorrentCount: c.liveActiveTorrentCount,
        liveTotalTorrentCount: c.liveTotalTorrentCount,
        liveErrorTorrentCount: c.liveErrorTorrentCount,
        unsafeLiveServerCount: c.unsafeLiveServerCount
      )
    }
    return (changed, anyBecameActive, anyBecameInactive)
  }

  /// Applies volatile rate patches in a single pass with zero quadratic copies.
  public func updatingRates(_ patches: [FleetBrowserRatePatch]) -> (
    dataset: FleetBrowserDataset,
    changedIDs: [FleetRowID]
  ) {
    guard !patches.isEmpty else { return (self, []) }
    var nextDataset = self
    let result = nextDataset.applyRatePatchesWithActivity(patches)
    guard !result.changedIDs.isEmpty else { return (self, []) }
    return (nextDataset, result.changedIDs)
  }
}

/// Stateless, cancellable, off-main-actor engine for building, filtering, and sorting fleet rows.
public enum FleetBrowserEngine: Sendable {
  /// Builds an indexed `FleetBrowserDataset` from server inputs without fetching file lists.
  public static func buildDataset(
    from inputs: [FleetBrowserServerInput],
    hitAndRunPolicy: HitAndRunPolicy = .init(),
    trackerProfiles: [TrackerProfile] = [],
    locale: Locale = .current
  ) -> FleetBrowserDataset? {
    guard !Task.isCancelled else { return nil }
    let counts = FleetBrowserAvailabilityCounts.compute(from: inputs)

    // First pass: count distinct servers sharing each canonical infohash (never fallback IDs).
    var serversByCanonicalHash: [TorrentID: Set<UUID>] = [:]
    var totalSummaryCount = 0
    for input in inputs {
      guard input.availability == .live || input.availability == .stale else { continue }
      let summaries = input.snapshot.torrentSummaries
      totalSummaryCount += summaries.count
      for summary in summaries where summary.id.isCanonicalInfoHash {
        serversByCanonicalHash[summary.id, default: []].insert(input.snapshot.id)
      }
    }

    var rows: [FleetBrowserRow] = []
    var rowIndexByID: [FleetRowID: Int] = [:]
    var haystacks: [String] = []
    rows.reserveCapacity(totalSummaryCount)
    rowIndexByID.reserveCapacity(totalSummaryCount)
    haystacks.reserveCapacity(totalSummaryCount)

    var trackerSet = Set<String>()
    var hasNoTracker = false
    var hasUnknownTracker = false
    var labelSet = Set<String>()
    var hasNoLabel = false
    var categorySet = Set<String>()
    var hasUncategorized = false
    var hasUnknownCategory = false
    var directorySet = Set<String>()
    var hasUnknownDirectory = false
    var hasUnknownHitAndRun = false
    var sameHashRowCount = 0

    var scanned = 0
    for input in inputs {
      guard input.availability == .live || input.availability == .stale else { continue }
      let snapshot = input.snapshot
      let serverID = snapshot.id
      let serverName = snapshot.profileName
      let serverEngine = snapshot.engine
      let availability = input.availability
      let generation = input.connectionGeneration
      let token = input.connectionToken

      // Pre-count occurrences per TorrentID so duplicate hashes keep stable disambiguators.
      var totalCountByTorrentID: [TorrentID: Int] = [:]
      for summary in snapshot.torrentSummaries {
        totalCountByTorrentID[summary.id, default: 0] += 1
      }
      var seenCountByTorrentID: [TorrentID: Int] = [:]
      var assignedRowIDs = Set<FleetRowID>()

      for summary in snapshot.torrentSummaries {
        if scanned & 1023 == 0 && Task.isCancelled { return nil }
        scanned &+= 1

        let occurrence = seenCountByTorrentID[summary.id, default: 0]
        seenCountByTorrentID[summary.id] = occurrence + 1

        var disambiguator: Int?
        if summary.id.isFallbackTransmissionID {
          disambiguator = summary.transmissionID ?? summary.id.fallbackTransmissionID
        } else if totalCountByTorrentID[summary.id, default: 0] > 1 {
          disambiguator = summary.transmissionID ?? occurrence
        }

        var rowID = FleetRowID(
          serverID: serverID,
          connectionGeneration: generation,
          torrentID: summary.id,
          disambiguator: disambiguator
        )
        if assignedRowIDs.contains(rowID) {
          var fallbackIndex = occurrence
          repeat {
            fallbackIndex += 1
            rowID = FleetRowID(
              serverID: serverID,
              connectionGeneration: generation,
              torrentID: summary.id,
              disambiguator: fallbackIndex
            )
          } while assignedRowIDs.contains(rowID)
        }
        assignedRowIDs.insert(rowID)

        let hrState = FleetHitAndRunEvaluator.evaluate(
          summary: summary,
          policy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles
        )
        let sameHashCount: Int
        if summary.id.isCanonicalInfoHash {
          sameHashCount = serversByCanonicalHash[summary.id]?.count ?? 1
        } else {
          sameHashCount = 0
        }
        if sameHashCount >= 2 {
          sameHashRowCount += 1
        }

        // Update facet sets.
        if !summary.hasTrackerEvidence {
          hasUnknownTracker = true
        } else if summary.allTrackerHosts.isEmpty {
          hasNoTracker = true
        } else {
          for host in summary.allTrackerHosts {
            trackerSet.insert(host)
          }
        }

        if summary.labels.isEmpty {
          hasNoLabel = true
        } else {
          for label in summary.labels {
            labelSet.insert(label)
          }
        }

        if !summary.hasCategoryEvidence {
          hasUnknownCategory = true
        } else if let category = summary.category {
          categorySet.insert(category)
        } else {
          hasUncategorized = true
        }

        if let dir = summary.downloadDir {
          directorySet.insert(dir)
        } else {
          hasUnknownDirectory = true
        }

        if hrState == .unknown {
          hasUnknownHitAndRun = true
        }

        let row = FleetBrowserRow(
          id: rowID,
          serverID: serverID,
          serverName: serverName,
          serverEngine: serverEngine,
          serverAvailability: availability,
          connectionToken: token,
          connectionGeneration: generation,
          summary: summary,
          hitAndRunState: hrState,
          sameHashServerCount: sameHashCount
        )
        let haystack = buildFoldedHaystack(row: row, locale: locale)
        rowIndexByID[rowID] = rows.count
        rows.append(row)
        haystacks.append(haystack)
      }
    }

    guard !Task.isCancelled else { return nil }
    let facets = FleetBrowserFacets(
      trackers: trackerSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending },
      hasNoTracker: hasNoTracker,
      hasUnknownTracker: hasUnknownTracker,
      labels: labelSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending },
      hasNoLabel: hasNoLabel,
      categories: categorySet.sorted {
        $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
      },
      hasUncategorized: hasUncategorized,
      hasUnknownCategory: hasUnknownCategory,
      directories: directorySet.sorted {
        $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
      },
      hasUnknownDirectory: hasUnknownDirectory,
      hasUnknownHitAndRun: hasUnknownHitAndRun,
      sameHashRowCount: sameHashRowCount
    )

    return FleetBrowserDataset(
      rows: rows,
      rowIndexByID: rowIndexByID,
      foldedHaystacks: haystacks,
      facets: facets,
      availabilityCounts: counts,
      localeIdentifier: locale.identifier
    )
  }

  /// Filters and sorts `dataset` according to `filter`, supporting cooperative task cancellation.
  public static func filterAndSort(
    dataset: FleetBrowserDataset,
    filter: FleetBrowserFilter,
    locale: Locale? = nil
  ) -> [FleetBrowserRow]? {
    guard !Task.isCancelled else { return nil }
    let resolvedLocale = locale ?? Locale(identifier: dataset.localeIdentifier)
    let tokens = filter.query
      .components(separatedBy: .whitespacesAndNewlines)
      .map {
        FleetSearchEngine.fold(
          $0.trimmingCharacters(in: .whitespacesAndNewlines), locale: resolvedLocale)
      }
      .filter { !$0.isEmpty }

    var matchedIndices: [Int] = []
    matchedIndices.reserveCapacity(
      filter.hasActiveFilters ? min(dataset.rows.count, 512) : dataset.rows.count)

    for index in dataset.rows.indices {
      if index & 1023 == 0 && Task.isCancelled { return nil }
      let row = dataset.rows[index]
      if !matches(
        row: row, haystack: dataset.foldedHaystacks[index], filter: filter, tokens: tokens)
      {
        continue
      }
      matchedIndices.append(index)
    }

    guard !Task.isCancelled else { return nil }
    matchedIndices.sort { lhsIndex, rhsIndex in
      compareRows(
        dataset.rows[lhsIndex],
        dataset.rows[rhsIndex],
        column: filter.sortColumn,
        ascending: filter.sortAscending
      )
    }
    guard !Task.isCancelled else { return nil }
    return matchedIndices.map { dataset.rows[$0] }
  }

  /// Prunes selection entries whose server/generation disappeared or fallback task name changed.
  public static func pruneSelection(
    _ selection: Set<FleetRowID>,
    fallbackNames: [FleetRowID: String],
    dataset: FleetBrowserDataset
  ) -> (selection: Set<FleetRowID>, fallbackNames: [FleetRowID: String]) {
    guard !selection.isEmpty else { return ([], [:]) }
    var kept = Set<FleetRowID>()
    var keptNames: [FleetRowID: String] = [:]
    for rowID in selection {
      guard let index = dataset.rowIndexByID[rowID] else { continue }
      let row = dataset.rows[index]
      if row.isFallbackID {
        if let expectedName = fallbackNames[rowID], expectedName != row.summary.name {
          // Numeric fallback ID was reused for a different task; drop selection.
          continue
        }
        keptNames[rowID] = row.summary.name
      }
      kept.insert(rowID)
    }
    return (kept, keptNames)
  }

  private static func buildFoldedHaystack(row: FleetBrowserRow, locale: Locale) -> String {
    let summary = row.summary
    var raw = summary.name
    raw.append("\u{1F}")
    raw.append(row.serverName)
    if let primary = summary.primaryTrackerHost {
      raw.append("\u{1F}")
      raw.append(primary)
    }
    for host in summary.allTrackerHosts where host != summary.primaryTrackerHost {
      raw.append("\u{1F}")
      raw.append(host)
    }
    for label in summary.labels {
      raw.append("\u{1F}")
      raw.append(label)
    }
    if let category = summary.category {
      raw.append("\u{1F}")
      raw.append(category)
    }
    if let dir = summary.downloadDir {
      raw.append("\u{1F}")
      raw.append(dir)
    }
    if let error = summary.redactedErrorMessage {
      raw.append("\u{1F}")
      raw.append(error)
    }
    if summary.id.isCanonicalInfoHash {
      raw.append("\u{1F}")
      raw.append(summary.id.rawValue)
    }
    let langID = locale.language.languageCode?.identifier ?? ""
    if langID != "tr", langID != "az", raw.utf8.allSatisfy({ $0 < 128 }) {
      return raw.lowercased()
    }
    return FleetSearchEngine.fold(raw, locale: locale)
  }

  private static func matches(
    row: FleetBrowserRow,
    haystack: String,
    filter: FleetBrowserFilter,
    tokens: [String]
  ) -> Bool {
    if let serverID = filter.serverID, row.serverID != serverID { return false }
    if filter.errorsOnly && !row.summary.hasError { return false }
    if filter.sameHashOnly && !row.isSameHashAcrossServers { return false }
    if !filter.activity.matches(row.summary) { return false }
    if !filter.hitAndRun.matches(row.hitAndRunState) { return false }

    switch filter.tracker {
    case .any:
      break
    case .unknown:
      if row.summary.hasTrackerEvidence { return false }
    case .none:
      if !row.summary.hasTrackerEvidence || !row.summary.allTrackerHosts.isEmpty { return false }
    case .value(let target):
      if !row.summary.allTrackerHosts.contains(where: {
        $0.caseInsensitiveCompare(target) == .orderedSame
      }) {
        return false
      }
    }

    switch filter.label {
    case .any:
      break
    case .unknown:
      // Labels always arrive as a normalized array; unknown only applies if not applicable.
      return false
    case .none:
      if !row.summary.labels.isEmpty { return false }
    case .value(let target):
      if !row.summary.labels.contains(where: {
        $0.caseInsensitiveCompare(target) == .orderedSame
      }) {
        return false
      }
    }

    switch filter.category {
    case .any:
      break
    case .unknown:
      if row.summary.hasCategoryEvidence { return false }
    case .none:
      if !row.summary.hasCategoryEvidence || row.summary.category != nil { return false }
    case .value(let target):
      guard let category = row.summary.category,
        category.caseInsensitiveCompare(target) == .orderedSame
      else { return false }
    }

    switch filter.directory {
    case .any:
      break
    case .unknown:
      if row.summary.downloadDir != nil { return false }
    case .none:
      if row.summary.downloadDir != nil { return false }
    case .value(let target):
      guard let dir = row.summary.downloadDir, dir == target else { return false }
    }

    for token in tokens {
      if !haystack.contains(token) {
        return false
      }
    }
    return true
  }

  private static func compareRows(
    _ lhs: FleetBrowserRow,
    _ rhs: FleetBrowserRow,
    column: FleetBrowserSortColumn,
    ascending: Bool
  ) -> Bool {
    let result: ComparisonResult
    switch column {
    case .name:
      result = lhs.summary.name.localizedStandardCompare(rhs.summary.name)
    case .server:
      result = lhs.serverName.localizedStandardCompare(rhs.serverName)
    case .size:
      result = compareComparable(lhs.summary.totalSize, rhs.summary.totalSize)
    case .progress:
      result = compareComparable(lhs.summary.percentDone, rhs.summary.percentDone)
    case .status:
      result = compareComparable(statusSortRank(lhs.summary), statusSortRank(rhs.summary))
    case .downloadSpeed:
      result = compareComparable(lhs.summary.rateDownload, rhs.summary.rateDownload)
    case .uploadSpeed:
      result = compareComparable(lhs.summary.rateUpload, rhs.summary.rateUpload)
    case .ratio:
      return compareOptional(
        normalizeRatio(lhs.summary.uploadRatio),
        normalizeRatio(rhs.summary.uploadRatio),
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .seedingTime:
      return compareOptional(
        lhs.summary.secondsSeeding,
        rhs.summary.secondsSeeding,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .uploaded:
      return compareOptional(
        lhs.summary.uploadedEver,
        rhs.summary.uploadedEver,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .peers:
      return compareOptional(
        lhs.summary.peersConnected,
        rhs.summary.peersConnected,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .tracker:
      return compareOptionalString(
        lhs.summary.primaryTrackerHost,
        rhs.summary.primaryTrackerHost,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .category:
      return compareOptionalString(
        lhs.summary.category,
        rhs.summary.category,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .directory:
      return compareOptionalString(
        lhs.summary.downloadDir,
        rhs.summary.downloadDir,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .addedDate:
      return compareOptional(
        lhs.summary.addedDate,
        rhs.summary.addedDate,
        ascending: ascending,
        tieBreak: { lhs.id < rhs.id }
      )
    case .hitAndRun:
      result = compareComparable(lhs.hitAndRunState.sortRank, rhs.hitAndRunState.sortRank)
    case .sameHash:
      result = compareComparable(lhs.sameHashServerCount, rhs.sameHashServerCount)
    }

    if result == .orderedSame {
      return lhs.id < rhs.id
    }
    return ascending ? (result == .orderedAscending) : (result == .orderedDescending)
  }

  private static func compareComparable<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
    if lhs < rhs { return .orderedAscending }
    if lhs > rhs { return .orderedDescending }
    return .orderedSame
  }

  private static func compareOptional<T: Comparable>(
    _ lhs: T?,
    _ rhs: T?,
    ascending: Bool,
    tieBreak: () -> Bool
  ) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
      return tieBreak()
    case (nil, _):
      return false
    case (_, nil):
      return true
    case (let l?, let r?):
      if l == r { return tieBreak() }
      return ascending ? l < r : l > r
    }
  }

  private static func compareOptionalString(
    _ lhs: String?,
    _ rhs: String?,
    ascending: Bool,
    tieBreak: () -> Bool
  ) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
      return tieBreak()
    case (nil, _):
      return false
    case (_, nil):
      return true
    case (let l?, let r?):
      let cmp = l.localizedStandardCompare(r)
      if cmp == .orderedSame { return tieBreak() }
      return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
    }
  }

  private static func normalizeRatio(_ value: Double?) -> Double? {
    guard let value else { return nil }
    if value == -2 || value.isInfinite { return .greatestFiniteMagnitude }
    if value.isNaN { return nil }
    return max(0, value)
  }

  private static func statusSortRank(_ summary: FleetTorrentSummary) -> Int {
    if summary.hasError { return 0 }
    switch summary.status {
    case .download: return 1
    case .downloadWait: return 2
    case .check, .checkWait: return 3
    case .seed: return 4
    case .seedWait: return 5
    case .stopped: return 6
    }
  }
}
