import Foundation

/// Non-destructive cross-server batch actions supported by the Fleet Browser.
public enum FleetBatchActionKind: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Pause active torrents on their owning servers after H&R checks.
  case pause
  /// Resume paused torrents on their owning servers after PT Safe Mode verification.
  case resume
  /// Trigger local data integrity verification for selected torrents.
  case verify
  /// Reannounce selected torrents to trackers respecting cooldown rate limits.
  case reannounce

  /// Stable identifier matching the raw value.
  public var id: String { rawValue }

  /// Corresponding `BatchOperationKind` persisted in the #338 outcome log.
  public var batchOperationKind: BatchOperationKind {
    switch self {
    case .pause: return .pause
    case .resume: return .resume
    case .verify: return .verify
    case .reannounce: return .reannounce
    }
  }

  /// Creates a batch action kind from a `BatchOperationKind`, returning `nil` if unsupported.
  public init?(batchOperationKind: BatchOperationKind) {
    switch batchOperationKind {
    case .pause: self = .pause
    case .resume: self = .resume
    case .verify: self = .verify
    case .reannounce: self = .reannounce
    case .importTorrent, .labelChange, .trackerEdit, .moveData, .removal:
      return nil
    }
  }

  /// Localized human-readable title for buttons and preview headers.
  public var localizedTitle: String {
    batchOperationKind.localizedTitle
  }

  /// SF Symbol representing this batch action.
  public var symbolName: String {
    batchOperationKind.symbolName
  }

  /// True when PT Safe Mode must be verified before dispatching this action.
  public var requiresPTSafeMode: Bool {
    self == .resume
  }

  /// True when per-torrent Hit & Run protection must be evaluated before dispatching.
  public var checksHitAndRun: Bool {
    self == .pause
  }

  /// True when per-torrent reannounce cooldowns must be reserved before dispatching.
  public var checksCooldown: Bool {
    self == .reannounce
  }
}

/// Frozen snapshot of an explicitly selected cross-server torrent row at preview time.
public struct FleetBatchTarget: Identifiable, Equatable, Hashable, Sendable {
  /// Composite server + generation + torrent row identity.
  public let rowID: FleetRowID
  /// Owning server profile ID.
  public let serverID: UUID
  /// SHA-256 connection token captured when the selection was frozen.
  public let connectionToken: String
  /// Monotonic connection generation captured when the selection was frozen.
  public let connectionGeneration: UInt64
  /// Canonical torrent identifier (infohash-first with numeric fallback).
  public let torrentID: TorrentID
  /// Expected torrent name for numeric Transmission fallback IDs (never persisted to disk).
  public let fallbackExpectedName: String?
  /// Redacted display name for in-memory preview and result display only.
  public let displayName: String
  /// Status observed when the selection was frozen, if available.
  public let observedStatus: TorrentStatus?
  /// Hit & Run state observed at preview time, if evaluated.
  public let observedHitAndRunState: FleetHitAndRunState?
  /// Server availability observed at preview time.
  public let observedAvailability: FleetServerAvailability

  /// Stable identifier matching `rowID`.
  public var id: FleetRowID { rowID }

  /// Creates a frozen target directly from a `FleetBrowserRow`.
  public init(row: FleetBrowserRow) {
    self.rowID = row.id
    self.serverID = row.serverID
    self.connectionToken = row.connectionToken
    self.connectionGeneration = row.connectionGeneration
    self.torrentID = row.summary.id
    self.fallbackExpectedName = row.isFallbackID ? row.summary.name : nil
    self.displayName = SensitiveTextRedactor.redactSensitiveText(row.summary.name)
    self.observedStatus = row.summary.status
    self.observedHitAndRunState = row.hitAndRunState
    self.observedAvailability = row.serverAvailability
  }

  /// Creates a frozen target explicitly (for retries or programmatic callers).
  public init(
    rowID: FleetRowID,
    serverID: UUID,
    connectionToken: String,
    connectionGeneration: UInt64,
    torrentID: TorrentID,
    fallbackExpectedName: String? = nil,
    displayName: String,
    observedStatus: TorrentStatus? = nil,
    observedHitAndRunState: FleetHitAndRunState? = nil,
    observedAvailability: FleetServerAvailability
  ) {
    self.rowID = rowID
    self.serverID = serverID
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration
    self.torrentID = torrentID
    self.fallbackExpectedName = fallbackExpectedName
    self.displayName = SensitiveTextRedactor.redactSensitiveText(displayName)
    self.observedStatus = observedStatus
    self.observedHitAndRunState = observedHitAndRunState
    self.observedAvailability = observedAvailability
  }
}

/// Structured, allowlisted reason why a task was skipped or blocked in a cross-server batch.
public enum FleetBatchSkipReason: Equatable, Hashable, Sendable {
  /// Torrent is already in the requested lifecycle state.
  case alreadyInDesiredState
  /// Active Hit & Run rule protects this torrent from pausing.
  case hitAndRunProtected(remainingSummary: String?)
  /// Hit & Run evidence is missing or full tracker details could not be loaded.
  case hitAndRunUnverified
  /// PT Safe Mode could not disable discovery protocols before resuming.
  case ptSafeModeBlocked(unsafeProtocols: [String])
  /// PT Safe Mode state could not be verified before resuming.
  case ptSafeModeUnverified
  /// Per-torrent reannounce cooldown is active.
  case reannounceCooldown(retryAfterSeconds: Int)
  /// Server profile was removed before preview or execution.
  case serverMissing
  /// Server engine, endpoint, credentials, or connection generation changed.
  case serverConnectionChanged
  /// Server is currently disconnected or unreachable.
  case serverDisconnected
  /// Server snapshot is stale and must be refreshed before acting.
  case serverStale
  /// Background monitoring is disabled for this non-active server.
  case serverUnmonitored
  /// Target torrent is no longer present on the server.
  case torrentMissing
  /// Live torrent identity no longer matches the frozen selection.
  case torrentIdentityChanged
  /// Duplicate selection entry for the same server and torrent ID.
  case duplicateSelection
  /// Work was cancelled before sending a request to the server.
  case cancelledBeforeSend
  /// Target could not be safely verified (for example, ambiguous duplicate hash).
  case unverifiedTarget
  /// Local write-ahead outcome log failed; mutation was not dispatched.
  case loggingFailed
  /// Pre-flight or server rejection classified into an allowlisted category.
  case rpcError(category: BatchFailureCategory)

  /// Allowlisted `BatchFailureCategory` persisted to `#338` history records.
  public var failureCategory: BatchFailureCategory {
    switch self {
    case .alreadyInDesiredState, .duplicateSelection:
      return .noChange
    case .hitAndRunProtected:
      return .hitAndRunProtected
    case .hitAndRunUnverified, .unverifiedTarget:
      return .unverifiedTarget
    case .ptSafeModeBlocked, .ptSafeModeUnverified:
      return .ptSafeBlocked
    case .reannounceCooldown:
      return .cooldownActive
    case .serverMissing:
      return .profileChanged
    case .serverConnectionChanged, .serverStale, .torrentIdentityChanged:
      return .staleTarget
    case .serverDisconnected, .serverUnmonitored:
      return .serverUnavailable
    case .torrentMissing:
      return .missingItem
    case .cancelledBeforeSend:
      return .cancelled
    case .loggingFailed:
      return .loggingFailed
    case .rpcError(let category):
      return category
    }
  }

  /// Outcome status recorded when this reason stops execution before sending a mutation.
  public var preSendOutcomeStatus: BatchOutcomeStatus {
    switch self {
    case .serverDisconnected, .ptSafeModeBlocked, .ptSafeModeUnverified, .loggingFailed:
      return .failed
    case .rpcError(let category):
      return category.isUncertainAfterDispatch ? .unknown : .failed
    default:
      return .skipped
    }
  }

  /// Localized human-readable description safe for display in previews and results.
  public var localizedDescription: String {
    switch self {
    case .alreadyInDesiredState:
      return L10n.string("Already in target state")
    case .hitAndRunProtected(let remainingSummary):
      if let remainingSummary, !remainingSummary.isEmpty {
        return L10n.format("H&R protected (%@ remaining)", remainingSummary)
      }
      return L10n.string("Blocked by Hit & Run protection")
    case .hitAndRunUnverified:
      return L10n.string("H&R evidence unavailable")
    case .ptSafeModeBlocked(let unsafeProtocols):
      if !unsafeProtocols.isEmpty {
        return L10n.format(
          "PT Safe Mode could not disable %@",
          unsafeProtocols.joined(separator: ", ")
        )
      }
      return L10n.string("Blocked by PT Safe Mode")
    case .ptSafeModeUnverified:
      return L10n.string("PT Safe Mode could not be verified")
    case .reannounceCooldown(let retryAfterSeconds):
      return L10n.format("Cooldown active (%llds remaining)", retryAfterSeconds)
    case .serverMissing:
      return L10n.string("Server profile removed")
    case .serverConnectionChanged:
      return L10n.string("Server connection changed")
    case .serverDisconnected:
      return L10n.string("Server is disconnected")
    case .serverStale:
      return L10n.string("Server snapshot is stale")
    case .serverUnmonitored:
      return L10n.string("Server monitoring is disabled")
    case .torrentMissing:
      return L10n.string("Torrent no longer on server")
    case .torrentIdentityChanged:
      return L10n.string("Torrent identity changed")
    case .duplicateSelection:
      return L10n.string("Duplicate selection")
    case .cancelledBeforeSend:
      return L10n.string("Cancelled before sending")
    case .unverifiedTarget:
      return L10n.string("Target could not be verified")
    case .loggingFailed:
      return L10n.string("Could not record operation intent")
    case .rpcError(let category):
      return category.localizedDescription
    }
  }
}

/// Per-task preview entry showing whether a frozen target will run or be skipped.
public struct FleetBatchPreviewItem: Identifiable, Equatable, Sendable {
  /// Eligibility disposition for a single target inside a batch preview.
  public enum Disposition: Equatable, Sendable {
    /// Target passed preview checks and will be re-verified immediately before dispatch.
    case eligible
    /// Target will not be sent due to an explicit skip or safety reason.
    case skipped(FleetBatchSkipReason)
  }

  /// Composite row identity matching `target.rowID`.
  public var id: FleetRowID { target.rowID }
  /// Frozen target snapshot.
  public let target: FleetBatchTarget
  /// Preview disposition.
  public let disposition: Disposition

  /// True when the item is scheduled for execution.
  public var isEligible: Bool {
    if case .eligible = disposition { return true }
    return false
  }

  /// Skip reason when excluded from execution.
  public var skipReason: FleetBatchSkipReason? {
    if case .skipped(let reason) = disposition { return reason }
    return nil
  }

  /// Creates a preview item.
  public init(target: FleetBatchTarget, disposition: Disposition) {
    self.target = target
    self.disposition = disposition
  }
}

/// Server-grouped section inside a `FleetBatchPreview`.
public struct FleetBatchServerPreview: Identifiable, Equatable, Sendable {
  /// Server profile ID.
  public var id: UUID { serverID }
  /// Owning server profile ID.
  public let serverID: UUID
  /// Redacted server profile display name.
  public let serverName: String
  /// Server engine kind at preview time.
  public let serverEngine: EngineKind
  /// Connection token captured at preview time.
  public let connectionToken: String
  /// Connection generation captured at preview time.
  public let connectionGeneration: UInt64
  /// Server availability at preview time.
  public let availability: FleetServerAvailability
  /// Optional server-wide block reason (for example, disconnected or stale).
  public let serverSkipReason: FleetBatchSkipReason?
  /// Preview entries for all explicitly selected tasks on this server.
  public let items: [FleetBatchPreviewItem]

  /// Tasks that passed preview checks.
  public var eligibleItems: [FleetBatchPreviewItem] {
    items.filter(\.isEligible)
  }

  /// Tasks skipped during preview.
  public var skippedItems: [FleetBatchPreviewItem] {
    items.filter { !$0.isEligible }
  }

  /// Count of eligible tasks on this server.
  public var eligibleCount: Int { eligibleItems.count }
  /// Count of skipped tasks on this server.
  public var skippedCount: Int { skippedItems.count }
  /// Total selected tasks on this server.
  public var totalCount: Int { items.count }

  /// Creates a server preview group.
  public init(
    serverID: UUID,
    serverName: String,
    serverEngine: EngineKind,
    connectionToken: String,
    connectionGeneration: UInt64,
    availability: FleetServerAvailability,
    serverSkipReason: FleetBatchSkipReason?,
    items: [FleetBatchPreviewItem]
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.serverEngine = serverEngine
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration
    self.availability = availability
    self.serverSkipReason = serverSkipReason
    self.items = items
  }
}

/// Frozen preview of a cross-server batch action grouped by server.
public struct FleetBatchPreview: Identifiable, Equatable, Sendable {
  /// Stable preview identifier.
  public let id: UUID
  /// Requested batch action kind.
  public let action: FleetBatchActionKind
  /// Timestamp when the selection was frozen and previewed.
  public let createdAt: Date
  /// Optional parent batch correlation ID when previewing a retry.
  public let parentBatchID: UUID?
  /// True when this preview contains only confirmed failures from a prior batch.
  public let isRetryPreview: Bool
  /// Server-grouped preview entries.
  public let serverGroups: [FleetBatchServerPreview]

  /// Total number of explicitly selected tasks across all servers.
  public var totalSelectedCount: Int {
    serverGroups.reduce(0) { $0 + $1.totalCount }
  }

  /// Total number of eligible tasks across all servers.
  public var totalEligibleCount: Int {
    serverGroups.reduce(0) { $0 + $1.eligibleCount }
  }

  /// Total number of skipped tasks across all servers.
  public var totalSkippedCount: Int {
    serverGroups.reduce(0) { $0 + $1.skippedCount }
  }

  /// Number of servers containing at least one eligible task.
  public var affectedServerCount: Int {
    serverGroups.filter { $0.eligibleCount > 0 }.count
  }

  /// True when the frozen selection contained no rows.
  public var isEmptySelection: Bool {
    totalSelectedCount == 0
  }

  /// True when at least one eligible task can be dispatched without treating empty as all.
  public var canExecute: Bool {
    !isEmptySelection && totalEligibleCount > 0
  }

  /// Creates a frozen batch preview.
  public init(
    id: UUID = UUID(),
    action: FleetBatchActionKind,
    createdAt: Date = Date(),
    parentBatchID: UUID? = nil,
    isRetryPreview: Bool = false,
    serverGroups: [FleetBatchServerPreview]
  ) {
    self.id = id
    self.action = action
    self.createdAt = createdAt
    self.parentBatchID = parentBatchID
    self.isRetryPreview = isRetryPreview
    self.serverGroups = serverGroups
  }
}

/// Per-task outcome produced when executing a cross-server batch action.
public struct FleetBatchItemOutcome: Identifiable, Equatable, Sendable {
  /// Composite row identity matching the frozen target.
  public let id: FleetRowID
  /// Identifier of the corresponding item inside the `#338` `BatchOperationRecord`.
  public let recordItemID: UUID?
  /// Owning server profile ID.
  public let serverID: UUID
  /// Canonical or fallback torrent ID.
  public let torrentID: TorrentID
  /// Redacted display name for in-memory results UI only.
  public let displayName: String
  /// Recorded outcome status.
  public let status: BatchOutcomeStatus
  /// Allowlisted failure or skip category, if any.
  public let failureCategory: BatchFailureCategory?
  /// Structured skip reason when excluded or rejected with detailed context.
  public let skipReason: FleetBatchSkipReason?

  /// Creates a per-task outcome.
  public init(
    id: FleetRowID,
    recordItemID: UUID? = nil,
    serverID: UUID,
    torrentID: TorrentID,
    displayName: String,
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory?,
    skipReason: FleetBatchSkipReason? = nil
  ) {
    self.id = id
    self.recordItemID = recordItemID
    self.serverID = serverID
    self.torrentID = torrentID
    self.displayName = SensitiveTextRedactor.redactSensitiveText(displayName)
    self.status = status
    self.failureCategory = failureCategory
    self.skipReason = skipReason
  }
}

/// Per-server result summary returned after executing a cross-server batch.
public struct FleetBatchServerResult: Identifiable, Equatable, Sendable {
  /// Owning server profile ID.
  public var id: UUID { serverID }
  /// Owning server profile ID.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Identifier of the `#338` `BatchOperationRecord` written for this server, if any.
  public let recordID: UUID?
  /// Individual task outcomes on this server.
  public let outcomes: [FleetBatchItemOutcome]
  /// True when remaining unsent work on this server was cancelled.
  public let wasCancelled: Bool

  /// Outcome count summary for this server.
  public var counts: BatchOutcomeCounts {
    FleetBatchExecutionResult.countOutcomes(outcomes)
  }

  /// Creates a per-server result.
  public init(
    serverID: UUID,
    serverName: String,
    recordID: UUID?,
    outcomes: [FleetBatchItemOutcome],
    wasCancelled: Bool
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.recordID = recordID
    self.outcomes = outcomes
    self.wasCancelled = wasCancelled
  }
}

/// Aggregated result of executing a cross-server batch action across servers.
public struct FleetBatchExecutionResult: Identifiable, Equatable, Sendable {
  /// Matches `parentBatchID`.
  public var id: UUID { parentBatchID }
  /// Correlation ID shared by all `#338` `BatchOperationRecord` entries in this execution.
  public let parentBatchID: UUID
  /// Action executed.
  public let action: FleetBatchActionKind
  /// Execution start timestamp.
  public let startedAt: Date
  /// Execution completion timestamp.
  public let finishedAt: Date
  /// Per-server execution outcomes.
  public let serverResults: [FleetBatchServerResult]
  /// True when cancellation interrupted or skipped work in this batch.
  public let wasCancelled: Bool

  /// All persisted `#338` record IDs created by this batch execution.
  public var recordIDs: [UUID] {
    serverResults.compactMap(\.recordID)
  }

  /// Aggregate outcome counts across all servers.
  public var totalCounts: BatchOutcomeCounts {
    var requested = 0
    var confirmed = 0
    var skipped = 0
    var failed = 0
    var unknown = 0
    for result in serverResults {
      let c = result.counts
      requested += c.requested
      confirmed += c.confirmed
      skipped += c.skipped
      failed += c.failed
      unknown += c.unknown
    }
    return BatchOutcomeCounts(
      requested: requested,
      confirmed: confirmed,
      skipped: skipped,
      failed: failed,
      unknown: unknown
    )
  }

  /// True when any item has an uncertain outcome requiring reconciliation before retry.
  public var hasUnknownItems: Bool {
    let counts = totalCounts
    return counts.unknown > 0 || counts.requested > 0
  }

  /// True when any item has a confirmed failure eligible for retry after reconciliation.
  public var hasFailedItems: Bool {
    totalCounts.failed > 0
  }

  /// Creates an execution result.
  public init(
    parentBatchID: UUID,
    action: FleetBatchActionKind,
    startedAt: Date,
    finishedAt: Date,
    serverResults: [FleetBatchServerResult],
    wasCancelled: Bool
  ) {
    self.parentBatchID = parentBatchID
    self.action = action
    self.startedAt = startedAt
    self.finishedAt = finishedAt
    self.serverResults = serverResults
    self.wasCancelled = wasCancelled
  }

  static func countOutcomes(_ outcomes: [FleetBatchItemOutcome]) -> BatchOutcomeCounts {
    var requested = 0
    var confirmed = 0
    var skipped = 0
    var failed = 0
    var unknown = 0
    for outcome in outcomes {
      switch outcome.status {
      case .requested: requested += 1
      case .confirmed: confirmed += 1
      case .skipped: skipped += 1
      case .failed: failed += 1
      case .unknown: unknown += 1
      }
    }
    return BatchOutcomeCounts(
      requested: requested,
      confirmed: confirmed,
      skipped: skipped,
      failed: failed,
      unknown: unknown
    )
  }
}

/// Result of reconciling uncertain records and building a retry preview for confirmed failures.
public enum FleetBatchRetryPreviewResult: Equatable, Sendable {
  /// Ready retry preview containing strictly confirmed-failed items.
  case ready(FleetBatchPreview)
  /// Retry is blocked because one or more records still have uncertain outcomes after reconcile.
  case blockedReconciliationRequired(unknownRecordIDs: [UUID])
  /// No confirmed-failed items remain eligible for retry.
  case nothingToRetry
  /// The supplied records do not belong to a supported cross-server batch action.
  case unsupportedAction
}
