import CryptoKit
import Foundation

/// Data coverage state reported by shared Ask PurePT read-only queries.
public enum AskPurePTCoverage: String, Codable, Equatable, Hashable, Sendable {
  /// All requested servers and required policy metadata were fetched cleanly.
  case complete
  /// Some servers failed or results were truncated due to query limits.
  case partial
  /// Complete observation confirmed zero matching records or servers.
  case empty
  /// Required rules, tracker metadata, or discovery flags are missing or unverified.
  case incomplete
  /// Observation aged past the configured freshness threshold.
  case stale
  /// No usable observation could be obtained for the requested scope.
  case unavailable
}

/// Unit descriptors paired with numeric fields in Ask PurePT query results.
public struct AskPurePTUnits: Codable, Equatable, Hashable, Sendable {
  /// Unit for file, payload, and reclaimable size fields.
  public let bytes: String
  /// Unit for upload and download rate fields.
  public let speed: String
  /// Unit for seeding duration, ETA, and remaining timer fields.
  public let duration: String
  /// Unit for share ratio fields.
  public let ratio: String
  /// Unit for task completion progress fields.
  public let progress: String
  /// Unit for reclaim priority score fields.
  public let score: String

  /// Standard unit identifiers used across all Ask PurePT queries.
  public static let standard = AskPurePTUnits(
    bytes: "bytes",
    speed: "bytes_per_second",
    duration: "seconds",
    ratio: "ratio",
    progress: "fraction_0_to_1",
    score: "score_0_to_100"
  )

  /// Creates a unit descriptor set.
  public init(
    bytes: String = "bytes",
    speed: String = "bytes_per_second",
    duration: String = "seconds",
    ratio: String = "ratio",
    progress: String = "fraction_0_to_1",
    score: String = "score_0_to_100"
  ) {
    self.bytes = bytes
    self.speed = speed
    self.duration = duration
    self.ratio = ratio
    self.progress = progress
    self.score = score
  }
}

/// Opaque navigation handle for opening a native PurePT view from query results.
public struct AskPurePTNavigationReference: Codable, Equatable, Hashable, Sendable {
  /// Native view destination kind encoded in the reference.
  public enum Destination: String, Codable, Equatable, Hashable, Sendable {
    /// Server overview or server switcher view.
    case serverOverview = "server_overview"
    /// Live transfer and safety status view.
    case liveStatus = "live_status"
    /// Filtered task list view.
    case taskList = "task_list"
    /// Single task detail view.
    case taskDetail = "task_detail"
    /// Grouped error diagnostics view.
    case diagnostics = "diagnostics"
    /// Reclaim candidates view.
    case reclaimCandidates = "reclaim_candidates"
    /// PT Safe Mode settings view.
    case safetySettings = "safety_settings"
  }

  /// Deterministic opaque token safe to pass through assistants and shortcuts.
  public let token: String
  /// Native destination represented by this handle.
  public let destination: Destination
  /// Scoped server identifier when targeting a single server.
  public let serverID: UUID?
  /// Canonical task identifier when targeting a specific task on a server.
  public let taskID: String?

  /// Creates a deterministic opaque navigation reference for the given target.
  public init(
    destination: Destination,
    serverID: UUID? = nil,
    taskID: String? = nil
  ) {
    let normalizedTaskID = taskID.map {
      SensitiveTextRedactor.redactSensitiveText($0)
    }
    self.destination = destination
    self.serverID = serverID
    self.taskID = normalizedTaskID
    self.token = Self.makeOpaqueToken(
      destination: destination,
      serverID: serverID,
      taskID: normalizedTaskID
    )
  }

  private static func makeOpaqueToken(
    destination: Destination,
    serverID: UUID?,
    taskID: String?
  ) -> String {
    let serverPart = serverID?.uuidString.lowercased() ?? "none"
    let taskPart = taskID ?? "none"
    let raw = "\(destination.rawValue)|\(serverPart)|\(taskPart)"
    let digest = SHA256.hash(data: Data(raw.utf8))
    let prefix = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    return "purept-ref-v1-\(prefix)"
  }
}

/// Server scope selector validated before any backend fetch occurs.
public enum AskPurePTServerScope: Codable, Equatable, Hashable, Sendable {
  /// Target the currently selected server profile.
  case active
  /// Target a single server profile by UUID.
  case server(UUID)
  /// Target an explicit list of server profile UUIDs.
  case servers([UUID])
  /// Target every authorized server profile.
  case allAuthorized
}

/// Bounded limit constants for Ask PurePT read-only queries.
public enum AskPurePTQueryLimits {
  /// Default maximum returned rows when callers omit a limit.
  public static let defaultLimit = 50
  /// Hard upper bound on returned rows per query.
  public static let maxLimit = 500
  /// Hard upper bound on explicit server IDs in a single multi-server query.
  public static let maxServersPerQuery = 50
  /// Maximum sample tasks retained inside each diagnostic group.
  public static let maxSamplesPerDiagnosticGroup = 5
}

/// Validation errors thrown before Ask PurePT dispatches any backend read.
public enum AskPurePTQueryError: LocalizedError, Equatable, Sendable {
  /// Requested server scope was empty or exceeded server limits.
  case invalidScope(String)
  /// Requested server ID is not permitted by the caller authorization set.
  case unauthorizedServer(UUID)
  /// Filter parameter was unsupported or contained invalid bounds.
  case invalidFilter(String)
  /// Requested result limit fell outside the allowed range.
  case invalidLimit(Int)

  /// Localized error description with sensitive fragments redacted.
  public var errorDescription: String? {
    let raw: String
    switch self {
    case .invalidScope(let detail):
      raw = detail
    case .unauthorizedServer(let serverID):
      raw = "Server \(serverID.uuidString.lowercased()) is outside the authorized scope."
    case .invalidFilter(let detail):
      raw = detail
    case .invalidLimit(let value):
      let max = AskPurePTQueryLimits.maxLimit
      raw = "Limit \(value) is out of range; expected 1...\(max)."
    }
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }
}

/// Redacted descriptor for a server that failed during a multi-server read.
public struct AskPurePTServerFailure: Codable, Equatable, Hashable, Sendable {
  /// Identifier of the server that could not be queried.
  public let serverID: UUID
  /// Redacted display name of the server.
  public let serverName: String
  /// Availability classification explaining the failure.
  public let availability: MobileQueryAvailability
  /// Redacted short diagnostic message.
  public let message: String

  /// Creates a redacted server failure descriptor.
  public init(
    serverID: UUID,
    serverName: String,
    availability: MobileQueryAvailability,
    message: String
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.availability = availability
    self.message = SensitiveTextRedactor.redactSensitiveText(message)
  }
}

/// Envelope returned by every Ask PurePT shared read-only query.
public struct AskPurePTQueryResult<Payload: Codable & Equatable & Sendable>:
  Codable, Equatable, Sendable
{
  /// Aggregate availability and freshness state for this response.
  public let availability: MobileQueryAvailability
  /// Coverage classification distinguishing empty, partial, incomplete, and stale data.
  public let coverage: AskPurePTCoverage
  /// Observation timestamp recorded for this result.
  public let observedAt: Date
  /// Total items matching the query before applying the limit.
  public let matchedCount: Int
  /// Number of items actually returned in this payload.
  public let returnedCount: Int
  /// True when matching items exceeded the returned count.
  public let truncated: Bool
  /// Unit descriptors for numeric fields inside the payload.
  public let units: AskPurePTUnits
  /// Opaque reference for opening the corresponding native view.
  public let navigationRef: AskPurePTNavigationReference
  /// Per-server failures observed while answering a multi-server query.
  public let serverFailures: [AskPurePTServerFailure]
  /// Typed redacted query payload.
  public let payload: Payload

  /// Creates a query result envelope.
  public init(
    availability: MobileQueryAvailability,
    coverage: AskPurePTCoverage,
    observedAt: Date,
    matchedCount: Int,
    returnedCount: Int,
    truncated: Bool,
    units: AskPurePTUnits = .standard,
    navigationRef: AskPurePTNavigationReference,
    serverFailures: [AskPurePTServerFailure] = [],
    payload: Payload
  ) {
    self.availability = availability
    self.coverage = coverage
    self.observedAt = observedAt
    self.matchedCount = max(0, matchedCount)
    self.returnedCount = max(0, returnedCount)
    self.truncated = truncated
    self.units = units
    self.navigationRef = navigationRef
    self.serverFailures = serverFailures
    self.payload = payload
  }
}

/// Redacted summary of an authorized server profile.
public struct AskPurePTServerSummary: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted display name of the server.
  public let name: String
  /// Backend engine kind for this server.
  public let engine: EngineKind
  /// Redacted host and port address.
  public let address: String
  /// Whether HTTPS transport is enabled.
  public let useHTTPS: Bool
  /// Whether the host points to local loopback.
  public let isLocal: Bool
  /// Whether this server is the active selection.
  public let isActive: Bool
  /// Whether background fleet monitoring is enabled.
  public let fleetMonitoringEnabled: Bool
  /// Opaque reference for opening this server in the app.
  public let navigationRef: AskPurePTNavigationReference

  /// Creates a redacted server summary.
  public init(
    serverID: UUID,
    name: String,
    engine: EngineKind,
    address: String,
    useHTTPS: Bool,
    isLocal: Bool,
    isActive: Bool,
    fleetMonitoringEnabled: Bool,
    navigationRef: AskPurePTNavigationReference
  ) {
    self.serverID = serverID
    self.name = SensitiveTextRedactor.redactSensitiveText(name)
    self.engine = engine
    self.address = SensitiveTextRedactor.redactSensitiveText(address)
    self.useHTTPS = useHTTPS
    self.isLocal = isLocal
    self.isActive = isActive
    self.fleetMonitoringEnabled = fleetMonitoringEnabled
    self.navigationRef = navigationRef
  }
}

/// Live transfer, safety, and policy summary for a single server.
public struct AskPurePTServerLiveStatus: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Backend engine kind.
  public let engine: EngineKind
  /// Per-server availability state.
  public let availability: MobileQueryAvailability
  /// Timestamp when this server snapshot was observed.
  public let observedAt: Date
  /// Fail-closed PT Safe Mode status derived from local policy and session flags.
  public let ptSafetyStatus: MobilePTSafetyStatus
  /// Names of explicitly enabled unsafe peer discovery protocols.
  public let unsafeProtocols: [String]
  /// Reported DHT flag state when known.
  public let dhtState: PeerDiscoveryFlagState?
  /// Reported PEX flag state when known.
  public let pexState: PeerDiscoveryFlagState?
  /// Reported LPD or LSD flag state when known.
  public let lpdState: PeerDiscoveryFlagState?
  /// Whether Turtle Mode is enabled.
  public let isTurtleModeEnabled: Bool
  /// Configured Turtle Mode download limit in KB per second.
  public let altSpeedDownKBps: Int
  /// Configured Turtle Mode upload limit in KB per second.
  public let altSpeedUpKBps: Int
  /// Aggregate upload rate in bytes per second.
  public let uploadSpeedBytesPerSecond: Int64
  /// Aggregate download rate in bytes per second.
  public let downloadSpeedBytesPerSecond: Int64
  /// Active task count at observation time.
  public let activeTaskCount: Int
  /// Seeding or queued-to-seed task count.
  public let seedingTaskCount: Int
  /// Paused task count.
  public let pausedTaskCount: Int
  /// Total task count.
  public let totalTaskCount: Int
  /// Count of tasks reporting errors.
  public let errorTaskCount: Int
  /// Whether active local H&R rules were known and evaluable.
  public let hitAndRunRuleStatus: MobileHitAndRunRuleStatus
  /// Count of H&R-protected tasks, or nil when rules are unknown or incomplete.
  public let protectedHitAndRunCount: Int?
  /// Closest H&R countdown timers sorted by remaining time.
  public let topHitAndRunTimers: [WidgetHitAndRunTimer]
  /// Opaque reference for opening live status on this server.
  public let navigationRef: AskPurePTNavigationReference
}

/// Validated filter options for shared Ask PurePT task queries.
public struct AskPurePTTaskFilter: Codable, Equatable, Sendable {
  /// Normalized tracker host substring or exact filter.
  public let tracker: String?
  /// Optional status filter matching automation status names.
  public let status: String?
  /// Optional error presence filter.
  public let hasError: Bool?
  /// Optional H&R status filter.
  public let hitAndRunStatus: String?
  /// Optional minimum total size in bytes.
  public let minSizeBytes: Int64?
  /// Optional maximum total size in bytes.
  public let maxSizeBytes: Int64?
  /// Optional case-insensitive search term across name, label, host, or ID.
  public let search: String?
  /// Maximum number of tasks to return across the scoped servers.
  public let limit: Int

  /// Creates a task filter without silently clamping invalid limits.
  public init(
    tracker: String? = nil,
    status: String? = nil,
    hasError: Bool? = nil,
    hitAndRunStatus: String? = nil,
    minSizeBytes: Int64? = nil,
    maxSizeBytes: Int64? = nil,
    search: String? = nil,
    limit: Int = AskPurePTQueryLimits.defaultLimit
  ) {
    self.tracker = tracker
    self.status = status
    self.hasError = hasError
    self.hitAndRunStatus = hitAndRunStatus
    self.minSizeBytes = minSizeBytes
    self.maxSizeBytes = maxSizeBytes
    self.search = search
    self.limit = limit
  }
}

/// Redacted task row scoped to a server so colliding task IDs remain distinct.
public struct AskPurePTTaskItem: Codable, Equatable, Sendable {
  /// Server profile identifier owning this task.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Backend engine kind.
  public let engine: EngineKind
  /// Unique composite identifier combining server ID and task ID.
  public let compositeTaskKey: String
  /// Canonical task identifier on its server.
  public let torrentID: String
  /// Redacted task name.
  public let name: String
  /// Normalized task status tag.
  public let status: String
  /// Completion fraction between 0 and 1.
  public let progress: Double
  /// Total size in bytes.
  public let totalSizeBytes: Int64
  /// Current upload rate in bytes per second.
  public let uploadRateBytesPerSecond: Int64
  /// Current download rate in bytes per second.
  public let downloadRateBytesPerSecond: Int64
  /// Finite share ratio, or 0 when infinite.
  public let uploadRatio: Double
  /// True when upload ratio is infinite.
  public let isInfiniteRatio: Bool
  /// Cumulative seeding time in seconds.
  public let secondsSeeding: Int64
  /// Estimated remaining seconds, or -1 when unavailable.
  public let etaSeconds: Int64
  /// Normalized tracker hosts without scheme, path, or passkeys.
  public let trackerHosts: [String]
  /// Redacted task labels.
  public let labels: [String]
  /// Whether the task reports an error.
  public let hasError: Bool
  /// Redacted error message, if present.
  public let errorMessage: String?
  /// Whether local H&R rules were known and evaluable for this task.
  public let hitAndRunRuleStatus: MobileHitAndRunRuleStatus
  /// Evaluated H&R status, or nil when rules are missing or incomplete.
  public let hitAndRunStatus: String?
  /// Whether H&R protection applies, or nil when rules are missing or incomplete.
  public let isHitAndRunProtected: Bool?
  /// Redacted remaining H&R summary, or nil when rules are unknown.
  public let hitAndRunRemainingSummary: String?
  /// Whether the BitTorrent private flag is set when privacy is known.
  public let isPrivate: Bool
  /// True when the backend did not supply an authoritative private flag.
  public let isPrivateUnknown: Bool
  /// Opaque reference uniquely identifying this task on its server.
  public let navigationRef: AskPurePTNavigationReference
}

/// Sample task entry attached to a grouped diagnostic bucket.
public struct AskPurePTDiagnosticSample: Codable, Equatable, Sendable {
  /// Server profile identifier owning this task.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Unique composite identifier combining server ID and task ID.
  public let compositeTaskKey: String
  /// Canonical task identifier on its server.
  public let torrentID: String
  /// Redacted task name.
  public let torrentName: String
  /// Normalized tracker hosts.
  public let trackerHosts: [String]
  /// Passkey-redacted error message.
  public let redactedErrorMessage: String
  /// Opaque reference uniquely identifying this task on its server.
  public let navigationRef: AskPurePTNavigationReference
}

/// Error diagnostic group aggregating matching tasks across scoped servers.
public struct AskPurePTDiagnosticGroup: Codable, Equatable, Sendable {
  /// Deterministic key identifying this diagnostic bucket.
  public let groupKey: String
  /// Matched tracker error dictionary entry ID, if recognized.
  public let matchedEntryID: String?
  /// Semantic error category, if recognized.
  public let category: String?
  /// Localized diagnosis title.
  public let title: String
  /// Localized explanation, if recognized.
  public let explanation: String?
  /// Localized recommended action, if recognized.
  public let recommendedAction: String?
  /// Total affected tasks across scoped servers in this group.
  public let affectedTaskCount: Int
  /// Distinct server identifiers affected by this group.
  public let affectedServerIDs: [UUID]
  /// Bounded sample tasks belonging to this group.
  public let sampleTasks: [AskPurePTDiagnosticSample]
  /// Opaque reference for opening diagnostics in the app.
  public let navigationRef: AskPurePTNavigationReference
}

/// Redacted reclaim candidate scoped to a specific server.
public struct AskPurePTReclaimCandidateItem: Codable, Equatable, Sendable {
  /// Server profile identifier owning this candidate.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Unique composite identifier combining server ID and task ID.
  public let compositeTaskKey: String
  /// Canonical task identifier on its server.
  public let torrentID: String
  /// Redacted task name.
  public let torrentName: String
  /// Normalized primary tracker host, if available.
  public let trackerHost: String?
  /// Completed payload bytes reclaimable.
  public let reclaimableBytes: Int64
  /// Days since last activity, if known.
  public let inactiveDays: Double?
  /// Best tracker seeder count, if known.
  public let seederCount: Int?
  /// Finite share ratio, or 0 when infinite.
  public let ratio: Double
  /// True when upload ratio is infinite.
  public let isInfiniteRatio: Bool
  /// Composite priority score between 0 and 100.
  public let score: Double
  /// Number of cross-seed siblings sharing the payload group.
  public let crossSeedSiblingCount: Int
  /// True when any cross-seed sibling is protected by H&R rules.
  public let hasProtectedCrossSeedSibling: Bool
  /// Opaque reference uniquely identifying this task on its server.
  public let navigationRef: AskPurePTNavigationReference
}

/// Aggregated reclaim candidate payload across scoped servers.
public struct AskPurePTReclaimPayload: Codable, Equatable, Sendable {
  /// Whether local H&R rules were known and complete for all evaluated servers.
  public let hitAndRunRuleStatus: MobileHitAndRunRuleStatus
  /// Deduplicated total reclaimable bytes, or nil when rules are unknown or incomplete.
  public let totalReclaimableBytes: Int64?
  /// Count of tasks locked out by H&R rules, or nil when unknown.
  public let lockedHitAndRunCount: Int?
  /// Bytes locked out by H&R rules, or nil when unknown.
  public let lockedHitAndRunBytes: Int64?
  /// Ranked redacted reclaim candidates bounded by query limit.
  public let candidates: [AskPurePTReclaimCandidateItem]
}

/// Shared strictly read-only query service backing Ask PurePT across platforms.
public struct AskPurePTQueryService: Sendable {
  private let store: PurePTStore
  private let automationService: PurePTAutomationService
  private let authorizedServerIDs: Set<UUID>?
  private let requestTimeout: TimeInterval
  private let staleThreshold: TimeInterval
  private let errorDictionary: TrackerErrorDictionary
  private let nowProvider: @Sendable () -> Date

  /// Creates a read-only Ask PurePT query service backed by existing automation helpers.
  public init(
    store: PurePTStore,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend = {
      TorrentBackendFactory.makeBackend(profile: $0)
    },
    errorDictionary: TrackerErrorDictionary = .shared,
    authorizedServerIDs: Set<UUID>? = nil,
    requestTimeout: TimeInterval = 10,
    staleThreshold: TimeInterval = RemoteTransferBrowser.defaultStaleThreshold,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.store = store
    self.automationService = PurePTAutomationService(
      store: store,
      backendFactory: backendFactory,
      errorDictionary: errorDictionary,
      nowProvider: nowProvider
    )
    self.authorizedServerIDs = authorizedServerIDs
    self.errorDictionary = errorDictionary
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0 ? requestTimeout : 10
    self.staleThreshold =
      staleThreshold.isFinite && staleThreshold > 0
      ? staleThreshold
      : RemoteTransferBrowser.defaultStaleThreshold
    self.nowProvider = nowProvider
  }

  private init(
    store: PurePTStore,
    automationService: PurePTAutomationService,
    authorizedServerIDs: Set<UUID>?,
    requestTimeout: TimeInterval,
    staleThreshold: TimeInterval,
    errorDictionary: TrackerErrorDictionary,
    nowProvider: @escaping @Sendable () -> Date
  ) {
    self.store = store
    self.automationService = automationService
    self.authorizedServerIDs = authorizedServerIDs
    self.requestTimeout = requestTimeout
    self.staleThreshold = staleThreshold
    self.errorDictionary = errorDictionary
    self.nowProvider = nowProvider
  }

  /// Returns a copy of this service restricted to the given authorized server identifiers.
  func withAuthorizedServerIDs(_ serverIDs: Set<UUID>) -> AskPurePTQueryService {
    let effective: Set<UUID>
    if let existing = authorizedServerIDs {
      effective = existing.intersection(serverIDs)
    } else {
      effective = serverIDs
    }
    return AskPurePTQueryService(
      store: store,
      automationService: automationService,
      authorizedServerIDs: effective,
      requestTimeout: requestTimeout,
      staleThreshold: staleThreshold,
      errorDictionary: errorDictionary,
      nowProvider: nowProvider
    )
  }

  /// Lists authorized server summaries bounded by limit.
  public func listAuthorizedServers(
    scope: AskPurePTServerScope = .allAuthorized,
    limit: Int = AskPurePTQueryLimits.defaultLimit
  ) throws -> AskPurePTQueryResult<[AskPurePTServerSummary]> {
    try Self.validateLimit(limit)
    try validateScope(scope)
    let now = nowProvider()
    let navRef = AskPurePTNavigationReference(destination: .serverOverview)

    switch resolveProfiles(for: scope) {
    case .blocked(let availability):
      return AskPurePTQueryResult(
        availability: availability,
        coverage: availability == .unconfigured ? .empty : .unavailable,
        observedAt: now,
        matchedCount: 0,
        returnedCount: 0,
        truncated: false,
        navigationRef: navRef,
        payload: []
      )
    case .ready(let profiles, let missingIDs, let activeID):
      let matched = profiles.count
      let returned = profiles.prefix(limit).map { profile in
        AskPurePTServerSummary(
          serverID: profile.id,
          name: profile.name,
          engine: profile.engine,
          address: profile.displayAddress,
          useHTTPS: profile.useHTTPS,
          isLocal: profile.isLocal,
          isActive: profile.id == activeID,
          fleetMonitoringEnabled: profile.fleetMonitoringEnabled,
          navigationRef: AskPurePTNavigationReference(
            destination: .serverOverview,
            serverID: profile.id
          )
        )
      }
      let failures = missingIDs.map { Self.makeMissingServerFailure(id: $0) }
      let truncated = matched > returned.count
      let coverage: AskPurePTCoverage
      let availability: MobileQueryAvailability
      if matched == 0 && !failures.isEmpty {
        coverage = .unavailable
        availability = .configurationUnavailable
      } else if matched == 0 {
        coverage = .empty
        availability = .empty
      } else if truncated || !failures.isEmpty {
        coverage = .partial
        availability = .live
      } else {
        coverage = .complete
        availability = .live
      }
      return AskPurePTQueryResult(
        availability: availability,
        coverage: coverage,
        observedAt: now,
        matchedCount: matched,
        returnedCount: returned.count,
        truncated: truncated,
        navigationRef: navRef,
        serverFailures: failures,
        payload: returned
      )
    }
  }

  /// Queries live status, PT safety flags, and H&R counts for scoped servers.
  public func getLiveStatus(
    scope: AskPurePTServerScope = .active,
    limit: Int = AskPurePTQueryLimits.defaultLimit
  ) async throws -> AskPurePTQueryResult<[AskPurePTServerLiveStatus]> {
    try Self.validateLimit(limit)
    try validateScope(scope)
    let now = nowProvider()
    let navRef = Self.navigationRef(for: .liveStatus, scope: scope)

    switch resolveProfiles(for: scope) {
    case .blocked(let availability):
      return AskPurePTQueryResult(
        availability: availability,
        coverage: availability == .unconfigured ? .empty : .unavailable,
        observedAt: now,
        matchedCount: 0,
        returnedCount: 0,
        truncated: false,
        navigationRef: navRef,
        payload: []
      )
    case .ready(let profiles, let missingIDs, _):
      let policySnapshot = loadPolicySnapshot()
      let policyEnabled = store.isPTSafeModeEnabled()
      var serverObservations: [(observedAt: Date, isEvaluable: Bool)] = []
      var statuses: [AskPurePTServerLiveStatus] = []
      var failures: [AskPurePTServerFailure] = missingIDs.map {
        Self.makeMissingServerFailure(id: $0)
      }
      var hasIncomplete = false
      var earliestObservedAt = now
      var didObserve = false
      let fetchRules: (HitAndRunPolicy, [TrackerProfile]) =
        policySnapshot.map { ($0.policy, $0.profiles) }
        ?? (HitAndRunPolicy(isEnabled: false), [])

      for profile in profiles {
        let observation = NetworkErrorObservation.Box()
        do {
          let resolvedBackend = await automationService.backend(for: profile)
          let snapshot = try await performQuery(for: profile, observation: observation) {
            try await automationService.getStatusSnapshot(
              for: profile,
              timeout: requestTimeout,
              rules: fetchRules
            )
          }
          let assessment = PTSafeModeEvaluator.evaluate(
            session: snapshot.sessionConfig,
            capabilities: resolvedBackend.capabilities,
            engine: profile.engine,
            policyEnabled: policyEnabled,
            checkedAt: snapshot.observedAt
          )
          let safetyStatus = Self.mapSafetyStatus(assessment.state)
          let dhtState = assessment.protocols.first(where: { $0.protocolKind == .dht })?.state
          let pexState = assessment.protocols.first(where: { $0.protocolKind == .pex })?.state
          let lpdState = assessment.protocols.first(where: { $0.protocolKind == .lpd })?.state
          let unsafeProtocols = assessment.protocols
            .filter { $0.state == .enabled }
            .map(\.protocolKind.shortName)

          let rulesCurrent = policySnapshot != nil && loadPolicySnapshot() == policySnapshot
          let incompleteTrackers =
            policySnapshot.map {
              Self.hasIncompleteTrackerMetadata(
                torrents: snapshot.torrents,
                policy: $0.policy,
                trackerProfiles: $0.profiles
              )
            } ?? true
          let incompleteHitAndRunTelemetry =
            policySnapshot.map {
              Self.hasIncompleteHitAndRunTelemetry(
                torrents: snapshot.torrents,
                policy: $0.policy,
                trackerProfiles: $0.profiles
              )
            } ?? false

          let hnrRuleStatus: MobileHitAndRunRuleStatus
          let protectedCount: Int?
          if let policySnapshot, policySnapshot.hasActiveRules, rulesCurrent,
            !incompleteTrackers, !incompleteHitAndRunTelemetry
          {
            hnrRuleStatus = .configured
            protectedCount = snapshot.report.protectedHitAndRunCount
          } else {
            hnrRuleStatus = .unknown
            protectedCount = nil
            hasIncomplete = true
          }
          if safetyStatus == .unavailable {
            hasIncomplete = true
          }

          let isEvaluable = safetyStatus != .unavailable && hnrRuleStatus == .configured
          serverObservations.append((observedAt: snapshot.observedAt, isEvaluable: isEvaluable))
          let perServerAvailability: MobileQueryAvailability
          if safetyStatus == .unavailable || hnrRuleStatus == .unknown {
            perServerAvailability = .unknown
          } else if snapshot.report.totalTorrentCount == 0 {
            perServerAvailability = .empty
          } else {
            perServerAvailability = .live
          }

          if !didObserve || snapshot.observedAt < earliestObservedAt {
            earliestObservedAt = snapshot.observedAt
            didObserve = true
          }

          statuses.append(
            AskPurePTServerLiveStatus(
              serverID: profile.id,
              serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
              engine: profile.engine,
              availability: perServerAvailability,
              observedAt: snapshot.observedAt,
              ptSafetyStatus: safetyStatus,
              unsafeProtocols: unsafeProtocols,
              dhtState: dhtState,
              pexState: pexState,
              lpdState: lpdState,
              isTurtleModeEnabled: snapshot.report.isTurtleModeEnabled,
              altSpeedDownKBps: snapshot.report.altSpeedDownKBps,
              altSpeedUpKBps: snapshot.report.altSpeedUpKBps,
              uploadSpeedBytesPerSecond: snapshot.report.uploadSpeedBytesPerSecond,
              downloadSpeedBytesPerSecond: snapshot.report.downloadSpeedBytesPerSecond,
              activeTaskCount: snapshot.report.activeTorrentCount,
              seedingTaskCount: snapshot.report.seedingTorrentCount,
              pausedTaskCount: snapshot.report.pausedTorrentCount,
              totalTaskCount: snapshot.report.totalTorrentCount,
              errorTaskCount: snapshot.report.errorTorrentCount,
              hitAndRunRuleStatus: hnrRuleStatus,
              protectedHitAndRunCount: protectedCount,
              topHitAndRunTimers: hnrRuleStatus == .configured
                ? snapshot.report.topHitAndRunTimers : [],
              navigationRef: AskPurePTNavigationReference(
                destination: .liveStatus,
                serverID: profile.id
              )
            )
          )
        } catch {
          if error is CancellationError || Task.isCancelled {
            throw CancellationError()
          }
          let failureKind = MobileReadOnlyQueryService.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
          failures.append(
            AskPurePTServerFailure(
              serverID: profile.id,
              serverName: profile.name,
              availability: failureKind,
              message: error.localizedDescription
            )
          )
        }
      }

      let evaluationNow = nowProvider()
      let hasStale =
        didObserve
        && Self.isObservationStale(
          earliestObservedAt,
          now: evaluationNow,
          staleThreshold: staleThreshold
        )
      let usableCount = serverObservations.filter {
        $0.isEvaluable
          && !Self.isObservationStale(
            $0.observedAt,
            now: evaluationNow,
            staleThreshold: staleThreshold
          )
      }.count
      let matched = statuses.count
      let returned = Array(statuses.prefix(limit))
      let truncated = matched > returned.count
      let isAllEmpty = !statuses.isEmpty && statuses.allSatisfy { $0.totalTaskCount == 0 }
      let (availability, coverage) = Self.aggregateOutcome(
        succeededCount: statuses.count,
        usableCount: usableCount,
        failureKinds: failures.map(\.availability),
        isEmpty: isAllEmpty,
        hasIncomplete: hasIncomplete,
        hasStale: hasStale,
        truncated: truncated
      )
      return AskPurePTQueryResult(
        availability: availability,
        coverage: coverage,
        observedAt: didObserve ? earliestObservedAt : now,
        matchedCount: matched,
        returnedCount: returned.count,
        truncated: truncated,
        navigationRef: navRef,
        serverFailures: failures,
        payload: returned
      )
    }
  }

  /// Queries filtered tasks across scoped servers without exposing credentials.
  public func queryTasks(
    scope: AskPurePTServerScope = .active,
    filter: AskPurePTTaskFilter = AskPurePTTaskFilter()
  ) async throws -> AskPurePTQueryResult<[AskPurePTTaskItem]> {
    try Self.validateLimit(filter.limit)
    try validateScope(scope)
    let normalizedStatus = try Self.validateTaskFilter(filter)
    let normalizedHNR = try Self.validateHitAndRunFilter(filter.hitAndRunStatus)
    let trackerFilter = filter.tracker.flatMap { raw -> String? in
      let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
      if !normalized.isEmpty { return normalized }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return trimmed.isEmpty ? nil : trimmed
    }
    let searchFilter = filter.search?.trimmingCharacters(in: .whitespacesAndNewlines)
    let needsCompleteTrackers =
      normalizedStatus == .error
      || filter.hasError != nil
      || trackerFilter != nil
      || !(searchFilter?.isEmpty ?? true)

    let now = nowProvider()
    let navRef = Self.navigationRef(for: .taskList, scope: scope)

    switch resolveProfiles(for: scope) {
    case .blocked(let availability):
      return AskPurePTQueryResult(
        availability: availability,
        coverage: availability == .unconfigured ? .empty : .unavailable,
        observedAt: now,
        matchedCount: 0,
        returnedCount: 0,
        truncated: false,
        navigationRef: navRef,
        payload: []
      )
    case .ready(let profiles, let missingIDs, _):
      let policySnapshot = loadPolicySnapshot()
      if normalizedHNR != nil {
        guard let policySnapshot, policySnapshot.hasActiveRules else {
          return AskPurePTQueryResult(
            availability: .unknown,
            coverage: .incomplete,
            observedAt: now,
            matchedCount: 0,
            returnedCount: 0,
            truncated: false,
            navigationRef: navRef,
            serverFailures: missingIDs.map { Self.makeMissingServerFailure(id: $0) },
            payload: []
          )
        }
      }

      var matchedCount = 0
      var returned: [AskPurePTTaskItem] = []
      var failures: [AskPurePTServerFailure] = missingIDs.map {
        Self.makeMissingServerFailure(id: $0)
      }
      var serverObservations: [(observedAt: Date, isEvaluable: Bool)] = []
      var hasIncomplete = !(policySnapshot?.hasActiveRules ?? false)
      var succeededServers = 0
      var observedAt = now
      var didObserve = false

      for profile in profiles {
        let observation = NetworkErrorObservation.Box()
        do {
          let resolvedBackend = await automationService.backend(for: profile)
          let torrents = try await performQuery(for: profile, observation: observation) {
            if let policySnapshot {
              return try await automationService.reportTorrents(
                using: resolvedBackend,
                policy: policySnapshot.policy,
                trackerProfiles: policySnapshot.profiles,
                requireCompleteTrackers: needsCompleteTrackers
              )
            }
            if needsCompleteTrackers {
              return try await automationService.completeTrackerTorrents(using: resolvedBackend)
            }
            return try await resolvedBackend.getTorrents()
          }
          let serverObservedAt = nowProvider()
          if !didObserve || serverObservedAt < observedAt {
            observedAt = serverObservedAt
            didObserve = true
          }
          succeededServers += 1

          let rulesCurrent = policySnapshot != nil && loadPolicySnapshot() == policySnapshot
          let incompleteTrackers =
            policySnapshot.map {
              Self.hasIncompleteTrackerMetadata(
                torrents: torrents,
                policy: $0.policy,
                trackerProfiles: $0.profiles,
                requireCompleteTrackers: needsCompleteTrackers
              )
            } ?? true
          let incompleteHitAndRunTelemetry =
            policySnapshot.map {
              Self.hasIncompleteHitAndRunTelemetry(
                torrents: torrents,
                policy: $0.policy,
                trackerProfiles: $0.profiles
              )
            } ?? false
          let incompleteStatus = torrents.contains { !$0.telemetry.status }
          if incompleteTrackers || incompleteHitAndRunTelemetry || incompleteStatus
            || !rulesCurrent
          {
            hasIncomplete = true
          }
          let rulesUsable =
            (policySnapshot?.hasActiveRules ?? false)
            && rulesCurrent
            && !incompleteTrackers
            && !incompleteHitAndRunTelemetry
          if normalizedHNR != nil && !rulesUsable {
            serverObservations.append((observedAt: serverObservedAt, isEvaluable: false))
            continue
          }
          serverObservations.append(
            (observedAt: serverObservedAt, isEvaluable: rulesUsable && !incompleteStatus)
          )

          for torrent in torrents {
            if let normalizedStatus,
              !PurePTAutomationService.matchesStatusFilter(torrent, filter: normalizedStatus)
            {
              continue
            }
            if let hasError = filter.hasError, torrent.hasError != hasError {
              continue
            }
            if let minSize = filter.minSizeBytes, torrent.totalSize < minSize {
              continue
            }
            if let maxSize = filter.maxSizeBytes, torrent.totalSize > maxSize {
              continue
            }
            if let trackerFilter {
              let hostMatch = torrent.allTrackerHosts.contains {
                $0.caseInsensitiveCompare(trackerFilter) == .orderedSame
                  || $0.localizedCaseInsensitiveContains(trackerFilter)
              }
              if !hostMatch { continue }
            }
            if let searchFilter, !searchFilter.isEmpty {
              let matchesName = torrent.name.localizedCaseInsensitiveContains(searchFilter)
              let matchesLabel = torrent.labels.contains {
                $0.localizedCaseInsensitiveContains(searchFilter)
              }
              let matchesHost = torrent.allTrackerHosts.contains {
                $0.localizedCaseInsensitiveContains(searchFilter)
              }
              let matchesID = torrent.id.rawValue.localizedCaseInsensitiveContains(searchFilter)
              if !matchesName && !matchesLabel && !matchesHost && !matchesID {
                continue
              }
            }

            let evaluation: HitAndRunEvaluation?
            if rulesUsable, let policySnapshot {
              evaluation = policySnapshot.policy.evaluate(
                for: torrent,
                trackerProfiles: policySnapshot.profiles
              )
              if let normalizedHNR, evaluation?.status != normalizedHNR {
                continue
              }
            } else {
              evaluation = nil
            }

            matchedCount += 1
            if returned.count < filter.limit {
              let summary = PurePTAutomationService.makeTorrentSummary(
                torrent,
                evaluation: evaluation ?? HitAndRunEvaluation.notApplicable(for: torrent)
              )
              let compositeKey = Self.compositeKey(serverID: profile.id, torrentID: summary.id)
              returned.append(
                AskPurePTTaskItem(
                  serverID: profile.id,
                  serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
                  engine: profile.engine,
                  compositeTaskKey: compositeKey,
                  torrentID: summary.id,
                  name: summary.name,
                  status: summary.status,
                  progress: summary.progress,
                  totalSizeBytes: summary.totalSizeBytes,
                  uploadRateBytesPerSecond: summary.uploadRateBytesPerSecond,
                  downloadRateBytesPerSecond: summary.downloadRateBytesPerSecond,
                  uploadRatio: summary.uploadRatio,
                  isInfiniteRatio: summary.isInfiniteRatio,
                  secondsSeeding: summary.secondsSeeding,
                  etaSeconds: summary.etaSeconds,
                  trackerHosts: summary.trackerHosts,
                  labels: summary.labels,
                  hasError: summary.hasError,
                  errorMessage: summary.errorMessage,
                  hitAndRunRuleStatus: rulesUsable ? .configured : .unknown,
                  hitAndRunStatus: rulesUsable ? summary.hitAndRunStatus : nil,
                  isHitAndRunProtected: rulesUsable ? summary.isHitAndRunProtected : nil,
                  hitAndRunRemainingSummary: rulesUsable ? summary.hitAndRunRemainingSummary : nil,
                  isPrivate: torrent.isPrivateUnknown ? false : summary.isPrivate,
                  isPrivateUnknown: torrent.isPrivateUnknown,
                  navigationRef: AskPurePTNavigationReference(
                    destination: .taskDetail,
                    serverID: profile.id,
                    taskID: summary.id
                  )
                )
              )
            }
          }
        } catch {
          if error is CancellationError || Task.isCancelled {
            throw CancellationError()
          }
          let failureKind = MobileReadOnlyQueryService.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
          failures.append(
            AskPurePTServerFailure(
              serverID: profile.id,
              serverName: profile.name,
              availability: failureKind,
              message: error.localizedDescription
            )
          )
        }
      }

      let evaluationNow = nowProvider()
      let hasStale =
        didObserve
        && Self.isObservationStale(
          observedAt,
          now: evaluationNow,
          staleThreshold: staleThreshold
        )
      let usableServers = serverObservations.filter {
        $0.isEvaluable
          && !Self.isObservationStale(
            $0.observedAt,
            now: evaluationNow,
            staleThreshold: staleThreshold
          )
      }.count
      let truncated = matchedCount > returned.count
      let (availability, coverage) = Self.aggregateOutcome(
        succeededCount: succeededServers,
        usableCount: usableServers,
        failureKinds: failures.map(\.availability),
        isEmpty: matchedCount == 0 && succeededServers > 0,
        hasIncomplete: hasIncomplete,
        hasStale: hasStale,
        truncated: truncated
      )
      return AskPurePTQueryResult(
        availability: availability,
        coverage: coverage,
        observedAt: didObserve ? observedAt : now,
        matchedCount: matchedCount,
        returnedCount: returned.count,
        truncated: truncated,
        navigationRef: navRef,
        serverFailures: failures,
        payload: returned
      )
    }
  }

  /// Groups tracker and local errors into redacted diagnostic buckets across scoped servers.
  public func getGroupedDiagnostics(
    scope: AskPurePTServerScope = .active,
    locale: String? = nil,
    limit: Int = AskPurePTQueryLimits.defaultLimit
  ) async throws -> AskPurePTQueryResult<[AskPurePTDiagnosticGroup]> {
    try Self.validateLimit(limit)
    try validateScope(scope)
    let resolvedLocale = L10n.normalizeLocale(locale ?? L10n.currentLocale)
    let now = nowProvider()
    let navRef = Self.navigationRef(for: .diagnostics, scope: scope)

    switch resolveProfiles(for: scope) {
    case .blocked(let availability):
      return AskPurePTQueryResult(
        availability: availability,
        coverage: availability == .unconfigured ? .empty : .unavailable,
        observedAt: now,
        matchedCount: 0,
        returnedCount: 0,
        truncated: false,
        navigationRef: navRef,
        payload: []
      )
    case .ready(let profiles, let missingIDs, _):
      struct MutableGroup {
        let groupKey: String
        let matchedEntryID: String?
        let category: String?
        let title: String
        let explanation: String?
        let recommendedAction: String?
        var affectedTaskCount = 0
        var serverIDs: Set<UUID> = []
        var sampleTasks: [AskPurePTDiagnosticSample] = []
      }

      var groups: [String: MutableGroup] = [:]
      var failures: [AskPurePTServerFailure] = missingIDs.map {
        Self.makeMissingServerFailure(id: $0)
      }
      var serverObservations: [Date] = []
      var succeededServers = 0
      var earliestObservedAt = now
      var didObserve = false
      var totalTaskCount = 0

      for profile in profiles {
        let observation = NetworkErrorObservation.Box()
        do {
          let breakdown = try await performQuery(for: profile, observation: observation) {
            try await automationService.diagnoseErrorsWithBreakdown(
              for: profile,
              locale: resolvedLocale,
              timeout: requestTimeout
            )
          }
          succeededServers += 1
          serverObservations.append(breakdown.observedAt)
          totalTaskCount += breakdown.totalTorrentCount
          if !didObserve || breakdown.observedAt < earliestObservedAt {
            earliestObservedAt = breakdown.observedAt
            didObserve = true
          }

          for diagnosis in breakdown.report.diagnoses {
            let entryKey = diagnosis.matchedEntryID ?? "unclassified"
            let categoryKey = diagnosis.category ?? "unknown"
            let resolvedTitle =
              diagnosis.title
              ?? SensitiveTextRedactor.redactSensitiveText(diagnosis.redactedErrorMessage)
            let groupKey = "\(entryKey)|\(categoryKey)|\(resolvedTitle)"

            var group =
              groups[groupKey]
              ?? MutableGroup(
                groupKey: groupKey,
                matchedEntryID: diagnosis.matchedEntryID,
                category: diagnosis.category,
                title: resolvedTitle,
                explanation: diagnosis.explanation,
                recommendedAction: diagnosis.recommendedAction
              )
            group.affectedTaskCount += 1
            group.serverIDs.insert(profile.id)
            if group.sampleTasks.count < AskPurePTQueryLimits.maxSamplesPerDiagnosticGroup {
              let compositeKey = Self.compositeKey(
                serverID: profile.id,
                torrentID: diagnosis.torrentID
              )
              group.sampleTasks.append(
                AskPurePTDiagnosticSample(
                  serverID: profile.id,
                  serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
                  compositeTaskKey: compositeKey,
                  torrentID: diagnosis.torrentID,
                  torrentName: diagnosis.torrentName,
                  trackerHosts: diagnosis.trackerHosts,
                  redactedErrorMessage: diagnosis.redactedErrorMessage,
                  navigationRef: AskPurePTNavigationReference(
                    destination: .taskDetail,
                    serverID: profile.id,
                    taskID: diagnosis.torrentID
                  )
                )
              )
            }
            groups[groupKey] = group
          }
        } catch {
          if error is CancellationError || Task.isCancelled {
            throw CancellationError()
          }
          let failureKind = MobileReadOnlyQueryService.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
          failures.append(
            AskPurePTServerFailure(
              serverID: profile.id,
              serverName: profile.name,
              availability: failureKind,
              message: error.localizedDescription
            )
          )
        }
      }

      let sortedGroups = groups.values
        .sorted { lhs, rhs in
          if lhs.affectedTaskCount != rhs.affectedTaskCount {
            return lhs.affectedTaskCount > rhs.affectedTaskCount
          }
          return lhs.groupKey < rhs.groupKey
        }
        .map { group in
          AskPurePTDiagnosticGroup(
            groupKey: group.groupKey,
            matchedEntryID: group.matchedEntryID,
            category: group.category,
            title: group.title,
            explanation: group.explanation,
            recommendedAction: group.recommendedAction,
            affectedTaskCount: group.affectedTaskCount,
            affectedServerIDs: group.serverIDs.sorted {
              $0.uuidString < $1.uuidString
            },
            sampleTasks: group.sampleTasks,
            navigationRef: navRef
          )
        }

      let evaluationNow = nowProvider()
      let hasStale =
        didObserve
        && Self.isObservationStale(
          earliestObservedAt,
          now: evaluationNow,
          staleThreshold: staleThreshold
        )
      let usableServers = serverObservations.filter {
        !Self.isObservationStale($0, now: evaluationNow, staleThreshold: staleThreshold)
      }.count
      let matched = sortedGroups.count
      let returned = Array(sortedGroups.prefix(limit))
      let truncated = matched > returned.count
      let isEmpty = totalTaskCount == 0 && matched == 0 && succeededServers > 0
      let (availability, coverage) = Self.aggregateOutcome(
        succeededCount: succeededServers,
        usableCount: usableServers,
        failureKinds: failures.map(\.availability),
        isEmpty: isEmpty,
        hasIncomplete: false,
        hasStale: hasStale,
        truncated: truncated
      )
      return AskPurePTQueryResult(
        availability: availability,
        coverage: coverage,
        observedAt: didObserve ? earliestObservedAt : now,
        matchedCount: matched,
        returnedCount: returned.count,
        truncated: truncated,
        navigationRef: navRef,
        serverFailures: failures,
        payload: returned
      )
    }
  }

  /// Queries disk reclaim candidates while failing closed when H&R rules are unknown.
  public func getReclaimCandidates(
    scope: AskPurePTServerScope = .active,
    criteria: ReclaimCriteria = ReclaimCriteria(),
    sortBy: ReclaimSortOption = .score,
    ascending: Bool = false,
    limit: Int = AskPurePTQueryLimits.defaultLimit
  ) async throws -> AskPurePTQueryResult<AskPurePTReclaimPayload> {
    try Self.validateLimit(limit)
    try validateScope(scope)
    let now = nowProvider()
    let navRef = Self.navigationRef(for: .reclaimCandidates, scope: scope)

    switch resolveProfiles(for: scope) {
    case .blocked(let availability):
      return AskPurePTQueryResult(
        availability: availability,
        coverage: availability == .unconfigured ? .empty : .unavailable,
        observedAt: now,
        matchedCount: 0,
        returnedCount: 0,
        truncated: false,
        navigationRef: navRef,
        payload: AskPurePTReclaimPayload(
          hitAndRunRuleStatus: .unknown,
          totalReclaimableBytes: nil,
          lockedHitAndRunCount: nil,
          lockedHitAndRunBytes: nil,
          candidates: []
        )
      )
    case .ready(let profiles, let missingIDs, _):
      guard let policySnapshot = loadPolicySnapshot(), policySnapshot.hasActiveRules else {
        return AskPurePTQueryResult(
          availability: .unknown,
          coverage: .incomplete,
          observedAt: now,
          matchedCount: 0,
          returnedCount: 0,
          truncated: false,
          navigationRef: navRef,
          serverFailures: missingIDs.map { Self.makeMissingServerFailure(id: $0) },
          payload: AskPurePTReclaimPayload(
            hitAndRunRuleStatus: .unknown,
            totalReclaimableBytes: nil,
            lockedHitAndRunCount: nil,
            lockedHitAndRunBytes: nil,
            candidates: []
          )
        )
      }

      var rawCandidates: [(profile: ServerProfile, candidate: ReclaimCandidate)] = []
      var failures: [AskPurePTServerFailure] = missingIDs.map {
        Self.makeMissingServerFailure(id: $0)
      }
      var totalReclaimableBytes: Int64 = 0
      var lockedCount = 0
      var lockedBytes: Int64 = 0
      var serverObservations: [Date] = []
      var hasIncomplete = false
      var succeededServers = 0
      var earliestObservedAt = now
      var didObserve = false

      for profile in profiles {
        let observation = NetworkErrorObservation.Box()
        do {
          let resolvedBackend = await automationService.backend(for: profile)
          let torrents = try await performQuery(for: profile, observation: observation) {
            try await automationService.reportTorrents(
              using: resolvedBackend,
              policy: policySnapshot.policy,
              trackerProfiles: policySnapshot.profiles
            )
          }
          let serverObservedAt = nowProvider()
          if !didObserve || serverObservedAt < earliestObservedAt {
            earliestObservedAt = serverObservedAt
            didObserve = true
          }

          let rulesCurrent = loadPolicySnapshot() == policySnapshot
          let incompleteTrackers = Self.hasIncompleteTrackerMetadata(
            torrents: torrents,
            policy: policySnapshot.policy,
            trackerProfiles: policySnapshot.profiles
          )
          let incompleteHitAndRunTelemetry = Self.hasIncompleteHitAndRunTelemetry(
            torrents: torrents,
            policy: policySnapshot.policy,
            trackerProfiles: policySnapshot.profiles
          )
          if !rulesCurrent || incompleteTrackers || incompleteHitAndRunTelemetry {
            hasIncomplete = true
            continue
          }

          let report = SeedingReclaimer.evaluate(
            torrents: torrents,
            hitAndRunPolicy: policySnapshot.policy,
            criteria: criteria,
            now: serverObservedAt,
            trackerProfiles: policySnapshot.profiles
          )
          succeededServers += 1
          serverObservations.append(serverObservedAt)
          totalReclaimableBytes = SeedingAnalyticsBuilder.saturatingAdd(
            totalReclaimableBytes,
            report.totalReclaimableBytes
          )
          lockedCount += report.exclusions.hitAndRunProtectedCount
          lockedBytes = SeedingAnalyticsBuilder.saturatingAdd(
            lockedBytes,
            report.lockedHitAndRunBytes
          )

          for candidate in report.candidates {
            rawCandidates.append((profile: profile, candidate: candidate))
          }
        } catch {
          if error is CancellationError || Task.isCancelled {
            throw CancellationError()
          }
          let failureKind = MobileReadOnlyQueryService.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
          failures.append(
            AskPurePTServerFailure(
              serverID: profile.id,
              serverName: profile.name,
              availability: failureKind,
              message: error.localizedDescription
            )
          )
        }
      }

      if hasIncomplete && succeededServers == 0 {
        return AskPurePTQueryResult(
          availability: .unknown,
          coverage: .incomplete,
          observedAt: didObserve ? earliestObservedAt : now,
          matchedCount: 0,
          returnedCount: 0,
          truncated: false,
          navigationRef: navRef,
          serverFailures: failures,
          payload: AskPurePTReclaimPayload(
            hitAndRunRuleStatus: .unknown,
            totalReclaimableBytes: nil,
            lockedHitAndRunCount: nil,
            lockedHitAndRunBytes: nil,
            candidates: []
          )
        )
      }

      let globallySorted = rawCandidates.sorted { lhs, rhs in
        let comparison = SeedingReclaimer.compare(lhs.candidate, rhs.candidate, by: sortBy)
        if comparison != .orderedSame {
          return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
        if lhs.profile.id != rhs.profile.id {
          return lhs.profile.id.uuidString < rhs.profile.id.uuidString
        }
        return lhs.candidate.id.rawValue < rhs.candidate.id.rawValue
      }

      let evaluationNow = nowProvider()
      let hasStale =
        didObserve
        && Self.isObservationStale(
          earliestObservedAt,
          now: evaluationNow,
          staleThreshold: staleThreshold
        )
      let usableServers = serverObservations.filter {
        !Self.isObservationStale($0, now: evaluationNow, staleThreshold: staleThreshold)
      }.count
      let matched = globallySorted.count
      let returned = globallySorted.prefix(limit).map { entry in
        let profile = entry.profile
        let candidate = entry.candidate
        let rawRatio = candidate.normalizedRatio
        let isInfinite = rawRatio.isInfinite
        let finiteRatio = rawRatio.isFinite ? rawRatio : 0
        let compositeKey = Self.compositeKey(
          serverID: profile.id,
          torrentID: candidate.id.rawValue
        )
        return AskPurePTReclaimCandidateItem(
          serverID: profile.id,
          serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
          compositeTaskKey: compositeKey,
          torrentID: candidate.id.rawValue,
          torrentName: SensitiveTextRedactor.redactSensitiveText(candidate.torrent.name),
          trackerHost: candidate.displayTrackerHost,
          reclaimableBytes: candidate.reclaimableBytes,
          inactiveDays: candidate.inactiveDays.flatMap { $0.isFinite ? $0 : nil },
          seederCount: candidate.seederCount,
          ratio: finiteRatio,
          isInfiniteRatio: isInfinite,
          score: candidate.score.isFinite ? candidate.score : 0,
          crossSeedSiblingCount: candidate.crossSeedSiblingCount,
          hasProtectedCrossSeedSibling: candidate.hasProtectedCrossSeedSibling,
          navigationRef: AskPurePTNavigationReference(
            destination: .taskDetail,
            serverID: profile.id,
            taskID: candidate.id.rawValue
          )
        )
      }
      let truncated = matched > returned.count
      let isEmpty = matched == 0 && succeededServers > 0
      let (availability, coverage) = Self.aggregateOutcome(
        succeededCount: succeededServers,
        usableCount: usableServers,
        failureKinds: failures.map(\.availability),
        isEmpty: isEmpty,
        hasIncomplete: hasIncomplete,
        hasStale: hasStale,
        truncated: truncated
      )
      return AskPurePTQueryResult(
        availability: availability,
        coverage: coverage,
        observedAt: didObserve ? earliestObservedAt : now,
        matchedCount: matched,
        returnedCount: returned.count,
        truncated: truncated,
        navigationRef: navRef,
        serverFailures: failures,
        payload: AskPurePTReclaimPayload(
          hitAndRunRuleStatus: hasIncomplete ? .unknown : .configured,
          totalReclaimableBytes: hasIncomplete ? nil : totalReclaimableBytes,
          lockedHitAndRunCount: hasIncomplete ? nil : lockedCount,
          lockedHitAndRunBytes: hasIncomplete ? nil : lockedBytes,
          candidates: returned
        )
      )
    }
  }

  // MARK: - Validation Helpers

  private static func validateLimit(_ limit: Int) throws {
    guard limit >= 1, limit <= AskPurePTQueryLimits.maxLimit else {
      throw AskPurePTQueryError.invalidLimit(limit)
    }
  }

  private func validateScope(_ scope: AskPurePTServerScope) throws {
    switch scope {
    case .active, .allAuthorized:
      return
    case .server(let serverID):
      if let authorizedServerIDs, !authorizedServerIDs.contains(serverID) {
        throw AskPurePTQueryError.unauthorizedServer(serverID)
      }
    case .servers(let serverIDs):
      guard !serverIDs.isEmpty else {
        throw AskPurePTQueryError.invalidScope("Server scope must include at least one server ID.")
      }
      let unique = Set(serverIDs)
      guard unique.count <= AskPurePTQueryLimits.maxServersPerQuery else {
        let maxCount = AskPurePTQueryLimits.maxServersPerQuery
        throw AskPurePTQueryError.invalidScope(
          "Server scope exceeds maximum of \(maxCount) servers."
        )
      }
      if let authorizedServerIDs {
        for serverID in serverIDs where !authorizedServerIDs.contains(serverID) {
          throw AskPurePTQueryError.unauthorizedServer(serverID)
        }
      }
    }
  }

  private static func validateTaskFilter(
    _ filter: AskPurePTTaskFilter
  ) throws -> PurePTAutomationService.NormalizedStatusFilter? {
    if let minSize = filter.minSizeBytes, minSize < 0 {
      throw AskPurePTQueryError.invalidFilter("minSizeBytes must be non-negative.")
    }
    if let maxSize = filter.maxSizeBytes, maxSize < 0 {
      throw AskPurePTQueryError.invalidFilter("maxSizeBytes must be non-negative.")
    }
    if let minSize = filter.minSizeBytes, let maxSize = filter.maxSizeBytes, minSize > maxSize {
      throw AskPurePTQueryError.invalidFilter("minSizeBytes cannot exceed maxSizeBytes.")
    }
    do {
      return try PurePTAutomationService.parseStatusFilter(filter.status)
    } catch let error as PurePTAutomationError {
      throw AskPurePTQueryError.invalidFilter(
        error.errorDescription ?? "Unsupported status filter."
      )
    }
  }

  private static func validateHitAndRunFilter(
    _ raw: String?
  ) throws -> HitAndRunStatus? {
    do {
      return try PurePTAutomationService.parseHitAndRunFilter(raw)
    } catch let error as PurePTAutomationError {
      throw AskPurePTQueryError.invalidFilter(
        error.errorDescription ?? "Unsupported H&R status filter."
      )
    }
  }

  // MARK: - Profile & Policy Resolution

  private enum ResolvedProfiles {
    case ready([ServerProfile], missingIDs: [UUID], activeID: UUID?)
    case blocked(MobileQueryAvailability)
  }

  private func resolveProfiles(for scope: AskPurePTServerScope) -> ResolvedProfiles {
    do {
      switch scope {
      case .active:
        switch try store.readOnlySelection() {
        case .empty:
          return .blocked(.unconfigured)
        case .selectionRequired:
          return .blocked(.selectionRequired)
        case .unavailable:
          return .blocked(.configurationUnavailable)
        case .selected(let profile):
          if let authorizedServerIDs, !authorizedServerIDs.contains(profile.id) {
            return .blocked(.authenticationRequired)
          }
          return .ready([profile], missingIDs: [], activeID: profile.id)
        }
      case .allAuthorized:
        switch try store.readOnlyProfiles(authorizedIDs: authorizedServerIDs) {
        case .empty:
          return .blocked(.unconfigured)
        case .unavailable:
          return .blocked(.configurationUnavailable)
        case .loaded(let profiles, let activeID):
          return .ready(profiles, missingIDs: [], activeID: activeID)
        }
      case .server(let targetID):
        switch try store.readOnlyProfiles(authorizedIDs: [targetID]) {
        case .empty:
          return .ready([], missingIDs: [targetID], activeID: nil)
        case .unavailable:
          return .blocked(.configurationUnavailable)
        case .loaded(let profiles, let activeID):
          return .ready(profiles, missingIDs: [], activeID: activeID)
        }
      case .servers(let targetIDs):
        var seen: Set<UUID> = []
        let uniqueOrderedIDs = targetIDs.filter { seen.insert($0).inserted }
        let targetSet = Set(uniqueOrderedIDs)
        switch try store.readOnlyProfiles(authorizedIDs: targetSet) {
        case .empty:
          return .ready([], missingIDs: uniqueOrderedIDs, activeID: nil)
        case .unavailable:
          return .blocked(.configurationUnavailable)
        case .loaded(let profiles, let activeID):
          let byID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
          var ordered: [ServerProfile] = []
          var missing: [UUID] = []
          for id in uniqueOrderedIDs {
            if let profile = byID[id] {
              ordered.append(profile)
            } else {
              missing.append(id)
            }
          }
          return .ready(ordered, missingIDs: missing, activeID: activeID)
        }
      }
    } catch {
      switch KeychainAccessFailure.classify(error)?.kind {
      case .locked, .denied, .cancelled:
        return .blocked(.authenticationRequired)
      default:
        return .blocked(.configurationUnavailable)
      }
    }
  }

  private struct PolicySnapshot: Equatable {
    let policy: HitAndRunPolicy
    let profiles: [TrackerProfile]
    let hasActiveRules: Bool
  }

  private func loadPolicySnapshot() -> PolicySnapshot? {
    do {
      let policy = try store.inspectHitAndRunPolicyReadOnly() ?? HitAndRunPolicy()
      let profiles = try store.loadTrackerProfilesStrict() ?? []
      let hasActiveRules =
        policy.isEnabled
        && (policy.defaultRule.hasActiveTargets
          || policy.trackerOverrides.contains(where: { $0.rule.hasActiveTargets }))
      return PolicySnapshot(policy: policy, profiles: profiles, hasActiveRules: hasActiveRules)
    } catch {
      return nil
    }
  }

  private static func hasIncompleteTrackerMetadata(
    torrents: [Torrent],
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    requireCompleteTrackers: Bool = false
  ) -> Bool {
    let hasApplicableOverrides =
      policy.isEnabled
      && (!policy.trackerOverrides.isEmpty
        || trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID != nil }))
    guard hasApplicableOverrides || requireCompleteTrackers else { return false }
    return torrents.contains {
      !$0.telemetry.trackerStats
        || !$0.trackerStats.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
    }
  }

  private static func hasIncompleteHitAndRunTelemetry(
    torrents: [Torrent],
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile]
  ) -> Bool {
    guard policy.isEnabled else { return false }
    return torrents.contains { torrent in
      !FleetBatchExecutor.hasSufficientHitAndRunEvidence(
        for: torrent,
        policy: policy,
        trackerProfiles: trackerProfiles,
        trackerProfilesUnreadable: false,
        hasActiveTrackerOverrides: false
      )
    }
  }

  private static func makeMissingServerFailure(id: UUID) -> AskPurePTServerFailure {
    AskPurePTServerFailure(
      serverID: id,
      serverName: id.uuidString.lowercased(),
      availability: .configurationUnavailable,
      message: "Requested server profile is unavailable or no longer exists."
    )
  }

  // MARK: - Execution & Classification Helpers

  private func performQuery<T: Sendable>(
    for profile: ServerProfile,
    observation: NetworkErrorObservation.Box,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    let canSubmit: @Sendable () async -> Bool = {
      guard case .ready(let current, _, _) = resolveProfiles(for: .server(profile.id)) else {
        return false
      }
      return current.first == profile
    }
    return try await BackendProfileBinding.withSubmissionCheck(canSubmit) {
      try await NetworkErrorObservation.$current.withValue(observation) {
        try await PurePTAutomationService.withOptionalTimeout(requestTimeout) {
          try await operation()
        }
      }
    }
  }

  private static func isObservationStale(
    _ observedAt: Date,
    now: Date,
    staleThreshold: TimeInterval
  ) -> Bool {
    let age = now.timeIntervalSince(observedAt)
    guard age.isFinite else { return true }
    return age > staleThreshold
  }

  private static func mapSafetyStatus(_ state: PTSafeModeState) -> MobilePTSafetyStatus {
    switch state {
    case .verified:
      return .verifiedSafe
    case .unsafe:
      return .unsafe
    case .unavailable:
      return .unavailable
    }
  }

  private static func compositeKey(serverID: UUID, torrentID: String) -> String {
    "\(serverID.uuidString.lowercased()):\(torrentID)"
  }

  private static func navigationRef(
    for destination: AskPurePTNavigationReference.Destination,
    scope: AskPurePTServerScope
  ) -> AskPurePTNavigationReference {
    switch scope {
    case .server(let serverID):
      return AskPurePTNavigationReference(destination: destination, serverID: serverID)
    case .active, .servers, .allAuthorized:
      return AskPurePTNavigationReference(destination: destination)
    }
  }

  private static func aggregateOutcome(
    succeededCount: Int,
    usableCount: Int,
    failureKinds: [MobileQueryAvailability],
    isEmpty: Bool,
    hasIncomplete: Bool,
    hasStale: Bool,
    truncated: Bool
  ) -> (MobileQueryAvailability, AskPurePTCoverage) {
    if succeededCount == 0 {
      let availability = failureKinds.first ?? .offline
      return (availability, .unavailable)
    }
    if usableCount == 0 {
      if hasStale {
        return (.stale, .stale)
      }
      if hasIncomplete {
        return (.unknown, .incomplete)
      }
    }
    if !failureKinds.isEmpty {
      return (.live, .partial)
    }
    if hasStale {
      return (.stale, .stale)
    }
    if hasIncomplete {
      return (.unknown, .incomplete)
    }
    if isEmpty {
      return (.empty, .empty)
    }
    if truncated {
      return (.live, .partial)
    }
    return (.live, .complete)
  }
}
