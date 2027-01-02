import Foundation

/// Per-server preview snapshot supplied when building a `FleetBatchPreview`.
public struct FleetBatchServerPreviewContext: Sendable {
  /// Server profile metadata.
  public let profile: ServerProfile
  /// Monotonic connection generation for this server endpoint/session.
  public let connectionGeneration: UInt64
  /// Evaluated availability state (live, stale, connecting, disconnected, unmonitored).
  public let availability: FleetServerAvailability
  /// Last known PT Safe Mode state (`nil` when unverified).
  public let isPTSafe: Bool?
  /// Unsafe discovery protocols reported on the server, if any.
  public let unsafeProtocols: [String]

  /// Creates a server preview context.
  public init(
    profile: ServerProfile,
    connectionGeneration: UInt64,
    availability: FleetServerAvailability,
    isPTSafe: Bool? = nil,
    unsafeProtocols: [String] = []
  ) {
    self.profile = profile
    self.connectionGeneration = connectionGeneration
    self.availability = availability
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols
  }
}

/// Live server resolution result returned immediately before executing or retrying on a server.
public struct FleetBatchResolvedServer: Sendable {
  /// Current live server profile.
  public let profile: ServerProfile
  /// Current connection token derived from `profile`.
  public let connectionToken: String
  /// Current monotonic connection generation for this server.
  public let connectionGeneration: UInt64
  /// Current availability state (`nil` or non-live blocks execution when `!isAvailable`).
  public let isAvailable: Bool
  /// Optional explicit skip/block reason when `!isAvailable`.
  public let unavailableReason: FleetBatchSkipReason?
  /// Backend actor bound strictly to this server profile and isolated session.
  public let backend: (any TorrentBackend)?

  /// Creates a resolved server entry.
  public init(
    profile: ServerProfile,
    connectionToken: String? = nil,
    connectionGeneration: UInt64,
    isAvailable: Bool,
    unavailableReason: FleetBatchSkipReason? = nil,
    backend: (any TorrentBackend)?
  ) {
    self.profile = profile
    self.connectionToken = connectionToken ?? profile.fleetConnectionToken
    self.connectionGeneration = connectionGeneration
    self.isAvailable = isAvailable
    self.unavailableReason = unavailableReason
    self.backend = backend
  }
}

/// Live protection settings re-read before each Fleet batch chunk is validated or dispatched.
public struct FleetBatchProtectionPolicy: Equatable, Sendable {
  /// Whether PT Safe Mode must be verified before resuming torrents.
  public let ptSafeModeEnabled: Bool
  /// Whether to attempt enforcing PT Safe Mode when resuming on an unsafe server.
  public let enforcePTSafeModeIfUnsafe: Bool
  /// Current Hit & Run policy re-evaluated before pausing torrents.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Configured tracker profiles used for linked H&R overrides.
  public let trackerProfiles: [TrackerProfile]
  /// True when persisted tracker profiles failed to decode (fail closed for H&R checks).
  public let trackerProfilesUnreadable: Bool

  /// Creates a protection policy snapshot.
  public init(
    ptSafeModeEnabled: Bool = true,
    enforcePTSafeModeIfUnsafe: Bool = true,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    trackerProfiles: [TrackerProfile] = [],
    trackerProfilesUnreadable: Bool = false
  ) {
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.enforcePTSafeModeIfUnsafe = enforcePTSafeModeIfUnsafe
    self.hitAndRunPolicy = hitAndRunPolicy
    self.trackerProfiles = trackerProfiles
    self.trackerProfilesUnreadable = trackerProfilesUnreadable
  }

  /// Extracts the static protection policy fields from an execution configuration.
  public init(config: FleetBatchExecutionConfig) {
    self.init(
      ptSafeModeEnabled: config.ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: config.enforcePTSafeModeIfUnsafe,
      hitAndRunPolicy: config.hitAndRunPolicy,
      trackerProfiles: config.trackerProfiles,
      trackerProfilesUnreadable: config.trackerProfilesUnreadable
    )
  }
}

/// Execution policy parameters controlling safety checks and per-server concurrency limits.
public struct FleetBatchExecutionConfig: Sendable {
  /// Maximum number of distinct servers processed concurrently.
  public let maxConcurrentServers: Int
  /// Maximum number of torrent IDs dispatched in a single RPC request per server.
  public let maxChunkSizePerRequest: Int
  /// Timeout in seconds applied to PT Safe Mode verification requests.
  public let requestTimeout: TimeInterval
  /// Whether PT Safe Mode must be verified before resuming torrents.
  public let ptSafeModeEnabled: Bool
  /// Whether to attempt enforcing PT Safe Mode when resuming on an unsafe server.
  public let enforcePTSafeModeIfUnsafe: Bool
  /// Current Hit & Run policy re-evaluated before pausing torrents.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Configured tracker profiles used for linked H&R overrides.
  public let trackerProfiles: [TrackerProfile]
  /// True when persisted tracker profiles failed to decode (fail closed for H&R checks).
  public let trackerProfilesUnreadable: Bool

  /// Extracts the protection policy snapshot from this execution configuration.
  public var protectionPolicy: FleetBatchProtectionPolicy {
    FleetBatchProtectionPolicy(config: self)
  }

  /// Creates an execution configuration with safe defaults.
  public init(
    maxConcurrentServers: Int = 3,
    maxChunkSizePerRequest: Int = 50,
    requestTimeout: TimeInterval = FleetMonitor.defaultRequestTimeout,
    ptSafeModeEnabled: Bool = true,
    enforcePTSafeModeIfUnsafe: Bool = true,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    trackerProfiles: [TrackerProfile] = [],
    trackerProfilesUnreadable: Bool = false
  ) {
    self.maxConcurrentServers = max(1, maxConcurrentServers)
    self.maxChunkSizePerRequest = max(1, maxChunkSizePerRequest)
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0
      ? requestTimeout
      : FleetMonitor.defaultRequestTimeout
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.enforcePTSafeModeIfUnsafe = enforcePTSafeModeIfUnsafe
    self.hitAndRunPolicy = hitAndRunPolicy
    self.trackerProfiles = trackerProfiles
    self.trackerProfilesUnreadable = trackerProfilesUnreadable
  }

  /// Returns a copy of this configuration with live protection policy fields applied.
  public func applyingProtectionPolicy(
    _ policy: FleetBatchProtectionPolicy
  ) -> FleetBatchExecutionConfig {
    FleetBatchExecutionConfig(
      maxConcurrentServers: maxConcurrentServers,
      maxChunkSizePerRequest: maxChunkSizePerRequest,
      requestTimeout: requestTimeout,
      ptSafeModeEnabled: policy.ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: policy.enforcePTSafeModeIfUnsafe,
      hitAndRunPolicy: policy.hitAndRunPolicy,
      trackerProfiles: policy.trackerProfiles,
      trackerProfilesUnreadable: policy.trackerProfilesUnreadable
    )
  }
}

/// Runtime dependencies injected into `FleetBatchExecutor` for live app and test isolation.
public struct FleetBatchDependencies: Sendable {
  /// Re-resolves the live server profile, generation, availability, and backend by ID.
  public let resolveServer: @Sendable (UUID) async -> FleetBatchResolvedServer?
  /// Write-ahead `#338` batch operation log store.
  public let logStore: any BatchOperationLogStoring
  /// Cross-process/in-memory reannounce rate limiter.
  public let rateLimiter: ReannounceRateLimiter
  /// Deterministic clock provider.
  public let nowProvider: @Sendable () -> Date
  /// Optional hook invoked immediately before each server chunk RPC (used by tests for sync).
  public let beforeChunkDispatch: (@Sendable (UUID, [TorrentID]) async -> Void)?
  /// Optional hook invoked immediately after a server finishes (never switches active profile).
  public let onServerCompleted: (@Sendable (FleetBatchServerResult) async -> Void)?
  /// Optional live reader for protection settings; returning `nil` fails closed.
  public let liveProtectionPolicy: (@Sendable () async -> FleetBatchProtectionPolicy?)?

  /// Creates execution dependencies.
  public init(
    resolveServer: @escaping @Sendable (UUID) async -> FleetBatchResolvedServer?,
    logStore: any BatchOperationLogStoring,
    rateLimiter: ReannounceRateLimiter,
    nowProvider: @escaping @Sendable () -> Date = Date.init,
    beforeChunkDispatch: (@Sendable (UUID, [TorrentID]) async -> Void)? = nil,
    onServerCompleted: (@Sendable (FleetBatchServerResult) async -> Void)? = nil,
    liveProtectionPolicy: (@Sendable () async -> FleetBatchProtectionPolicy?)? = nil
  ) {
    self.resolveServer = resolveServer
    self.logStore = logStore
    self.rateLimiter = rateLimiter
    self.nowProvider = nowProvider
    self.beforeChunkDispatch = beforeChunkDispatch
    self.onServerCompleted = onServerCompleted
    self.liveProtectionPolicy = liveProtectionPolicy
  }
}

/// Pure preview builder, concurrency-limited executor, and reconciliation-first retry planner.
public enum FleetBatchExecutor: Sendable {
  /// Builds a frozen preview grouped by server without translating empty selections into all.
  public static func buildPreview(
    action: FleetBatchActionKind,
    targets: [FleetBatchTarget],
    servers: [UUID: FleetBatchServerPreviewContext],
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    trackerProfilesUnreadable: Bool = false,
    hasActiveTrackerOverrides: Bool = false,
    cooldownRetryAfterByServer: [UUID: [TorrentID: Int]] = [:],
    ptSafeModeEnabled: Bool = true,
    enforcePTSafeModeIfUnsafe: Bool = true,
    now: Date = Date(),
    parentBatchID: UUID? = nil,
    isRetryPreview: Bool = false
  ) -> FleetBatchPreview {
    guard !targets.isEmpty else {
      return FleetBatchPreview(
        action: action,
        createdAt: now,
        parentBatchID: parentBatchID,
        isRetryPreview: isRetryPreview,
        serverGroups: []
      )
    }

    let grouped = Dictionary(grouping: targets, by: \.serverID)
    let sortedServerIDs = grouped.keys.sorted { lhs, rhs in
      let leftName = servers[lhs]?.profile.name ?? lhs.uuidString
      let rightName = servers[rhs]?.profile.name ?? rhs.uuidString
      let compared = leftName.localizedStandardCompare(rightName)
      if compared != .orderedSame {
        return compared == .orderedAscending
      }
      return lhs.uuidString < rhs.uuidString
    }

    var serverGroups: [FleetBatchServerPreview] = []
    serverGroups.reserveCapacity(sortedServerIDs.count)

    for serverID in sortedServerIDs {
      guard let serverTargets = grouped[serverID], !serverTargets.isEmpty else { continue }
      let first = serverTargets[0]
      let context = servers[serverID]
      let serverName = context?.profile.name ?? L10n.string("Removed Server")
      let serverEngine = context?.profile.engine ?? .transmission
      let serverAvailability = context?.availability ?? .disconnected
      let serverSkipReason = evaluateServerPreviewSkip(
        target: first,
        context: context,
        action: action,
        ptSafeModeEnabled: ptSafeModeEnabled,
        enforcePTSafeModeIfUnsafe: enforcePTSafeModeIfUnsafe
      )

      var seenTorrentIDs = Set<TorrentID>()
      var previewItems: [FleetBatchPreviewItem] = []
      previewItems.reserveCapacity(serverTargets.count)

      for target in serverTargets {
        if let serverSkipReason {
          previewItems.append(
            FleetBatchPreviewItem(target: target, disposition: .skipped(serverSkipReason))
          )
          continue
        }
        if let context,
          context.profile.fleetConnectionToken != target.connectionToken
            || context.connectionGeneration != target.connectionGeneration
        {
          previewItems.append(
            FleetBatchPreviewItem(target: target, disposition: .skipped(.serverConnectionChanged))
          )
          continue
        }
        if !seenTorrentIDs.insert(target.torrentID).inserted {
          previewItems.append(
            FleetBatchPreviewItem(target: target, disposition: .skipped(.duplicateSelection))
          )
          continue
        }

        let itemSkip = evaluateItemPreviewSkip(
          target: target,
          action: action,
          hitAndRunPolicy: hitAndRunPolicy,
          trackerProfilesUnreadable: trackerProfilesUnreadable,
          hasActiveTrackerOverrides: hasActiveTrackerOverrides,
          cooldownSeconds: cooldownRetryAfterByServer[serverID]?[target.torrentID]
        )
        if let itemSkip {
          previewItems.append(
            FleetBatchPreviewItem(target: target, disposition: .skipped(itemSkip))
          )
        } else {
          previewItems.append(FleetBatchPreviewItem(target: target, disposition: .eligible))
        }
      }

      serverGroups.append(
        FleetBatchServerPreview(
          serverID: serverID,
          serverName: serverName,
          serverEngine: serverEngine,
          connectionToken: first.connectionToken,
          connectionGeneration: first.connectionGeneration,
          availability: serverAvailability,
          serverSkipReason: serverSkipReason,
          items: previewItems
        )
      )
    }

    return FleetBatchPreview(
      action: action,
      createdAt: now,
      parentBatchID: parentBatchID,
      isRetryPreview: isRetryPreview,
      serverGroups: serverGroups
    )
  }

  /// Executes a frozen preview with per-server concurrency limits, safety checks, and `#338` logs.
  ///
  /// Never switches the active profile and never invokes remove or delete RPC methods.
  public static func execute(
    preview: FleetBatchPreview,
    config: FleetBatchExecutionConfig,
    dependencies: FleetBatchDependencies
  ) async -> FleetBatchExecutionResult {
    let parentBatchID = UUID()
    let startedAt = dependencies.nowProvider()

    guard !preview.isEmptySelection, !preview.serverGroups.isEmpty else {
      return FleetBatchExecutionResult(
        parentBatchID: parentBatchID,
        action: preview.action,
        startedAt: startedAt,
        finishedAt: dependencies.nowProvider(),
        serverResults: [],
        wasCancelled: false
      )
    }

    let maxServers = max(1, config.maxConcurrentServers)
    let groups = preview.serverGroups
    let loggingFailureLatch = LoggingFailureLatch()
    var resultsByServerID: [UUID: FleetBatchServerResult] = [:]
    resultsByServerID.reserveCapacity(groups.count)

    await withTaskGroup(of: FleetBatchServerResult.self) { taskGroup in
      var nextIndex = 0

      func enqueueNext() {
        while nextIndex < groups.count {
          let group = groups[nextIndex]
          nextIndex += 1
          if loggingFailureLatch.isFailed {
            let stopped = buildLoggingFailedServerResult(
              group: group,
              decidedOutcomes: [:]
            )
            resultsByServerID[stopped.serverID] = stopped
            continue
          }
          if Task.isCancelled {
            let cancelled = recordAllEligibleAsReason(
              group: group,
              action: preview.action,
              reason: .cancelledBeforeSend,
              parentBatchID: parentBatchID,
              wasCancelled: true,
              dependencies: dependencies,
              loggingFailureLatch: loggingFailureLatch
            )
            resultsByServerID[cancelled.serverID] = cancelled
            continue
          }
          taskGroup.addTask {
            await executeServer(
              group: group,
              action: preview.action,
              parentBatchID: parentBatchID,
              config: config,
              dependencies: dependencies,
              loggingFailureLatch: loggingFailureLatch
            )
          }
          break
        }
      }

      var initialCount = 0
      while initialCount < maxServers && nextIndex < groups.count {
        enqueueNext()
        initialCount += 1
      }

      for await result in taskGroup {
        resultsByServerID[result.serverID] = result
        await dependencies.onServerCompleted?(result)
        enqueueNext()
      }
    }

    let orderedResults = groups.compactMap { resultsByServerID[$0.serverID] }
    let anyCancelled = orderedResults.contains(where: \.wasCancelled) || Task.isCancelled

    return FleetBatchExecutionResult(
      parentBatchID: parentBatchID,
      action: preview.action,
      startedAt: startedAt,
      finishedAt: dependencies.nowProvider(),
      serverResults: orderedResults,
      wasCancelled: anyCancelled
    )
  }

  /// Reconciles uncertain records first and builds a retry preview for confirmed failures only.
  public static func reconcileAndPrepareRetry(
    records: [BatchOperationRecord],
    dependencies: FleetBatchDependencies,
    config: FleetBatchExecutionConfig
  ) async -> FleetBatchRetryPreviewResult {
    guard !records.isEmpty else { return .nothingToRetry }
    let actions = Set(records.compactMap { FleetBatchActionKind(batchOperationKind: $0.kind) })
    guard actions.count == 1,
      let action = actions.first,
      records.allSatisfy({ FleetBatchActionKind(batchOperationKind: $0.kind) == action })
    else {
      return .unsupportedAction
    }

    var reconciledRecords: [BatchOperationRecord] = []
    reconciledRecords.reserveCapacity(records.count)
    var resolvedByServer: [UUID: FleetBatchResolvedServer] = [:]
    var liveTorrentsCache: [UUID: [TorrentID: Torrent]] = [:]
    var previewServers: [UUID: FleetBatchServerPreviewContext] = [:]

    // Group target IDs per server so each server is resolved and fetched once using the union.
    var targetIDsByServer: [UUID: Set<TorrentID>] = [:]
    var recordsByServer: [UUID: [BatchOperationRecord]] = [:]
    for record in records {
      targetIDsByServer[record.serverID, default: []].formUnion(record.items.map(\.torrentID))
      recordsByServer[record.serverID, default: []].append(record)
    }

    for (serverID, serverRecords) in recordsByServer {
      let resolved = await dependencies.resolveServer(serverID)
      resolvedByServer[serverID] = resolved
      if let resolved {
        previewServers[serverID] = FleetBatchServerPreviewContext(
          profile: resolved.profile,
          connectionGeneration: resolved.connectionGeneration,
          availability: resolved.isAvailable ? .live : .disconnected
        )
      }

      let hasMatchingBinding = serverRecords.contains { record in
        resolved.map { record.matchesServerBinding($0.profile) } ?? false
      }
      let targetIDs = Array(targetIDsByServer[serverID] ?? [])
      if hasMatchingBinding,
        let resolved,
        resolved.isAvailable,
        let backend = resolved.backend,
        !targetIDs.isEmpty
      {
        if let fetched = try? await fetchLiveTorrents(
          ids: targetIDs,
          using: backend,
          forceRefresh: true,
          requireInspectorDetails: action == .pause && backend.engineKind == .qbittorrent
            && config.hitAndRunPolicy.isEnabled
        ) {
          let unique = Dictionary(grouping: fetched, by: \.id)
            .compactMapValues { matches in matches.count == 1 ? matches[0] : nil }
          liveTorrentsCache[serverID] = unique
        }
      }
    }

    for record in records {
      let liveProfile = resolvedByServer[record.serverID]?.profile
      let liveByID = liveTorrentsCache[record.serverID]

      var current = record
      if current.needsReconciliation {
        let now = dependencies.nowProvider()
        let report = BatchOperationReconciler.reconcile(
          record: current,
          liveProfile: liveProfile,
          liveTorrentsByID: liveByID,
          now: now
        )
        if report.hasChanges {
          do {
            try dependencies.logStore.replaceRecord(report.updatedRecord, now: now)
            current = report.updatedRecord
          } catch {
            // Keep original uncertain record if persistence failed so retry stays blocked.
            current = record
          }
        }
      }
      reconciledRecords.append(current)
    }

    let stillUnknown = reconciledRecords.filter(\.needsReconciliation).map(\.id)
    if !stillUnknown.isEmpty {
      return .blockedReconciliationRequired(unknownRecordIDs: stillUnknown)
    }

    var retryTargets: [FleetBatchTarget] = []
    var cooldownByServer: [UUID: [TorrentID: Int]] = [:]

    for record in reconciledRecords {
      let resolvedProfile = previewServers[record.serverID]?.profile
      guard
        case .allowed = BatchOperationReconciler.retryEligibility(
          for: record,
          liveProfile: resolvedProfile
        )
      else {
        continue
      }
      guard let context = previewServers[record.serverID] else { continue }
      // Exclude non-canonical fallback IDs: original names are not persisted, so live names
      // cannot prove identity across daemon restarts or ID reuse.
      let failedItems = record.items.filter {
        $0.status == .failed && $0.torrentID.isCanonicalInfoHash
      }
      let liveMap = liveTorrentsCache[record.serverID]

      if action == .reannounce && !failedItems.isEmpty {
        let partition = await dependencies.rateLimiter.partitionAllowed(
          profileID: record.serverID,
          torrentIDs: failedItems.map(\.torrentID),
          now: dependencies.nowProvider()
        )
        if !partition.skipped.isEmpty {
          var existing = cooldownByServer[record.serverID] ?? [:]
          for skipped in partition.skipped {
            existing[skipped.id] = max(existing[skipped.id] ?? 0, skipped.retryAfterSeconds)
          }
          cooldownByServer[record.serverID] = existing
        }
      }

      for item in failedItems {
        let liveTorrent = liveMap?[item.torrentID]
        let displayName = liveTorrent?.name ?? item.redactedIdentifierLabel
        let rowID = FleetRowID(
          serverID: record.serverID,
          connectionGeneration: context.connectionGeneration,
          torrentID: item.torrentID
        )
        retryTargets.append(
          FleetBatchTarget(
            rowID: rowID,
            serverID: record.serverID,
            connectionToken: record.serverConnectionToken,
            connectionGeneration: context.connectionGeneration,
            torrentID: item.torrentID,
            fallbackExpectedName: nil,
            displayName: displayName,
            observedStatus: liveTorrent.flatMap { $0.telemetry.status ? $0.status : nil },
            observedHitAndRunState: nil,
            observedAvailability: context.availability
          )
        )
      }
    }

    guard !retryTargets.isEmpty else {
      return .nothingToRetry
    }

    guard
      let effectiveConfig = await resolveExecutionConfig(base: config, dependencies: dependencies)
    else {
      return .nothingToRetry
    }
    let preview = buildPreview(
      action: action,
      targets: retryTargets,
      servers: previewServers,
      hitAndRunPolicy: effectiveConfig.hitAndRunPolicy,
      trackerProfilesUnreadable: effectiveConfig.trackerProfilesUnreadable,
      hasActiveTrackerOverrides: !effectiveConfig.hitAndRunPolicy.trackerOverrides.isEmpty
        || effectiveConfig.trackerProfiles.contains { $0.linkedHitAndRunOverrideID != nil },
      cooldownRetryAfterByServer: cooldownByServer,
      ptSafeModeEnabled: effectiveConfig.ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: effectiveConfig.enforcePTSafeModeIfUnsafe,
      now: dependencies.nowProvider(),
      parentBatchID: reconciledRecords.first?.parentBatchID ?? reconciledRecords.first?.id,
      isRetryPreview: true
    )

    guard preview.totalSelectedCount > 0 else {
      return .nothingToRetry
    }
    return .ready(preview)
  }

  // MARK: - Preview Helpers

  private static func evaluateServerPreviewSkip(
    target: FleetBatchTarget,
    context: FleetBatchServerPreviewContext?,
    action: FleetBatchActionKind,
    ptSafeModeEnabled: Bool,
    enforcePTSafeModeIfUnsafe: Bool
  ) -> FleetBatchSkipReason? {
    guard let context else { return .serverMissing }
    if context.profile.fleetConnectionToken != target.connectionToken
      || context.connectionGeneration != target.connectionGeneration
    {
      return .serverConnectionChanged
    }
    switch context.availability {
    case .live:
      break
    case .stale:
      return .serverStale
    case .unmonitored:
      return .serverUnmonitored
    case .disconnected, .connecting:
      return .serverDisconnected
    }
    if action.requiresPTSafeMode && ptSafeModeEnabled && !enforcePTSafeModeIfUnsafe
      && context.isPTSafe == false
    {
      return .ptSafeModeBlocked(unsafeProtocols: context.unsafeProtocols)
    }
    return nil
  }

  private static func evaluateItemPreviewSkip(
    target: FleetBatchTarget,
    action: FleetBatchActionKind,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerProfilesUnreadable: Bool,
    hasActiveTrackerOverrides: Bool,
    cooldownSeconds: Int?
  ) -> FleetBatchSkipReason? {
    switch action {
    case .pause:
      if target.observedStatus?.isPaused == true {
        return .alreadyInDesiredState
      }
      if hitAndRunPolicy.isEnabled {
        if target.observedHitAndRunState == .protected {
          return .hitAndRunProtected(remainingSummary: nil)
        }
        if target.observedHitAndRunState == .unknown {
          return .hitAndRunUnverified
        }
        if trackerProfilesUnreadable && hasActiveTrackerOverrides {
          return .hitAndRunUnverified
        }
      }
      return nil

    case .resume:
      if let status = target.observedStatus, !status.isPaused {
        return .alreadyInDesiredState
      }
      return nil

    case .verify:
      if target.observedStatus == .check || target.observedStatus == .checkWait {
        return .alreadyInDesiredState
      }
      return nil

    case .reannounce:
      if let cooldownSeconds, cooldownSeconds > 0 {
        return .reannounceCooldown(retryAfterSeconds: cooldownSeconds)
      }
      return nil
    }
  }

  // MARK: - Server Execution

  private final class LoggingFailureLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false

    func markFailed() {
      lock.lock()
      didFail = true
      lock.unlock()
    }

    var isFailed: Bool {
      lock.lock()
      defer { lock.unlock() }
      return didFail
    }
  }

  private static func executeServer(
    group: FleetBatchServerPreview,
    action: FleetBatchActionKind,
    parentBatchID: UUID,
    config: FleetBatchExecutionConfig,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) async -> FleetBatchServerResult {
    if loggingFailureLatch.isFailed {
      return buildLoggingFailedServerResult(group: group, decidedOutcomes: [:])
    }

    if Task.isCancelled {
      return recordAllEligibleAsReason(
        group: group,
        action: action,
        reason: .cancelledBeforeSend,
        parentBatchID: parentBatchID,
        wasCancelled: true,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    // Separate items already skipped in preview from items awaiting live re-verification.
    var decidedOutcomes: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)] =
      [:]
    var candidateItems: [FleetBatchPreviewItem] = []

    for item in group.items {
      if let reason = item.skipReason {
        decidedOutcomes[item.id] = (reason.preSendOutcomeStatus, reason)
      } else {
        candidateItems.append(item)
      }
    }

    guard !candidateItems.isEmpty else {
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    // Re-resolve live server profile, connection token, generation, and backend.
    guard let resolved = await dependencies.resolveServer(group.serverID) else {
      for item in candidateItems {
        decidedOutcomes[item.id] = (.skipped, .serverMissing)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    guard resolved.profile.engine == group.serverEngine,
      resolved.connectionToken == group.connectionToken,
      resolved.connectionGeneration == group.connectionGeneration
    else {
      for item in candidateItems {
        decidedOutcomes[item.id] = (.skipped, .serverConnectionChanged)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    guard resolved.isAvailable, let backend = resolved.backend else {
      let reason = resolved.unavailableReason ?? .serverDisconnected
      for item in candidateItems {
        decidedOutcomes[item.id] = (reason.preSendOutcomeStatus, reason)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    if Task.isCancelled {
      for item in candidateItems {
        decidedOutcomes[item.id] = (.skipped, .cancelledBeforeSend)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: true,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    // Re-read live protection settings before validating (covers queued servers too).
    guard
      let initialConfig = await resolveExecutionConfig(base: config, dependencies: dependencies)
    else {
      if loggingFailureLatch.isFailed {
        return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
      }
      for item in candidateItems {
        decidedOutcomes[item.id] = (.skipped, .serverMissing)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }
    if loggingFailureLatch.isFailed {
      return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
    }
    if Task.isCancelled {
      for item in candidateItems {
        decidedOutcomes[item.id] = (.skipped, .cancelledBeforeSend)
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: true,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    // Read-only live torrent inventory fetch, identity check, and per-task safety checks.
    let initialRevalidation = await revalidateItems(
      items: candidateItems,
      action: action,
      config: initialConfig,
      backend: backend
    )
    for (rowID, outcome) in initialRevalidation.decided {
      decidedOutcomes[rowID] = outcome
    }
    if initialRevalidation.shouldStopServer {
      if let abort = initialRevalidation.abortReason {
        for item in candidateItems where decidedOutcomes[item.id] == nil {
          decidedOutcomes[item.id] = abort
        }
      }
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: initialRevalidation.wasCancelled,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    var readyItems = initialRevalidation.readyItems
    let initialValidatedConfig = initialConfig
    var ptSafeModeVerifiedForInitialChunk = false

    // Verify/enforce PT Safe Mode before resuming on this server.
    if action.requiresPTSafeMode && !readyItems.isEmpty {
      // Re-read live policy before initial PT Safe Mode check in case settings changed mid-fetch.
      guard
        let preInitialSafetyConfig = await resolveExecutionConfig(
          base: config,
          dependencies: dependencies
        )
      else {
        if loggingFailureLatch.isFailed {
          return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
        }
        for item in readyItems {
          decidedOutcomes[item.id] = (.skipped, .serverMissing)
        }
        return persistSummaryOnlyResult(
          group: group,
          action: action,
          decidedOutcomes: decidedOutcomes,
          parentBatchID: parentBatchID,
          wasCancelled: false,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
      }
      if loggingFailureLatch.isFailed {
        return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
      }
      if Task.isCancelled {
        for item in readyItems {
          decidedOutcomes[item.id] = (.skipped, .cancelledBeforeSend)
        }
        return persistSummaryOnlyResult(
          group: group,
          action: action,
          decidedOutcomes: decidedOutcomes,
          parentBatchID: parentBatchID,
          wasCancelled: true,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
      }

      if preInitialSafetyConfig.ptSafeModeEnabled {
        let safetyOutcome = await verifyPTSafeModeForDispatch(
          group: group,
          config: preInitialSafetyConfig,
          backend: backend,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        switch safetyOutcome {
        case .verified:
          ptSafeModeVerifiedForInitialChunk = true
        case .loggingFailed:
          return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
        case .cancelled:
          for item in readyItems {
            decidedOutcomes[item.id] = (.skipped, .cancelledBeforeSend)
          }
          return persistSummaryOnlyResult(
            group: group,
            action: action,
            decidedOutcomes: decidedOutcomes,
            parentBatchID: parentBatchID,
            wasCancelled: true,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
        case .blocked(let blockReason):
          for item in readyItems {
            decidedOutcomes[item.id] = (.failed, blockReason)
          }
          return persistSummaryOnlyResult(
            group: group,
            action: action,
            decidedOutcomes: decidedOutcomes,
            parentBatchID: parentBatchID,
            wasCancelled: false,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
        }
      }
    }

    // Pre-partition reannounce cooldowns so skipped items appear cleanly in write-ahead intent.
    if action.checksCooldown && !readyItems.isEmpty {
      let partition = await dependencies.rateLimiter.partitionAllowed(
        profileID: group.serverID,
        torrentIDs: readyItems.map(\.target.torrentID),
        now: dependencies.nowProvider()
      )
      if !partition.skipped.isEmpty {
        let skippedByID = Dictionary(
          partition.skipped.map { ($0.id, $0.retryAfterSeconds) },
          uniquingKeysWith: { max($0, $1) }
        )
        var allowedReady: [FleetBatchPreviewItem] = []
        for item in readyItems {
          if let retryAfter = skippedByID[item.target.torrentID] {
            decidedOutcomes[item.id] = (
              .skipped, .reannounceCooldown(retryAfterSeconds: retryAfter)
            )
          } else {
            allowedReady.append(item)
          }
        }
        readyItems = allowedReady
      }
    }

    guard !readyItems.isEmpty else {
      return persistSummaryOnlyResult(
        group: group,
        action: action,
        decidedOutcomes: decidedOutcomes,
        parentBatchID: parentBatchID,
        wasCancelled: false,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
    }

    if loggingFailureLatch.isFailed {
      return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
    }

    // Write-ahead #338 intent logging BEFORE dispatching any mutating RPC.
    let now = dependencies.nowProvider()
    var recordItems: [BatchOperationItem] = []
    var recordItemIDByRowID: [FleetRowID: UUID] = [:]
    recordItems.reserveCapacity(group.items.count)

    for item in group.items {
      let opItem: BatchOperationItem
      if let decided = decidedOutcomes[item.id] {
        opItem = BatchOperationItem(
          torrentID: item.target.torrentID,
          status: decided.status,
          failureCategory: decided.reason.failureCategory,
          updatedAt: now
        )
      } else {
        opItem = BatchOperationItem(
          torrentID: item.target.torrentID,
          status: .requested,
          updatedAt: now
        )
      }
      recordItemIDByRowID[item.id] = opItem.id
      recordItems.append(opItem)
    }

    let intentRecord = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: resolved.profile.id,
      serverEngine: resolved.profile.engine,
      serverConnectionToken: resolved.connectionToken,
      kind: action.batchOperationKind,
      items: recordItems,
      parentBatchID: parentBatchID
    )

    do {
      try dependencies.logStore.recordIntent(intentRecord, now: now)
    } catch {
      // Fail closed across the batch: do NOT dispatch mutating RPCs after intent failure.
      loggingFailureLatch.markFailed()
      return buildLoggingFailedServerResult(group: group, decidedOutcomes: decidedOutcomes)
    }

    // Dispatch chunks sequentially per server (per-server concurrency strictly capped at 1).
    let chunkSize: Int
    if action.checksCooldown {
      chunkSize = max(1, min(config.maxChunkSizePerRequest, dependencies.rateLimiter.maxBatchSize))
    } else {
      chunkSize = max(1, config.maxChunkSizePerRequest)
    }
    var finalByRowID:
      [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )] = [:]
    for (rowID, decided) in decidedOutcomes {
      finalByRowID[rowID] = (decided.status, decided.reason.failureCategory, decided.reason)
    }

    var wasCancelled = false
    var chunkStart = 0

    while chunkStart < readyItems.count {
      let chunkEnd = min(chunkStart + chunkSize, readyItems.count)
      let chunk = Array(readyItems[chunkStart..<chunkEnd])
      let remaining = readyItems[chunkEnd..<readyItems.count]

      if Task.isCancelled {
        wasCancelled = true
        let unsent = combineWithRemaining(chunk, remaining)
        let persisted = markUnsent(
          items: unsent,
          reason: .cancelledBeforeSend,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
        break
      }

      if loggingFailureLatch.isFailed {
        markUnsentAfterLoggingFailure(
          items: combineWithRemaining(chunk, remaining),
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
        break
      }

      // Re-resolve server immediately before every chunk RPC.
      let preDispatchServer = await dependencies.resolveServer(group.serverID)
      guard let preDispatchServer,
        preDispatchServer.profile.engine == group.serverEngine,
        preDispatchServer.connectionToken == group.connectionToken,
        preDispatchServer.connectionGeneration == group.connectionGeneration,
        preDispatchServer.isAvailable,
        let dispatchBackend = preDispatchServer.backend
      else {
        let reason: FleetBatchSkipReason
        if preDispatchServer == nil {
          reason = .serverMissing
        } else if preDispatchServer?.isAvailable == false {
          reason = preDispatchServer?.unavailableReason ?? .serverDisconnected
        } else {
          reason = .serverConnectionChanged
        }
        let unsent = combineWithRemaining(chunk, remaining)
        let persisted = markUnsent(
          items: unsent,
          reason: reason,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
        break
      }

      var currentDispatchBackend = dispatchBackend
      var dispatchItems = chunk
      guard
        let liveChunkConfig = await resolveExecutionConfig(
          base: config,
          dependencies: dependencies
        )
      else {
        let unsent = combineWithRemaining(dispatchItems, remaining)
        let persisted = markUnsent(
          items: unsent,
          reason: .serverMissing,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
        break
      }
      var chunkConfig = liveChunkConfig
      var validatedPauseConfig = initialValidatedConfig
      if loggingFailureLatch.isFailed {
        markUnsentAfterLoggingFailure(
          items: combineWithRemaining(dispatchItems, remaining),
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
        break
      }
      if Task.isCancelled {
        wasCancelled = true
        let unsent = combineWithRemaining(dispatchItems, remaining)
        let persisted = markUnsent(
          items: unsent,
          reason: .cancelledBeforeSend,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
        break
      }

      var didVerifyPTSafeModeForChunk = chunkStart == 0 && ptSafeModeVerifiedForInitialChunk
      let shouldRevalidateChunk =
        chunkStart > 0
        || (action == .pause
          && needsPausePolicyRecheck(from: validatedPauseConfig, to: chunkConfig))

      // Refresh live target safety evidence for chunks after the first, or if H&R changed.
      if shouldRevalidateChunk {
        let revalidation = await revalidateItems(
          items: dispatchItems,
          action: action,
          config: chunkConfig,
          backend: currentDispatchBackend
        )
        let shouldStop = recordRevalidationStep(
          revalidation,
          chunk: dispatchItems,
          remaining: remaining,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          wasCancelled: &wasCancelled,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if shouldStop {
          break
        }
        validatedPauseConfig = chunkConfig
        dispatchItems = revalidation.readyItems
        guard !dispatchItems.isEmpty else {
          chunkStart = chunkEnd
          continue
        }
      }

      // Re-read live policy right before PT Safe Mode enforcement on unsent chunks.
      if action.requiresPTSafeMode {
        guard
          let preSafetyConfig = await resolveExecutionConfig(
            base: config,
            dependencies: dependencies
          )
        else {
          let unsent = combineWithRemaining(dispatchItems, remaining)
          let persisted = markUnsent(
            items: unsent,
            reason: .serverMissing,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: unsent,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
          }
          break
        }
        chunkConfig = preSafetyConfig
        if loggingFailureLatch.isFailed {
          markUnsentAfterLoggingFailure(
            items: combineWithRemaining(dispatchItems, remaining),
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
          break
        }
        if Task.isCancelled {
          wasCancelled = true
          let unsent = combineWithRemaining(dispatchItems, remaining)
          let persisted = markUnsent(
            items: unsent,
            reason: .cancelledBeforeSend,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: unsent,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
          }
          break
        }

        if chunkConfig.ptSafeModeEnabled && !didVerifyPTSafeModeForChunk {
          let safetyResult = await runPTSafeModeGate(
            group: group,
            config: chunkConfig,
            dispatchItems: dispatchItems,
            remaining: remaining,
            backend: currentDispatchBackend,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            wasCancelled: &wasCancelled,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          guard let postSafetyBackend = safetyResult else {
            break
          }
          currentDispatchBackend = postSafetyBackend
          didVerifyPTSafeModeForChunk = true
        }
      }

      // Reserve reannounce cooldown atomically immediately before RPC dispatch.
      var activeReservation: ReannounceBatchReservation?
      if action.checksCooldown {
        do {
          let reservation = try await dependencies.rateLimiter.reserveBatch(
            profileID: group.serverID,
            torrentIDs: dispatchItems.map(\.target.torrentID),
            now: dependencies.nowProvider()
          )
          activeReservation = reservation
          if !reservation.skipped.isEmpty {
            let skippedMap = Dictionary(
              reservation.skipped.map { ($0.id, $0.retryAfterSeconds) },
              uniquingKeysWith: { max($0, $1) }
            )
            var skippedUpdates: [UUID: BatchOperationItemUpdate] = [:]
            var skippedItems: [FleetBatchPreviewItem] = []
            var allowedChunk: [FleetBatchPreviewItem] = []
            for item in dispatchItems {
              if let retryAfter = skippedMap[item.target.torrentID] {
                let reason = FleetBatchSkipReason.reannounceCooldown(retryAfterSeconds: retryAfter)
                skippedItems.append(item)
                if let recItemID = recordItemIDByRowID[item.id] {
                  skippedUpdates[recItemID] = BatchOperationItemUpdate(
                    status: .skipped,
                    failureCategory: reason.failureCategory
                  )
                }
              } else {
                allowedChunk.append(item)
              }
            }
            if !skippedUpdates.isEmpty {
              do {
                try dependencies.logStore.updateItemStatuses(
                  recordID: intentRecord.id,
                  updates: skippedUpdates,
                  now: dependencies.nowProvider()
                )
              } catch {
                loggingFailureLatch.markFailed()
                if let activeReservation {
                  await dependencies.rateLimiter.releaseReservation(
                    activeReservation,
                    now: dependencies.nowProvider()
                  )
                }
                markUnsentAfterLoggingFailure(
                  items: combineWithRemaining(dispatchItems, remaining),
                  recordID: intentRecord.id,
                  recordItemIDByRowID: recordItemIDByRowID,
                  finalByRowID: &finalByRowID,
                  dependencies: dependencies
                )
                break
              }
            }
            for item in skippedItems {
              if let retryAfter = skippedMap[item.target.torrentID] {
                let reason = FleetBatchSkipReason.reannounceCooldown(retryAfterSeconds: retryAfter)
                finalByRowID[item.id] = (.skipped, reason.failureCategory, reason)
              }
            }
            dispatchItems = allowedChunk
          }
          let allowedSet = Set(reservation.allowed)
          let truncatedItems = dispatchItems.filter { !allowedSet.contains($0.target.torrentID) }
          if !truncatedItems.isEmpty {
            let allowedItems = dispatchItems.filter { allowedSet.contains($0.target.torrentID) }
            let persisted = markUnsent(
              items: truncatedItems,
              reason: .unverifiedTarget,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies,
              loggingFailureLatch: loggingFailureLatch
            )
            if !persisted {
              if let activeReservation {
                await dependencies.rateLimiter.releaseReservation(
                  activeReservation,
                  now: dependencies.nowProvider()
                )
              }
              markUnsentAfterLoggingFailure(
                items: combineWithRemaining(truncatedItems + allowedItems, remaining),
                recordID: intentRecord.id,
                recordItemIDByRowID: recordItemIDByRowID,
                finalByRowID: &finalByRowID,
                dependencies: dependencies
              )
              break
            }
            dispatchItems = allowedItems
          }
        } catch {
          let persisted = markUnsent(
            items: dispatchItems,
            reason: .unverifiedTarget,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: combineWithRemaining(dispatchItems, remaining),
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
            break
          }
          chunkStart = chunkEnd
          continue
        }
      }

      guard !dispatchItems.isEmpty else {
        chunkStart = chunkEnd
        continue
      }

      var dispatchIDs = dispatchItems.map(\.target.torrentID)
      await dependencies.beforeChunkDispatch?(group.serverID, dispatchIDs)

      // Final cancellation check immediately before calling backend RPC.
      if Task.isCancelled {
        if let activeReservation {
          await dependencies.rateLimiter.releaseReservation(
            activeReservation,
            now: dependencies.nowProvider()
          )
        }
        wasCancelled = true
        let unsent = combineWithRemaining(dispatchItems, remaining)
        let persisted = markUnsent(
          items: unsent,
          reason: .cancelledBeforeSend,
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
        break
      }

      // Stop before dispatching if another server tripped a batch logging failure.
      if loggingFailureLatch.isFailed {
        if let activeReservation {
          await dependencies.rateLimiter.releaseReservation(
            activeReservation,
            now: dependencies.nowProvider()
          )
        }
        markUnsentAfterLoggingFailure(
          items: combineWithRemaining(dispatchItems, remaining),
          recordID: intentRecord.id,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
        break
      }

      // Re-check live protection settings after beforeChunkDispatch and right before RPC send.
      var abortedAfterHook = false
      let maxPostHookRechecks = 2
      var postHookAttempts = 0
      while !dispatchItems.isEmpty {
        guard
          let postHookConfig = await resolveExecutionConfig(
            base: config,
            dependencies: dependencies
          )
        else {
          if let activeReservation {
            await dependencies.rateLimiter.releaseReservation(
              activeReservation,
              now: dependencies.nowProvider()
            )
          }
          let unsent = combineWithRemaining(dispatchItems, remaining)
          let persisted = markUnsent(
            items: unsent,
            reason: .serverMissing,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: unsent,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
          }
          abortedAfterHook = true
          break
        }
        if Task.isCancelled {
          if let activeReservation {
            await dependencies.rateLimiter.releaseReservation(
              activeReservation,
              now: dependencies.nowProvider()
            )
          }
          wasCancelled = true
          let unsent = combineWithRemaining(dispatchItems, remaining)
          let persisted = markUnsent(
            items: unsent,
            reason: .cancelledBeforeSend,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: unsent,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
          }
          abortedAfterHook = true
          break
        }
        if loggingFailureLatch.isFailed {
          if let activeReservation {
            await dependencies.rateLimiter.releaseReservation(
              activeReservation,
              now: dependencies.nowProvider()
            )
          }
          markUnsentAfterLoggingFailure(
            items: combineWithRemaining(dispatchItems, remaining),
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
          abortedAfterHook = true
          break
        }

        let needsHRRecheck =
          action == .pause
          && needsPausePolicyRecheck(from: validatedPauseConfig, to: postHookConfig)
        let needsSafetyRecheck =
          action.requiresPTSafeMode
          && postHookConfig.ptSafeModeEnabled
          && !didVerifyPTSafeModeForChunk

        guard needsHRRecheck || needsSafetyRecheck else {
          chunkConfig = postHookConfig
          break
        }

        if postHookAttempts >= maxPostHookRechecks {
          if let activeReservation {
            await dependencies.rateLimiter.releaseReservation(
              activeReservation,
              now: dependencies.nowProvider()
            )
          }
          let failReason: FleetBatchSkipReason =
            needsSafetyRecheck ? .ptSafeModeUnverified : .hitAndRunUnverified
          let unsent = combineWithRemaining(dispatchItems, remaining)
          let persisted = markUnsent(
            items: unsent,
            reason: failReason,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if !persisted {
            markUnsentAfterLoggingFailure(
              items: unsent,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies
            )
          }
          abortedAfterHook = true
          break
        }
        postHookAttempts += 1
        chunkConfig = postHookConfig

        if needsHRRecheck {
          let revalidation = await revalidateItems(
            items: dispatchItems,
            action: action,
            config: chunkConfig,
            backend: currentDispatchBackend
          )
          let shouldStop = recordRevalidationStep(
            revalidation,
            chunk: dispatchItems,
            remaining: remaining,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            wasCancelled: &wasCancelled,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          if shouldStop {
            if let activeReservation {
              await dependencies.rateLimiter.releaseReservation(
                activeReservation,
                now: dependencies.nowProvider()
              )
            }
            abortedAfterHook = true
            break
          }
          validatedPauseConfig = chunkConfig
          dispatchItems = revalidation.readyItems
          dispatchIDs = dispatchItems.map(\.target.torrentID)
          if dispatchItems.isEmpty {
            break
          }
        }

        if needsSafetyRecheck {
          let safetyResult = await runPTSafeModeGate(
            group: group,
            config: chunkConfig,
            dispatchItems: dispatchItems,
            remaining: remaining,
            backend: currentDispatchBackend,
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            wasCancelled: &wasCancelled,
            dependencies: dependencies,
            loggingFailureLatch: loggingFailureLatch
          )
          guard let postSafetyBackend = safetyResult else {
            if let activeReservation {
              await dependencies.rateLimiter.releaseReservation(
                activeReservation,
                now: dependencies.nowProvider()
              )
            }
            abortedAfterHook = true
            break
          }
          currentDispatchBackend = postSafetyBackend
          didVerifyPTSafeModeForChunk = true
        }
      }

      if abortedAfterHook {
        break
      }
      guard !dispatchItems.isEmpty else {
        chunkStart = chunkEnd
        continue
      }

      do {
        try await dispatchAction(action, ids: dispatchIDs, using: currentDispatchBackend)
        if let activeReservation {
          await dependencies.rateLimiter.commitReservation(
            activeReservation,
            now: dependencies.nowProvider()
          )
        }
        var updates: [UUID: BatchOperationItemUpdate] = [:]
        updates.reserveCapacity(dispatchItems.count)
        for item in dispatchItems {
          if let recItemID = recordItemIDByRowID[item.id] {
            updates[recItemID] = BatchOperationItemUpdate(status: .confirmed, failureCategory: nil)
          }
        }
        do {
          try dependencies.logStore.updateItemStatuses(
            recordID: intentRecord.id,
            updates: updates,
            now: dependencies.nowProvider()
          )
          for item in dispatchItems {
            finalByRowID[item.id] = (.confirmed, nil, nil)
          }
        } catch {
          // Never report confirmed success without persisted outcome evidence (#338).
          loggingFailureLatch.markFailed()
          for item in dispatchItems {
            finalByRowID[item.id] = (.unknown, .loggingFailed, .loggingFailed)
          }
          markUnsentAfterLoggingFailure(
            items: materializeRemaining(remaining),
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
          break
        }
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        if let activeReservation, !category.isUncertainAfterDispatch {
          await dependencies.rateLimiter.releaseReservation(
            activeReservation,
            now: dependencies.nowProvider()
          )
        }
        let status: BatchOutcomeStatus = category.isUncertainAfterDispatch ? .unknown : .failed
        let reason: FleetBatchSkipReason =
          category == .profileChanged
          ? .serverConnectionChanged
          : .rpcError(category: category)
        var updates: [UUID: BatchOperationItemUpdate] = [:]
        updates.reserveCapacity(dispatchItems.count)
        for item in dispatchItems {
          if let recItemID = recordItemIDByRowID[item.id] {
            updates[recItemID] = BatchOperationItemUpdate(
              status: status,
              failureCategory: category
            )
          }
        }
        do {
          try dependencies.logStore.updateItemStatuses(
            recordID: intentRecord.id,
            updates: updates,
            now: dependencies.nowProvider()
          )
          for item in dispatchItems {
            finalByRowID[item.id] = (status, category, reason)
          }
        } catch {
          loggingFailureLatch.markFailed()
          for item in dispatchItems {
            finalByRowID[item.id] = (.unknown, .loggingFailed, .loggingFailed)
          }
          if Task.isCancelled || error is CancellationError || category == .cancelled {
            wasCancelled = true
          }
          markUnsentAfterLoggingFailure(
            items: materializeRemaining(remaining),
            recordID: intentRecord.id,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
          break
        }

        if Task.isCancelled || error is CancellationError || category == .cancelled {
          wasCancelled = true
          if !remaining.isEmpty {
            let unsent = materializeRemaining(remaining)
            let persisted = markUnsent(
              items: unsent,
              reason: .cancelledBeforeSend,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies,
              loggingFailureLatch: loggingFailureLatch
            )
            if !persisted {
              markUnsentAfterLoggingFailure(
                items: unsent,
                recordID: intentRecord.id,
                recordItemIDByRowID: recordItemIDByRowID,
                finalByRowID: &finalByRowID,
                dependencies: dependencies
              )
            }
          }
          break
        }
        if category == .profileChanged {
          if !remaining.isEmpty {
            let unsent = materializeRemaining(remaining)
            let persisted = markUnsent(
              items: unsent,
              reason: .serverConnectionChanged,
              recordID: intentRecord.id,
              recordItemIDByRowID: recordItemIDByRowID,
              finalByRowID: &finalByRowID,
              dependencies: dependencies,
              loggingFailureLatch: loggingFailureLatch
            )
            if !persisted {
              markUnsentAfterLoggingFailure(
                items: unsent,
                recordID: intentRecord.id,
                recordItemIDByRowID: recordItemIDByRowID,
                finalByRowID: &finalByRowID,
                dependencies: dependencies
              )
            }
          }
          break
        }
      }

      chunkStart = chunkEnd
    }

    let outcomes = group.items.map { item -> FleetBatchItemOutcome in
      let entry = finalByRowID[item.id] ?? (.unknown, .unknown, .unverifiedTarget)
      return FleetBatchItemOutcome(
        id: item.id,
        recordItemID: recordItemIDByRowID[item.id],
        serverID: group.serverID,
        torrentID: item.target.torrentID,
        displayName: item.target.displayName,
        status: entry.status,
        failureCategory: entry.failureCategory,
        skipReason: entry.skipReason
      )
    }

    return FleetBatchServerResult(
      serverID: group.serverID,
      serverName: group.serverName,
      recordID: intentRecord.id,
      outcomes: outcomes,
      wasCancelled: wasCancelled
    )
  }

  private struct TargetRevalidationResult {
    let readyItems: [FleetBatchPreviewItem]
    let decided: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)]
    let abortReason: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)?
    let wasCancelled: Bool
    let shouldStopServer: Bool
  }

  private enum PTSafeModeCheckOutcome: Equatable {
    case verified
    case cancelled
    case loggingFailed
    case blocked(FleetBatchSkipReason)
  }

  private static func resolveExecutionConfig(
    base config: FleetBatchExecutionConfig,
    dependencies: FleetBatchDependencies
  ) async -> FleetBatchExecutionConfig? {
    guard let reader = dependencies.liveProtectionPolicy else {
      return config
    }
    guard let live = await reader() else {
      return nil
    }
    return config.applyingProtectionPolicy(live)
  }

  private static func needsPausePolicyRecheck(
    from previous: FleetBatchExecutionConfig,
    to current: FleetBatchExecutionConfig
  ) -> Bool {
    guard current.hitAndRunPolicy.isEnabled else { return false }
    return previous.hitAndRunPolicy != current.hitAndRunPolicy
      || previous.trackerProfiles != current.trackerProfiles
      || previous.trackerProfilesUnreadable != current.trackerProfilesUnreadable
  }

  /// Optional probe invoked when remaining unsent targets are materialized on a stop path.
  @TaskLocal static var remainingMaterializationObserver: (@Sendable (Int) -> Void)?

  private static func materializeRemaining(
    _ remaining: ArraySlice<FleetBatchPreviewItem>
  ) -> [FleetBatchPreviewItem] {
    if !remaining.isEmpty {
      remainingMaterializationObserver?(remaining.count)
    }
    return Array(remaining)
  }

  private static func combineWithRemaining(
    _ head: [FleetBatchPreviewItem],
    _ remaining: ArraySlice<FleetBatchPreviewItem>
  ) -> [FleetBatchPreviewItem] {
    if !remaining.isEmpty {
      remainingMaterializationObserver?(remaining.count)
    }
    var combined: [FleetBatchPreviewItem] = []
    combined.reserveCapacity(head.count + remaining.count)
    combined.append(contentsOf: head)
    combined.append(contentsOf: remaining)
    return combined
  }

  private static func recordRevalidationStep(
    _ revalidation: TargetRevalidationResult,
    chunk: [FleetBatchPreviewItem],
    remaining: ArraySlice<FleetBatchPreviewItem>,
    recordID: UUID,
    recordItemIDByRowID: [FleetRowID: UUID],
    finalByRowID:
      inout [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )],
    wasCancelled: inout Bool,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) -> Bool {
    if !revalidation.decided.isEmpty {
      let persisted = markPerItemOutcomes(
        items: chunk,
        outcomesByRowID: revalidation.decided,
        recordID: recordID,
        recordItemIDByRowID: recordItemIDByRowID,
        finalByRowID: &finalByRowID,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
      if !persisted {
        markUnsentAfterLoggingFailure(
          items: combineWithRemaining(chunk, remaining),
          recordID: recordID,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
        if revalidation.wasCancelled {
          wasCancelled = true
        }
        return true
      }
    }
    if revalidation.shouldStopServer {
      if let abort = revalidation.abortReason {
        let undecidedInChunk = chunk.filter { revalidation.decided[$0.id] == nil }
        let unsent = combineWithRemaining(undecidedInChunk, remaining)
        let persisted = markUnsent(
          items: unsent,
          status: abort.status,
          reason: abort.reason,
          recordID: recordID,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies,
          loggingFailureLatch: loggingFailureLatch
        )
        if !persisted {
          markUnsentAfterLoggingFailure(
            items: unsent,
            recordID: recordID,
            recordItemIDByRowID: recordItemIDByRowID,
            finalByRowID: &finalByRowID,
            dependencies: dependencies
          )
        }
      }
      if revalidation.wasCancelled {
        wasCancelled = true
      }
      return true
    }
    return false
  }

  private static func runPTSafeModeGate(
    group: FleetBatchServerPreview,
    config: FleetBatchExecutionConfig,
    dispatchItems: [FleetBatchPreviewItem],
    remaining: ArraySlice<FleetBatchPreviewItem>,
    backend: any TorrentBackend,
    recordID: UUID,
    recordItemIDByRowID: [FleetRowID: UUID],
    finalByRowID:
      inout [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )],
    wasCancelled: inout Bool,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) async -> (any TorrentBackend)? {
    let safetyOutcome = await verifyPTSafeModeForDispatch(
      group: group,
      config: config,
      backend: backend,
      dependencies: dependencies,
      loggingFailureLatch: loggingFailureLatch
    )
    if safetyOutcome == .loggingFailed || loggingFailureLatch.isFailed {
      markUnsentAfterLoggingFailure(
        items: combineWithRemaining(dispatchItems, remaining),
        recordID: recordID,
        recordItemIDByRowID: recordItemIDByRowID,
        finalByRowID: &finalByRowID,
        dependencies: dependencies
      )
      return nil
    }
    if Task.isCancelled || safetyOutcome == .cancelled {
      wasCancelled = true
      let unsent = combineWithRemaining(dispatchItems, remaining)
      let persisted = markUnsent(
        items: unsent,
        reason: .cancelledBeforeSend,
        recordID: recordID,
        recordItemIDByRowID: recordItemIDByRowID,
        finalByRowID: &finalByRowID,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
      if !persisted {
        markUnsentAfterLoggingFailure(
          items: unsent,
          recordID: recordID,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
      }
      return nil
    }

    let postSafetyServer = await dependencies.resolveServer(group.serverID)
    guard let postSafetyServer,
      postSafetyServer.profile.engine == group.serverEngine,
      postSafetyServer.connectionToken == group.connectionToken,
      postSafetyServer.connectionGeneration == group.connectionGeneration,
      postSafetyServer.isAvailable,
      let postSafetyBackend = postSafetyServer.backend
    else {
      let reason = resolveUnavailableReason(postSafetyServer)
      let unsent = combineWithRemaining(dispatchItems, remaining)
      let persisted = markUnsent(
        items: unsent,
        reason: reason,
        recordID: recordID,
        recordItemIDByRowID: recordItemIDByRowID,
        finalByRowID: &finalByRowID,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
      if !persisted {
        markUnsentAfterLoggingFailure(
          items: unsent,
          recordID: recordID,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
      }
      return nil
    }

    if case .blocked(let blockReason) = safetyOutcome {
      let unsent = combineWithRemaining(dispatchItems, remaining)
      let persisted = markUnsent(
        items: unsent,
        reason: blockReason,
        recordID: recordID,
        recordItemIDByRowID: recordItemIDByRowID,
        finalByRowID: &finalByRowID,
        dependencies: dependencies,
        loggingFailureLatch: loggingFailureLatch
      )
      if !persisted {
        markUnsentAfterLoggingFailure(
          items: unsent,
          recordID: recordID,
          recordItemIDByRowID: recordItemIDByRowID,
          finalByRowID: &finalByRowID,
          dependencies: dependencies
        )
      }
      return nil
    }
    return postSafetyBackend
  }

  private static func resolveUnavailableReason(
    _ server: FleetBatchResolvedServer?
  ) -> FleetBatchSkipReason {
    guard let server else { return .serverMissing }
    if !server.isAvailable {
      return server.unavailableReason ?? .serverDisconnected
    }
    return .serverConnectionChanged
  }

  private static func revalidateItems(
    items: [FleetBatchPreviewItem],
    action: FleetBatchActionKind,
    config: FleetBatchExecutionConfig,
    backend: any TorrentBackend
  ) async -> TargetRevalidationResult {
    var decided: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)] = [:]
    let itemIDs = Array(Set(items.map(\.target.torrentID)))
    let needsCompleteTrackerFetch =
      action == .pause
      && backend.engineKind == .qbittorrent
      && config.hitAndRunPolicy.isEnabled
      && (!config.hitAndRunPolicy.trackerOverrides.isEmpty
        || config.trackerProfiles.contains { $0.linkedHitAndRunOverrideID != nil })
    let needsInspectorDetails =
      needsCompleteTrackerFetch
      || (action == .pause
        && backend.engineKind == .qbittorrent
        && config.hitAndRunPolicy.isEnabled)
    let fetchedCompleteTrackersInline = needsCompleteTrackerFetch && backend is QBittorrentBackend

    let liveTorrents: [Torrent]
    do {
      liveTorrents = try await fetchLiveTorrents(
        ids: itemIDs,
        using: backend,
        forceRefresh: true,
        requireCompleteTrackers: fetchedCompleteTrackersInline,
        requireInspectorDetails: needsInspectorDetails
      )
    } catch {
      if Task.isCancelled || error is CancellationError {
        return TargetRevalidationResult(
          readyItems: [],
          decided: [:],
          abortReason: (.skipped, .cancelledBeforeSend),
          wasCancelled: true,
          shouldStopServer: true
        )
      }
      let classified = BatchFailureCategory.classify(error: error)
      if classified == .profileChanged {
        return TargetRevalidationResult(
          readyItems: [],
          decided: [:],
          abortReason: (.skipped, .serverConnectionChanged),
          wasCancelled: false,
          shouldStopServer: true
        )
      }
      if classified == .cancelled {
        return TargetRevalidationResult(
          readyItems: [],
          decided: [:],
          abortReason: (.skipped, .cancelledBeforeSend),
          wasCancelled: true,
          shouldStopServer: true
        )
      }
      if fetchedCompleteTrackersInline {
        for item in items {
          decided[item.id] = (.skipped, .hitAndRunUnverified)
        }
        return TargetRevalidationResult(
          readyItems: [],
          decided: decided,
          abortReason: nil,
          wasCancelled: false,
          shouldStopServer: false
        )
      }
      let reason: FleetBatchSkipReason
      let status: BatchOutcomeStatus
      if classified == .network || classified == .timeout {
        // Read-only fetch failed before any mutation was sent.
        reason = .serverDisconnected
        status = .failed
      } else {
        reason = .rpcError(category: classified)
        status = .failed
      }
      return TargetRevalidationResult(
        readyItems: [],
        decided: [:],
        abortReason: (status, reason),
        wasCancelled: false,
        shouldStopServer: true
      )
    }

    guard !Task.isCancelled else {
      return TargetRevalidationResult(
        readyItems: [],
        decided: [:],
        abortReason: (.skipped, .cancelledBeforeSend),
        wasCancelled: true,
        shouldStopServer: true
      )
    }

    // Resolve unique live torrent matches (fail closed on duplicates or reassigned fallback IDs).
    let groupedLive = Dictionary(grouping: liveTorrents, by: \.id)
    var resolvedPairs: [(item: FleetBatchPreviewItem, torrent: Torrent)] = []
    resolvedPairs.reserveCapacity(items.count)

    for item in items {
      let matches = groupedLive[item.target.torrentID] ?? []
      if matches.isEmpty {
        decided[item.id] = (.skipped, .torrentMissing)
        continue
      }
      if matches.count > 1 {
        decided[item.id] = (.skipped, .unverifiedTarget)
        continue
      }
      let live = matches[0]
      if item.target.torrentID.isFallbackTransmissionID {
        guard let expectedName = item.target.fallbackExpectedName, live.name == expectedName else {
          decided[item.id] = (.skipped, .torrentIdentityChanged)
          continue
        }
      }
      if fetchedCompleteTrackersInline {
        guard live.telemetry.trackerStats,
          live.trackerStats.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
        else {
          decided[item.id] = (.skipped, .hitAndRunUnverified)
          continue
        }
      }
      resolvedPairs.append((item, live))
    }

    // Non-QBittorrentBackend mocks reporting `.qbittorrent` still load full trackers separately.
    if needsCompleteTrackerFetch && !fetchedCompleteTrackersInline && !resolvedPairs.isEmpty {
      do {
        let targetsToInspect = resolvedPairs.map(\.torrent)
        let detailed = try await DaemonSafetyOperations.withProfileBinding(for: backend) {
          try await DaemonSafetyOperations.loadTargetsWithTrackers(
            targetsToInspect,
            using: backend,
            includePaused: true
          )
        }
        guard !Task.isCancelled else {
          return TargetRevalidationResult(
            readyItems: [],
            decided: decided,
            abortReason: (.skipped, .cancelledBeforeSend),
            wasCancelled: true,
            shouldStopServer: true
          )
        }
        let detailByID = Dictionary(grouping: detailed, by: \.id)
        var verifiedPairs: [(item: FleetBatchPreviewItem, torrent: Torrent)] = []
        for pair in resolvedPairs {
          guard let matches = detailByID[pair.torrent.id], matches.count == 1 else {
            decided[pair.item.id] = (.skipped, .hitAndRunUnverified)
            continue
          }
          verifiedPairs.append((pair.item, matches[0]))
        }
        resolvedPairs = verifiedPairs
      } catch {
        let classified = BatchFailureCategory.classify(error: error)
        if Task.isCancelled || error is CancellationError || classified == .cancelled {
          return TargetRevalidationResult(
            readyItems: [],
            decided: decided,
            abortReason: (.skipped, .cancelledBeforeSend),
            wasCancelled: true,
            shouldStopServer: true
          )
        }
        if classified == .profileChanged {
          return TargetRevalidationResult(
            readyItems: [],
            decided: decided,
            abortReason: (.skipped, .serverConnectionChanged),
            wasCancelled: false,
            shouldStopServer: true
          )
        }
        for pair in resolvedPairs {
          decided[pair.item.id] = (.skipped, .hitAndRunUnverified)
        }
        return TargetRevalidationResult(
          readyItems: [],
          decided: decided,
          abortReason: nil,
          wasCancelled: false,
          shouldStopServer: false
        )
      }
    }

    // Per-task fresh safety checks.
    var readyItems: [FleetBatchPreviewItem] = []
    readyItems.reserveCapacity(resolvedPairs.count)
    let hasActiveTrackerOverrides =
      !config.hitAndRunPolicy.trackerOverrides.isEmpty
      || config.trackerProfiles.contains { $0.linkedHitAndRunOverrideID != nil }

    for pair in resolvedPairs {
      let live = pair.torrent
      switch action {
      case .pause:
        guard live.telemetry.status else {
          decided[pair.item.id] = (.skipped, .unverifiedTarget)
          continue
        }
        if live.status.isPaused {
          decided[pair.item.id] = (.skipped, .alreadyInDesiredState)
          continue
        }
        if config.hitAndRunPolicy.isEnabled {
          guard
            hasSufficientHitAndRunEvidence(
              for: live,
              policy: config.hitAndRunPolicy,
              trackerProfiles: config.trackerProfiles,
              trackerProfilesUnreadable: config.trackerProfilesUnreadable,
              hasActiveTrackerOverrides: hasActiveTrackerOverrides
            )
          else {
            decided[pair.item.id] = (.skipped, .hitAndRunUnverified)
            continue
          }
          let evaluation = config.hitAndRunPolicy.evaluate(
            for: live,
            trackerProfiles: config.trackerProfiles
          )
          if evaluation.isProtected {
            decided[pair.item.id] = (
              .skipped,
              .hitAndRunProtected(remainingSummary: evaluation.shortRemainingSummary)
            )
            continue
          }
        }
        readyItems.append(pair.item)

      case .resume:
        guard live.telemetry.status else {
          decided[pair.item.id] = (.skipped, .unverifiedTarget)
          continue
        }
        if !live.status.isPaused {
          decided[pair.item.id] = (.skipped, .alreadyInDesiredState)
          continue
        }
        readyItems.append(pair.item)

      case .verify:
        guard live.telemetry.status else {
          decided[pair.item.id] = (.skipped, .unverifiedTarget)
          continue
        }
        if live.status == .check || live.status == .checkWait {
          decided[pair.item.id] = (.skipped, .alreadyInDesiredState)
          continue
        }
        readyItems.append(pair.item)

      case .reannounce:
        readyItems.append(pair.item)
      }
    }

    return TargetRevalidationResult(
      readyItems: readyItems,
      decided: decided,
      abortReason: nil,
      wasCancelled: false,
      shouldStopServer: false
    )
  }

  /// Returns whether a torrent has sufficient telemetry to evaluate Hit & Run rules safely.
  public static func hasSufficientHitAndRunEvidence(
    for live: Torrent,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    trackerProfilesUnreadable: Bool,
    hasActiveTrackerOverrides: Bool
  ) -> Bool {
    if hasActiveTrackerOverrides {
      guard live.hasTrackerStatsTelemetry,
        live.trackerStats.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
      else {
        return false
      }
      if trackerProfilesUnreadable
        && (live.allTrackerHosts.isEmpty
          || policy.matchedOverride(for: live.allTrackerHosts) == nil)
      {
        return false
      }
    }

    let rules = policy.applicableRules(for: live, trackerProfiles: trackerProfiles)
    guard !rules.isEmpty else { return true }

    guard live.telemetry.completion, live.telemetry.progress else {
      return false
    }
    if live.sizeWhenDone == 0 && live.totalSize == 0
      && (live.status.isSeedingGroup || live.doneDate > 0 || live.percentDone > 0)
    {
      return false
    }
    guard live.isCompleted else {
      return true
    }

    let needsDuration = rules.contains { ($0.effectiveMinimumSeedSeconds ?? 0) > 0 }
    if needsDuration && !live.telemetry.seedingTime {
      return false
    }
    let needsRatio = rules.contains { $0.effectiveTargetRatio != nil }
    if needsRatio && !live.telemetry.ratio {
      return false
    }
    return true
  }

  private static func verifyPTSafeModeForDispatch(
    group: FleetBatchServerPreview,
    config: FleetBatchExecutionConfig,
    backend: any TorrentBackend,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) async -> PTSafeModeCheckOutcome {
    guard !loggingFailureLatch.isFailed else { return .loggingFailed }
    guard !Task.isCancelled else { return .cancelled }

    let safetyResult = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
      using: backend,
      policyEnabled: true,
      enforceIfUnsafe: config.enforcePTSafeModeIfUnsafe,
      timeout: config.requestTimeout,
      now: dependencies.nowProvider(),
      authorizeEnforcement: {
        guard !Task.isCancelled, !loggingFailureLatch.isFailed else { return false }
        guard
          let livePolicy = await resolveExecutionConfig(
            base: config,
            dependencies: dependencies
          ),
          livePolicy.ptSafeModeEnabled,
          livePolicy.enforcePTSafeModeIfUnsafe
        else {
          return false
        }
        guard !Task.isCancelled, !loggingFailureLatch.isFailed else { return false }
        guard let fresh = await dependencies.resolveServer(group.serverID) else { return false }
        guard !Task.isCancelled, !loggingFailureLatch.isFailed else { return false }
        return fresh.isAvailable
          && fresh.profile.engine == group.serverEngine
          && fresh.connectionToken == group.connectionToken
          && fresh.connectionGeneration == group.connectionGeneration
      }
    )

    if loggingFailureLatch.isFailed {
      return .loggingFailed
    }
    if Task.isCancelled {
      return .cancelled
    }

    if safetyResult.assessment.state != .verified {
      if case .unsafe(let enabledProtocols, let unknownProtocols) = safetyResult.assessment.state {
        let labels = (enabledProtocols + unknownProtocols).map(\.shortName)
        return .blocked(.ptSafeModeBlocked(unsafeProtocols: labels))
      }
      return .blocked(.ptSafeModeUnverified)
    }
    return .verified
  }

  private static func dispatchAction(
    _ action: FleetBatchActionKind,
    ids: [TorrentID],
    using backend: any TorrentBackend
  ) async throws {
    guard !ids.isEmpty else { return }
    try await DaemonSafetyOperations.withProfileBinding(for: backend) {
      switch action {
      case .pause:
        try await backend.stopTorrents(ids: ids)
      case .resume:
        try await backend.startTorrents(ids: ids)
      case .verify:
        try await backend.verifyTorrents(ids: ids)
      case .reannounce:
        try await backend.reannounceTorrents(ids: ids)
      }
    }
  }

  private static func fetchLiveTorrents(
    ids: [TorrentID],
    using backend: any TorrentBackend,
    forceRefresh: Bool = false,
    requireCompleteTrackers: Bool = false,
    requireInspectorDetails: Bool = false
  ) async throws -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    return try await DaemonSafetyOperations.withProfileBinding(for: backend) {
      if let qb = backend as? QBittorrentBackend {
        if forceRefresh && !requireInspectorDetails && !requireCompleteTrackers {
          return try await qb.fetchFreshTorrentsInfo(ids: ids)
        }
        if forceRefresh || requireCompleteTrackers {
          return try await qb.fetchInspectorTorrents(
            ids: ids,
            includeFiles: false,
            includeFileStats: false,
            includePeers: false,
            includePieces: false,
            forceRefresh: forceRefresh,
            requireCompleteTrackers: requireCompleteTrackers
          ).torrents
        }
      }
      return try await backend.getTorrents(ids: ids)
    }
  }

  private static func buildLoggingFailedServerResult(
    group: FleetBatchServerPreview,
    decidedOutcomes: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)]
  ) -> FleetBatchServerResult {
    let outcomes = group.items.map { item -> FleetBatchItemOutcome in
      if let decided = decidedOutcomes[item.id] {
        return FleetBatchItemOutcome(
          id: item.id,
          recordItemID: nil,
          serverID: group.serverID,
          torrentID: item.target.torrentID,
          displayName: item.target.displayName,
          status: decided.status,
          failureCategory: decided.reason.failureCategory,
          skipReason: decided.reason
        )
      }
      if let existing = item.skipReason {
        return FleetBatchItemOutcome(
          id: item.id,
          recordItemID: nil,
          serverID: group.serverID,
          torrentID: item.target.torrentID,
          displayName: item.target.displayName,
          status: existing.preSendOutcomeStatus,
          failureCategory: existing.failureCategory,
          skipReason: existing
        )
      }
      return FleetBatchItemOutcome(
        id: item.id,
        recordItemID: nil,
        serverID: group.serverID,
        torrentID: item.target.torrentID,
        displayName: item.target.displayName,
        status: .failed,
        failureCategory: .loggingFailed,
        skipReason: .loggingFailed
      )
    }
    return FleetBatchServerResult(
      serverID: group.serverID,
      serverName: group.serverName,
      recordID: nil,
      outcomes: outcomes,
      wasCancelled: false
    )
  }

  private static func markUnsentAfterLoggingFailure(
    items: [FleetBatchPreviewItem],
    recordID: UUID,
    recordItemIDByRowID: [FleetRowID: UUID],
    finalByRowID:
      inout [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )],
    dependencies: FleetBatchDependencies
  ) {
    guard !items.isEmpty else { return }
    var updates: [UUID: BatchOperationItemUpdate] = [:]
    updates.reserveCapacity(items.count)
    for item in items {
      if let recItemID = recordItemIDByRowID[item.id] {
        updates[recItemID] = BatchOperationItemUpdate(
          status: .failed,
          failureCategory: .loggingFailed
        )
      }
    }
    if !updates.isEmpty {
      do {
        try dependencies.logStore.updateItemStatuses(
          recordID: recordID,
          updates: updates,
          now: dependencies.nowProvider()
        )
      } catch {
        // Keep unsent rows `.failed` in memory even if the secondary write also fails.
      }
    }
    for item in items {
      finalByRowID[item.id] = (.failed, .loggingFailed, .loggingFailed)
    }
  }

  @discardableResult
  private static func markPerItemOutcomes(
    items: [FleetBatchPreviewItem],
    outcomesByRowID: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)],
    recordID: UUID,
    recordItemIDByRowID: [FleetRowID: UUID],
    finalByRowID:
      inout [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )],
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) -> Bool {
    let decidedItems = items.compactMap {
      item -> (FleetBatchPreviewItem, BatchOutcomeStatus, FleetBatchSkipReason)? in
      guard let outcome = outcomesByRowID[item.id] else { return nil }
      return (item, outcome.status, outcome.reason)
    }
    guard !decidedItems.isEmpty else { return true }
    var updates: [UUID: BatchOperationItemUpdate] = [:]
    updates.reserveCapacity(decidedItems.count)
    for (item, status, reason) in decidedItems {
      if let recItemID = recordItemIDByRowID[item.id] {
        updates[recItemID] = BatchOperationItemUpdate(
          status: status,
          failureCategory: reason.failureCategory
        )
      }
    }
    do {
      try dependencies.logStore.updateItemStatuses(
        recordID: recordID,
        updates: updates,
        now: dependencies.nowProvider()
      )
      for (item, status, reason) in decidedItems {
        finalByRowID[item.id] = (status, reason.failureCategory, reason)
      }
      return true
    } catch {
      loggingFailureLatch.markFailed()
      for (item, _, _) in decidedItems {
        finalByRowID[item.id] = (.failed, .loggingFailed, .loggingFailed)
      }
      return false
    }
  }

  @discardableResult
  private static func markUnsent(
    items: [FleetBatchPreviewItem],
    status: BatchOutcomeStatus? = nil,
    reason: FleetBatchSkipReason,
    recordID: UUID,
    recordItemIDByRowID: [FleetRowID: UUID],
    finalByRowID:
      inout [FleetRowID: (
        status: BatchOutcomeStatus,
        failureCategory: BatchFailureCategory?,
        skipReason: FleetBatchSkipReason?
      )],
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch
  ) -> Bool {
    guard !items.isEmpty else { return true }
    let resolvedStatus = status ?? reason.preSendOutcomeStatus
    var updates: [UUID: BatchOperationItemUpdate] = [:]
    updates.reserveCapacity(items.count)
    for item in items {
      if let recItemID = recordItemIDByRowID[item.id] {
        updates[recItemID] = BatchOperationItemUpdate(
          status: resolvedStatus,
          failureCategory: reason.failureCategory
        )
      }
    }
    do {
      try dependencies.logStore.updateItemStatuses(
        recordID: recordID,
        updates: updates,
        now: dependencies.nowProvider()
      )
      for item in items {
        finalByRowID[item.id] = (resolvedStatus, reason.failureCategory, reason)
      }
      return true
    } catch {
      loggingFailureLatch.markFailed()
      for item in items {
        finalByRowID[item.id] = (.failed, .loggingFailed, .loggingFailed)
      }
      return false
    }
  }

  private static func recordAllEligibleAsReason(
    group: FleetBatchServerPreview,
    action: FleetBatchActionKind,
    reason: FleetBatchSkipReason,
    parentBatchID: UUID,
    wasCancelled: Bool,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch? = nil
  ) -> FleetBatchServerResult {
    var decided: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)] = [:]
    for item in group.items {
      if let existing = item.skipReason {
        decided[item.id] = (existing.preSendOutcomeStatus, existing)
      } else {
        decided[item.id] = (reason.preSendOutcomeStatus, reason)
      }
    }
    return persistSummaryOnlyResult(
      group: group,
      action: action,
      decidedOutcomes: decided,
      parentBatchID: parentBatchID,
      wasCancelled: wasCancelled,
      dependencies: dependencies,
      loggingFailureLatch: loggingFailureLatch
    )
  }

  private static func persistSummaryOnlyResult(
    group: FleetBatchServerPreview,
    action: FleetBatchActionKind,
    decidedOutcomes: [FleetRowID: (status: BatchOutcomeStatus, reason: FleetBatchSkipReason)],
    parentBatchID: UUID,
    wasCancelled: Bool,
    dependencies: FleetBatchDependencies,
    loggingFailureLatch: LoggingFailureLatch? = nil
  ) -> FleetBatchServerResult {
    let now = dependencies.nowProvider()
    var recordItems: [BatchOperationItem] = []
    var recordItemIDByRowID: [FleetRowID: UUID] = [:]
    recordItems.reserveCapacity(group.items.count)

    for item in group.items {
      let decided = decidedOutcomes[item.id] ?? (.skipped, .unverifiedTarget)
      let opItem = BatchOperationItem(
        torrentID: item.target.torrentID,
        status: decided.status,
        failureCategory: decided.reason.failureCategory,
        updatedAt: now
      )
      recordItemIDByRowID[item.id] = opItem.id
      recordItems.append(opItem)
    }

    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: group.serverID,
      serverEngine: group.serverEngine,
      serverConnectionToken: group.connectionToken,
      kind: action.batchOperationKind,
      items: recordItems,
      parentBatchID: parentBatchID
    )

    var persistedRecordID: UUID?
    do {
      try dependencies.logStore.recordIntent(record, now: now)
      persistedRecordID = record.id
    } catch {
      loggingFailureLatch?.markFailed()
      persistedRecordID = nil
    }

    let outcomes = group.items.map { item -> FleetBatchItemOutcome in
      let decided = decidedOutcomes[item.id] ?? (.skipped, .unverifiedTarget)
      return FleetBatchItemOutcome(
        id: item.id,
        recordItemID: persistedRecordID != nil ? recordItemIDByRowID[item.id] : nil,
        serverID: group.serverID,
        torrentID: item.target.torrentID,
        displayName: item.target.displayName,
        status: decided.status,
        failureCategory: decided.reason.failureCategory,
        skipReason: decided.reason
      )
    }

    return FleetBatchServerResult(
      serverID: group.serverID,
      serverName: group.serverName,
      recordID: persistedRecordID,
      outcomes: outcomes,
      wasCancelled: wasCancelled
    )
  }
}
