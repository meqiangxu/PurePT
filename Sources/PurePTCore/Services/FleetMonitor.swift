import Foundation

/// Isolated, concurrent background poller for opt-in non-selected server profiles.
public actor FleetMonitor {
  /// Default fleet background polling interval in seconds.
  public static let defaultPollingInterval: Double = 12.0
  /// Minimum allowed fleet background polling interval in seconds.
  public static let minPollingInterval: Double = 5.0
  /// Maximum allowed fleet background polling interval in seconds.
  public static let maxPollingInterval: Double = 120.0
  /// Default per-request RPC timeout in seconds so slow remotes fail fast.
  public static let defaultRequestTimeout: TimeInterval = 8.0
  /// Backoff retry delays (in seconds) after consecutive RPC failures.
  public static let disconnectedBackoffSchedule: [TimeInterval] = [15.0, 30.0, 60.0, 120.0]

  /// Dedicated ephemeral `URLSession` isolated from active-server connection pools.
  public static let defaultSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = defaultRequestTimeout
    configuration.timeoutIntervalForResource = 15.0
    configuration.waitsForConnectivity = false
    configuration.httpMaximumConnectionsPerHost = 2
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
  }()

  private struct ProfileState {
    var profile: ServerProfile
    var activeEndpoint: ServerEndpoint
    var client: any TorrentBackend
    var task: Task<Void, Never>?
    var taskID: UInt64 = 0
    var consecutiveFailures: Int = 0
    var pollGeneration: UInt64
    var latestAttemptID: UInt64
    var foregroundAttemptID: UInt64?
    var tickCount: Int = 0
    var lastSessionConfig: SessionConfig?
    var lastIdentity: ServerIdentitySnapshot?
    var endpointRecords: [UUID: ServerEndpointConnectionRecord] = [:]
    var pendingEndpointConfirmation: ServerEndpointSwitchConfirmationRequest?
    var needsSessionRefresh: Bool = true
    var lastSequence: UInt64 = 0
    var safetyUpdatedAt: Date?
    var snapshot: FleetServerSnapshot

    var lastUpdate: FleetSnapshotUpdate {
      FleetSnapshotUpdate(
        sequence: lastSequence,
        connectionToken: profile.fleetConnectionToken,
        connectionGeneration: pollGeneration,
        snapshot: snapshot,
        activeEndpoint: activeEndpoint,
        safetyUpdatedAt: safetyUpdatedAt,
        endpointState: FleetEndpointStateUpdate(
          records: endpointRecords,
          pendingConfirmation: pendingEndpointConfirmation
        )
      )
    }
  }

  private enum SessionFetchOutcome: Equatable, Sendable {
    case skipped
    case fetched(SessionConfig)
    case failed
    case cancelled
  }

  private struct PollOutcome: Sendable {
    let snapshot: FleetServerSnapshot
    let sessionConfig: SessionConfig?
    let identity: ServerIdentitySnapshot?
    let needsSessionRefresh: Bool
    let succeeded: Bool
    let refreshedSafety: Bool
    let failureClassification: EndpointFailureClassification?
  }

  private let transport: any RPCTransport
  private let backendFactory: @Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend
  private let requestTimeout: TimeInterval
  private let sleepHandler: @Sendable (TimeInterval) async throws -> Void
  private let onPollingLoopExit: (@Sendable (UUID, UInt64) -> Void)?
  private var pollingInterval: Double = defaultPollingInterval
  private var isPausedInBackground = false
  private var isRunning = false
  private var nextCallbackSequence: UInt64 = 0
  private var nextPollGeneration: UInt64 = 0
  private var nextTaskID: UInt64 = 0
  private var nextAttemptID: UInt64 = 0
  private var latestAttemptIDByProfile: [UUID: UInt64] = [:]
  private var inFlightUnmonitoredPollsByProfile: [UUID: Int] = [:]
  // Writes can outlive a monitoring generation or start before monitoring is enabled.
  private var pendingEnforcements: [String: Int] = [:]
  private var states: [UUID: ProfileState] = [:]
  private var onSnapshotUpdated: (@Sendable (FleetServerSnapshot) -> Void)?
  private var onSnapshotUpdate: (@Sendable (FleetSnapshotUpdate) -> Void)?

  /// Creates a `FleetMonitor` using `transport` (defaults to `FleetMonitor.defaultSession`).
  public init(
    transport: (any RPCTransport)? = nil,
    requestTimeout: TimeInterval = defaultRequestTimeout
  ) {
    self.init(
      transport: transport,
      requestTimeout: requestTimeout,
      backendFactory: nil,
      sleepHandler: { try await Task.sleep(for: .seconds($0)) }
    )
  }

  /// Creates a `FleetMonitor` with an optional custom backend factory for isolated testing.
  public init(
    transport: (any RPCTransport)? = nil,
    requestTimeout: TimeInterval = defaultRequestTimeout,
    backendFactory: (@Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend)?
  ) {
    self.init(
      transport: transport,
      requestTimeout: requestTimeout,
      backendFactory: backendFactory,
      sleepHandler: { try await Task.sleep(for: .seconds($0)) }
    )
  }

  init(
    transport: (any RPCTransport)? = nil,
    requestTimeout: TimeInterval = defaultRequestTimeout,
    backendFactory: (@Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend)? = nil,
    sleepHandler: @escaping @Sendable (TimeInterval) async throws -> Void,
    onPollingLoopExit: (@Sendable (UUID, UInt64) -> Void)? = nil
  ) {
    self.transport = transport ?? Self.defaultSession
    self.backendFactory =
      backendFactory
      ?? { profile, transport in
        TorrentBackendFactory.makeBackend(profile: profile, transport: transport)
      }
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0
      ? requestTimeout
      : Self.defaultRequestTimeout
    self.sleepHandler = sleepHandler
    self.onPollingLoopExit = onPollingLoopExit
  }

  deinit {
    for state in states.values {
      state.task?.cancel()
    }
  }

  /// Clamps `interval` to `[minPollingInterval, maxPollingInterval]`.
  public static func sanitizePollingInterval(_ interval: Double) -> Double {
    guard interval.isFinite else { return defaultPollingInterval }
    return min(max(interval, minPollingInterval), maxPollingInterval)
  }

  /// Registers a callback invoked whenever any monitored profile snapshot updates.
  public func setOnSnapshotUpdated(_ handler: (@Sendable (FleetServerSnapshot) -> Void)?) {
    onSnapshotUpdated = handler
  }

  /// Registers a callback invoked with sequenced, endpoint-tagged snapshot updates.
  public func setOnSnapshotUpdate(_ handler: (@Sendable (FleetSnapshotUpdate) -> Void)?) {
    onSnapshotUpdate = handler
  }

  /// Updates the fleet polling interval, clamped to valid bounds.
  public func updatePollingInterval(_ interval: Double) {
    pollingInterval = Self.sanitizePollingInterval(interval)
  }

  /// Pauses or resumes background polling tasks without discarding cached snapshots.
  public func setPausedInBackground(_ paused: Bool) {
    guard isPausedInBackground != paused else { return }
    isPausedInBackground = paused
    if paused {
      cancelAllTasks()
    } else if isRunning {
      startMissingTasks()
    }
  }

  /// Reconciles active per-profile polling tasks against `profiles` and `selectedProfileID`.
  public func reconcile(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    isRunning: Bool,
    resetProfileIDs: Set<UUID> = []
  ) {
    let monitoredProfiles = profiles.filter {
      $0.id != selectedProfileID && $0.fleetMonitoringEnabled
    }
    reconcile(
      targetProfiles: monitoredProfiles, isRunning: isRunning, resetProfileIDs: resetProfileIDs)
  }

  /// Reconciles active per-profile polling tasks for all supplied profiles (combined view).
  public func reconcileAll(
    profiles: [ServerProfile],
    isRunning: Bool
  ) {
    reconcile(targetProfiles: profiles, isRunning: isRunning)
  }

  private func reconcile(
    targetProfiles monitoredProfiles: [ServerProfile],
    isRunning: Bool,
    resetProfileIDs: Set<UUID> = []
  ) {
    self.isRunning = isRunning
    let targetIDs = Set(monitoredProfiles.map(\.id))

    for existingID in Array(states.keys) where !targetIDs.contains(existingID) {
      states[existingID]?.task?.cancel()
      states.removeValue(forKey: existingID)
      _ = advanceAttemptID(for: existingID)
      pruneAttemptTrackingIfIdle(for: existingID)
    }

    for profile in monitoredProfiles {
      if var existing = states[profile.id] {
        let endpointOrAuthChanged =
          !existing.profile.matchesEndpointConfiguration(of: profile)
          || resetProfileIDs.contains(profile.id)
        let nameChanged = existing.profile.name != profile.name
        existing.profile = profile
        if endpointOrAuthChanged {
          existing.task?.cancel()
          existing.task = nil
          existing.taskID = 0
          let initialEndpoint = profile.activeEndpoint
          existing.activeEndpoint = initialEndpoint
          existing.client = makeEndpointBackend(
            profile: profile,
            endpoint: initialEndpoint,
            transport: transport
          )
          existing.consecutiveFailures = 0
          existing.foregroundAttemptID = nil
          existing.tickCount = 0
          existing.lastSessionConfig = nil
          existing.safetyUpdatedAt = nil
          existing.lastIdentity = nil
          existing.endpointRecords.removeAll()
          existing.pendingEndpointConfirmation = nil
          existing.needsSessionRefresh = true
          existing.pollGeneration = allocatePollGeneration()
          existing.latestAttemptID = advanceAttemptID(for: profile.id)
          existing.snapshot = FleetServerSnapshot.connecting(
            for: profile,
            isSelected: false,
            connectionGeneration: existing.pollGeneration
          )
          _ = emitUpdate(for: &existing)
          states[profile.id] = existing
        } else {
          if nameChanged {
            let previous = existing.snapshot
            existing.snapshot = FleetServerSnapshot(
              id: previous.id,
              profileName: profile.name,
              displayAddress: existing.activeEndpoint.displayAddress,
              engine: profile.engine,
              isSelected: false,
              isMonitoringEnabled: true,
              health: previous.health,
              isConnected: previous.isConnected,
              downloadSpeed: previous.downloadSpeed,
              uploadSpeed: previous.uploadSpeed,
              activeTorrentCount: previous.activeTorrentCount,
              totalTorrentCount: previous.totalTorrentCount,
              errorTorrentCount: previous.errorTorrentCount,
              isPTSafe: previous.isPTSafe,
              unsafeProtocols: previous.unsafeProtocols,
              lastErrorMessage: previous.lastErrorMessage,
              lastUpdatedAt: previous.lastUpdatedAt,
              connectionGeneration: existing.pollGeneration,
              torrentSummaries: previous.torrentSummaries,
              didInspectTrackersForErrors: previous.didInspectTrackersForErrors,
              hasIncompleteTrackerInspection: previous.hasIncompleteTrackerInspection
            )
            _ = emitUpdate(for: &existing)
          }
          states[profile.id] = existing
        }
      } else {
        let initialEndpoint = profile.activeEndpoint
        let generation = allocatePollGeneration()
        let initial = FleetServerSnapshot.connecting(
          for: profile,
          isSelected: false,
          connectionGeneration: generation
        )
        let client = makeEndpointBackend(
          profile: profile,
          endpoint: initialEndpoint,
          transport: transport
        )
        let attemptID = advanceAttemptID(for: profile.id)
        var state = ProfileState(
          profile: profile,
          activeEndpoint: initialEndpoint,
          client: client,
          pollGeneration: generation,
          latestAttemptID: attemptID,
          snapshot: initial
        )
        _ = emitUpdate(for: &state)
        states[profile.id] = state
      }
    }

    if !isRunning || isPausedInBackground {
      cancelAllTasks()
    } else {
      startMissingTasks()
    }
  }

  /// Performs a single immediate poll for `profile`, returning `nil` if cancelled or superseded.
  public func pollProfileUpdateOnce(
    _ profile: ServerProfile,
    forceSessionFetch: Bool = true,
    inspectAllErrors: Bool = false
  ) async -> FleetSnapshotUpdate? {
    guard !Task.isCancelled else { return nil }

    let hadExistingState = states[profile.id] != nil
    let client: any TorrentBackend
    let generation: UInt64?
    let attemptID: UInt64
    let previousSession: SessionConfig?
    let fetchSession: Bool
    let overlapsEnforcement = pendingEnforcements[profile.fleetConnectionToken] != nil
    var trackedUnmonitored = false

    if var matchingState = states[profile.id],
      matchingState.profile.matchesEndpointConfiguration(of: profile)
    {
      previousSession = matchingState.lastSessionConfig
      fetchSession =
        forceSessionFetch || matchingState.needsSessionRefresh || previousSession == nil
      let newAttemptID = advanceAttemptID(for: profile.id)
      matchingState.latestAttemptID = newAttemptID
      if fetchSession || inspectAllErrors {
        matchingState.foregroundAttemptID = newAttemptID
      }
      if fetchSession {
        matchingState.needsSessionRefresh = true
      }
      states[profile.id] = matchingState
      client = matchingState.client
      generation = matchingState.pollGeneration
      attemptID = newAttemptID
    } else if !hadExistingState {
      trackedUnmonitored = true
      inFlightUnmonitoredPollsByProfile[profile.id, default: 0] += 1
      let newAttemptID = advanceAttemptID(for: profile.id)
      client = makeEndpointBackend(
        profile: profile,
        endpoint: profile.activeEndpoint,
        transport: transport
      )
      generation = nil
      attemptID = newAttemptID
      previousSession = nil
      fetchSession = true
    } else {
      return nil
    }

    defer {
      if states[profile.id]?.foregroundAttemptID == attemptID {
        states[profile.id]?.foregroundAttemptID = nil
      }
      if trackedUnmonitored {
        let remaining = (inFlightUnmonitoredPollsByProfile[profile.id] ?? 1) - 1
        if remaining > 0 {
          inFlightUnmonitoredPollsByProfile[profile.id] = remaining
        } else {
          inFlightUnmonitoredPollsByProfile.removeValue(forKey: profile.id)
          pruneAttemptTrackingIfIdle(for: profile.id)
        }
      }
    }

    let activeEndpointForPoll = states[profile.id]?.activeEndpoint ?? profile.activeEndpoint
    guard
      let outcome = await Self.executePoll(
        profile: profile,
        activeEndpoint: activeEndpointForPoll,
        client: client,
        timeout: requestTimeout,
        fetchSession: fetchSession,
        previousSession: previousSession,
        inspectAllErrors: inspectAllErrors
      )
    else {
      return nil
    }

    guard !Task.isCancelled else { return nil }
    if var current = states[profile.id] {
      guard let generation,
        current.pollGeneration == generation,
        current.latestAttemptID == attemptID,
        current.profile.matchesEndpointConfiguration(of: profile)
      else {
        return nil
      }
      if !outcome.succeeded,
        outcome.failureClassification == .transportFailure,
        current.profile.hasApprovedAlternativeEndpoints,
        current.pendingEndpointConfirmation == nil
      {
        return await attemptFailoverIfEligible(
          for: profile.id,
          generation: generation,
          attemptID: attemptID,
          overlapsEnforcement: overlapsEnforcement,
          fallbackOutcome: outcome
        )
      }
      return applyOutcome(
        outcome, to: &current, profileID: profile.id, overlapsEnforcement: overlapsEnforcement
      )
    }
    if hadExistingState {
      return nil
    }
    guard latestAttemptIDByProfile[profile.id] == attemptID else {
      return nil
    }

    nextCallbackSequence &+= 1
    return FleetSnapshotUpdate(
      sequence: nextCallbackSequence,
      connectionToken: profile.fleetConnectionToken,
      snapshot: outcome.snapshot,
      activeEndpoint: activeEndpointForPoll,
      safetyUpdatedAt: outcome.snapshot.lastUpdatedAt ?? Date()
    )
  }

  /// Performs a single immediate poll for `profile` and updates cached state if monitored.
  public func pollProfileOnce(
    _ profile: ServerProfile,
    forceSessionFetch: Bool = true
  ) async -> FleetServerSnapshot {
    if let update = await pollProfileUpdateOnce(profile, forceSessionFetch: forceSessionFetch) {
      return update.snapshot
    }
    return states[profile.id]?.snapshot
      ?? FleetServerSnapshot.connecting(for: profile, isSelected: false)
  }

  /// Concurrently polls all opt-in non-selected profiles once and returns sequenced updates.
  public func pollAllMonitoredUpdatesOnce(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    forceSessionFetch: Bool = true
  ) async -> [UUID: FleetSnapshotUpdate] {
    let targets = profiles.filter { $0.id != selectedProfileID && $0.fleetMonitoringEnabled }
    return await pollUpdatesOnce(targets: targets, forceSessionFetch: forceSessionFetch)
  }

  /// Concurrently polls all supplied profiles once and returns sequenced updates.
  public func pollAllUpdatesOnce(
    profiles: [ServerProfile],
    forceSessionFetch: Bool = true,
    inspectErrorProfileIDs: Set<UUID> = []
  ) async -> [UUID: FleetSnapshotUpdate] {
    await pollUpdatesOnce(
      targets: profiles,
      forceSessionFetch: forceSessionFetch,
      inspectErrorProfileIDs: inspectErrorProfileIDs
    )
  }

  private func pollUpdatesOnce(
    targets: [ServerProfile],
    forceSessionFetch: Bool,
    inspectErrorProfileIDs: Set<UUID> = []
  ) async -> [UUID: FleetSnapshotUpdate] {
    guard !targets.isEmpty else { return [:] }

    var results: [UUID: FleetSnapshotUpdate] = [:]
    await withTaskGroup(of: (UUID, FleetSnapshotUpdate?).self) { group in
      for profile in targets {
        let shouldInspectErrors = inspectErrorProfileIDs.contains(profile.id)
        group.addTask {
          let update = await self.pollProfileUpdateOnce(
            profile,
            forceSessionFetch: forceSessionFetch,
            inspectAllErrors: shouldInspectErrors
          )
          return (profile.id, update)
        }
      }
      for await (id, update) in group {
        if let update {
          results[id] = update
        }
      }
    }
    return results
  }

  /// Concurrently polls all opt-in non-selected profiles once and returns updated snapshots.
  public func pollAllMonitoredOnce(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    forceSessionFetch: Bool = true
  ) async -> [UUID: FleetServerSnapshot] {
    let updates = await pollAllMonitoredUpdatesOnce(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      forceSessionFetch: forceSessionFetch
    )
    return updates.mapValues(\.snapshot)
  }

  /// Enforces PT Safe Mode on `profile` and refreshes its cached session config.
  public func enforcePTSafeMode(for profile: ServerProfile) async throws -> SessionConfig {
    try Task.checkCancellation()
    let client: any TorrentBackend
    let expectedGeneration: UInt64?
    let attemptID: UInt64?
    if var matchingState = states[profile.id],
      matchingState.profile.matchesEndpointConfiguration(of: profile)
    {
      let newAttemptID = advanceAttemptID(for: profile.id)
      matchingState.latestAttemptID = newAttemptID
      matchingState.foregroundAttemptID = newAttemptID
      matchingState.needsSessionRefresh = true
      states[profile.id] = matchingState
      client = matchingState.client
      expectedGeneration = matchingState.pollGeneration
      attemptID = newAttemptID
    } else {
      if states[profile.id] == nil {
        _ = advanceAttemptID(for: profile.id)
        pruneAttemptTrackingIfIdle(for: profile.id)
      }
      client = makeEndpointBackend(
        profile: profile,
        endpoint: profile.activeEndpoint,
        transport: transport
      )
      expectedGeneration = nil
      attemptID = nil
    }

    let token = profile.fleetConnectionToken
    pendingEnforcements[token, default: 0] += 1
    defer {
      if let attemptID, states[profile.id]?.foregroundAttemptID == attemptID {
        states[profile.id]?.foregroundAttemptID = nil
      }
      pendingEnforcements[token]? -= 1
      if pendingEnforcements[token] == 0 {
        pendingEnforcements.removeValue(forKey: token)
      }
    }
    try await client.enforcePTSafeMode(timeout: requestTimeout)
    try Task.checkCancellation()
    try verifyEnforcementState(
      profile: profile,
      expectedGeneration: expectedGeneration
    )

    let updatedConfig = try await client.getSession(timeout: requestTimeout)
    try Task.checkCancellation()
    try verifyEnforcementState(
      profile: profile,
      expectedGeneration: expectedGeneration
    )

    if var state = states[profile.id],
      let expectedGeneration,
      let attemptID,
      state.pollGeneration == expectedGeneration,
      state.latestAttemptID == attemptID,
      state.profile.matchesEndpointConfiguration(of: profile)
    {
      state.lastSessionConfig = updatedConfig
      state.needsSessionRefresh = pendingEnforcements[token, default: 0] > 1
      let previous = state.snapshot
      let updatedHealth = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: previous.isConnected,
        isPTSafe: updatedConfig.isPTSafe,
        errorTorrentCount: previous.errorTorrentCount,
        lastErrorMessage: previous.lastErrorMessage
      )
      state.snapshot = FleetServerSnapshot(
        id: previous.id,
        profileName: state.profile.name,
        displayAddress: state.activeEndpoint.displayAddress,
        engine: state.profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: updatedHealth,
        isConnected: previous.isConnected,
        downloadSpeed: previous.downloadSpeed,
        uploadSpeed: previous.uploadSpeed,
        activeTorrentCount: previous.activeTorrentCount,
        totalTorrentCount: previous.totalTorrentCount,
        errorTorrentCount: previous.errorTorrentCount,
        isPTSafe: updatedConfig.isPTSafe,
        unsafeProtocols: updatedConfig.unsafeProtocols,
        lastErrorMessage: previous.lastErrorMessage,
        lastUpdatedAt: previous.lastUpdatedAt,
        connectionGeneration: state.pollGeneration,
        torrentSummaries: previous.torrentSummaries,
        didInspectTrackersForErrors: previous.didInspectTrackersForErrors,
        hasIncompleteTrackerInspection: previous.hasIncompleteTrackerInspection
      )
      state.safetyUpdatedAt = state.snapshot.lastUpdatedAt
      _ = emitUpdate(for: &state)
      states[profile.id] = state
    }
    return updatedConfig
  }

  /// Returns the current cached snapshots keyed by server profile ID.
  public func cachedSnapshots() -> [UUID: FleetServerSnapshot] {
    states.mapValues(\.snapshot)
  }

  /// Returns the current cached sequenced snapshot updates keyed by server profile ID.
  public func cachedSnapshotUpdates() -> [UUID: FleetSnapshotUpdate] {
    states.mapValues(\.lastUpdate)
  }

  /// Stops all background polling tasks and clears cached state.
  public func stopAll() {
    isRunning = false
    cancelAllTasks()
    let trackedIDs = Set(states.keys).union(latestAttemptIDByProfile.keys)
    states.removeAll()
    for id in trackedIDs {
      _ = advanceAttemptID(for: id)
      pruneAttemptTrackingIfIdle(for: id)
    }
  }

  private func allocatePollGeneration() -> UInt64 {
    nextPollGeneration &+= 1
    if nextPollGeneration == 0 {
      nextPollGeneration = 1
    }
    return nextPollGeneration
  }

  private func allocateTaskID() -> UInt64 {
    nextTaskID &+= 1
    if nextTaskID == 0 {
      nextTaskID = 1
    }
    return nextTaskID
  }

  private func advanceAttemptID(for profileID: UUID) -> UInt64 {
    nextAttemptID &+= 1
    if nextAttemptID == 0 {
      nextAttemptID = 1
    }
    latestAttemptIDByProfile[profileID] = nextAttemptID
    return nextAttemptID
  }

  private func pruneAttemptTrackingIfIdle(for profileID: UUID) {
    if states[profileID] == nil, (inFlightUnmonitoredPollsByProfile[profileID] ?? 0) == 0 {
      latestAttemptIDByProfile.removeValue(forKey: profileID)
      inFlightUnmonitoredPollsByProfile.removeValue(forKey: profileID)
    }
  }

  private func cancelAllTasks() {
    for id in Array(states.keys) {
      states[id]?.task?.cancel()
      states[id]?.task = nil
      states[id]?.taskID = 0
    }
  }

  private func startMissingTasks() {
    for id in Array(states.keys) where states[id]?.task == nil {
      guard let generation = states[id]?.pollGeneration else { continue }
      let taskID = allocateTaskID()
      states[id]?.taskID = taskID
      states[id]?.task = Task { [weak self] in
        await self?.runPollingLoop(for: id, generation: generation, taskID: taskID)
      }
    }
  }

  func activeTaskID(for profileID: UUID) -> UInt64? {
    guard states[profileID]?.task != nil else { return nil }
    return states[profileID]?.taskID
  }

  private func verifyEnforcementState(
    profile: ServerProfile,
    expectedGeneration: UInt64?
  ) throws {
    if let expectedGeneration {
      guard let current = states[profile.id],
        current.pollGeneration == expectedGeneration,
        current.profile.matchesEndpointConfiguration(of: profile)
      else {
        throw TransmissionRPCError.profileChanged
      }
    } else if let current = states[profile.id],
      !current.profile.matchesEndpointConfiguration(of: profile)
    {
      throw TransmissionRPCError.profileChanged
    }
  }

  private func runPollingLoop(for profileID: UUID, generation: UInt64, taskID: UInt64) async {
    defer {
      if states[profileID]?.pollGeneration == generation,
        states[profileID]?.taskID == taskID
      {
        states[profileID]?.task = nil
        states[profileID]?.taskID = 0
      }
      onPollingLoopExit?(profileID, taskID)
    }
    while !Task.isCancelled {
      guard var state = states[profileID],
        isRunning,
        !isPausedInBackground,
        state.pollGeneration == generation,
        state.taskID == taskID
      else {
        return
      }
      // A canceled tick must not invalidate a foreground refresh or PT Safe Mode write.
      if state.foregroundAttemptID == state.latestAttemptID {
        try? await sleepHandler(pollingInterval)
        continue
      }
      let overlapsEnforcement = pendingEnforcements[state.profile.fleetConnectionToken] != nil
      let shouldFetchSession =
        state.needsSessionRefresh
        || state.lastSessionConfig == nil
        || (state.tickCount % 4 == 0)
      let previousSession = state.lastSessionConfig
      let attemptID = advanceAttemptID(for: profileID)
      state.latestAttemptID = attemptID
      if shouldFetchSession {
        state.needsSessionRefresh = true
      }
      states[profileID] = state
      let profile = state.profile
      let activeEndpoint = state.activeEndpoint
      let client = state.client

      guard
        let outcome = await Self.executePoll(
          profile: profile,
          activeEndpoint: activeEndpoint,
          client: client,
          timeout: requestTimeout,
          fetchSession: shouldFetchSession,
          previousSession: previousSession
        )
      else {
        return
      }

      guard !Task.isCancelled else { return }
      guard var latest = states[profileID],
        isRunning,
        !isPausedInBackground,
        latest.pollGeneration == generation,
        latest.taskID == taskID,
        latest.profile.matchesEndpointConfiguration(of: profile)
      else {
        return
      }

      if latest.latestAttemptID == attemptID {
        if !outcome.succeeded,
          outcome.failureClassification == .transportFailure,
          latest.profile.hasApprovedAlternativeEndpoints,
          latest.pendingEndpointConfirmation == nil
        {
          _ = await attemptFailoverIfEligible(
            for: profileID,
            generation: generation,
            attemptID: attemptID,
            overlapsEnforcement: overlapsEnforcement,
            fallbackOutcome: outcome,
            requireRunningLoop: true
          )
        } else {
          _ = applyOutcome(
            outcome, to: &latest, profileID: profileID,
            overlapsEnforcement: overlapsEnforcement
          )
        }
      }

      let currentFailures = states[profileID]?.consecutiveFailures ?? latest.consecutiveFailures
      let delay: TimeInterval
      if currentFailures > 0 {
        let index = min(
          currentFailures - 1,
          Self.disconnectedBackoffSchedule.count - 1
        )
        delay = max(pollingInterval, Self.disconnectedBackoffSchedule[index])
      } else {
        delay = pollingInterval
      }

      try? await sleepHandler(delay)
    }
  }

  @discardableResult
  private func emitUpdate(for state: inout ProfileState) -> FleetSnapshotUpdate {
    nextCallbackSequence &+= 1
    state.lastSequence = nextCallbackSequence
    let update = state.lastUpdate
    onSnapshotUpdated?(state.snapshot)
    onSnapshotUpdate?(update)
    return update
  }

  /// Active endpoint, profile configuration, and poll generation tracked for a monitored server.
  public struct ActiveEndpointBinding: Equatable, Sendable {
    /// Configured server profile owned by the monitor state.
    public let profile: ServerProfile
    /// Verified active endpoint currently targeted by the monitor client.
    public let endpoint: ServerEndpoint
    /// Monotonic monitor generation assigned to the active endpoint session.
    public let generation: UInt64

    /// Creates an active endpoint binding snapshot.
    public init(profile: ServerProfile, endpoint: ServerEndpoint, generation: UInt64) {
      self.profile = profile
      self.endpoint = endpoint
      self.generation = generation
    }
  }

  /// Returns the active display address currently tracked for `profileID`, if monitored.
  public func activeDisplayAddress(for profileID: UUID) -> String? {
    states[profileID]?.activeEndpoint.displayAddress
  }

  /// Returns the active endpoint binding currently tracked for `profileID`, if monitored.
  public func activeEndpointBinding(for profileID: UUID) -> ActiveEndpointBinding? {
    guard let state = states[profileID] else { return nil }
    return ActiveEndpointBinding(
      profile: state.profile,
      endpoint: state.activeEndpoint,
      generation: state.pollGeneration
    )
  }

  /// Returns any pending endpoint identity confirmation request for `profileID`.
  public func pendingEndpointConfirmation(
    for profileID: UUID
  ) -> ServerEndpointSwitchConfirmationRequest? {
    states[profileID]?.pendingEndpointConfirmation
  }

  /// Returns recorded endpoint probe outcomes keyed by endpoint UUID for `profileID`.
  public func endpointRecords(for profileID: UUID) -> [UUID: ServerEndpointConnectionRecord] {
    states[profileID]?.endpointRecords ?? [:]
  }

  /// Confirms a pending endpoint identity switch for a background-monitored server profile.
  public func confirmPendingEndpointSwitch(
    for profileID: UUID,
    confirmationID: UUID? = nil
  ) -> FleetSnapshotUpdate? {
    guard var state = states[profileID],
      let request = state.pendingEndpointConfirmation
    else {
      return nil
    }
    if let confirmationID, request.id != confirmationID {
      return nil
    }
    guard
      let liveEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: request.candidateEndpoint,
        in: state.profile,
        currentEndpoint: state.activeEndpoint
      )
    else {
      return nil
    }
    state.pendingEndpointConfirmation = nil
    state.task?.cancel()
    state.task = nil
    state.taskID = 0
    state.activeEndpoint = liveEndpoint
    state.client = makeEndpointBackend(
      profile: state.profile,
      endpoint: liveEndpoint,
      transport: transport
    )
    state.lastIdentity = request.candidateIdentity
    state.lastSessionConfig = nil
    state.safetyUpdatedAt = nil
    state.needsSessionRefresh = true
    state.consecutiveFailures = 0
    state.pollGeneration = allocatePollGeneration()
    state.latestAttemptID = advanceAttemptID(for: profileID)
    state.snapshot = FleetServerSnapshot.connecting(
      for: state.profile.profile(using: liveEndpoint),
      isSelected: false,
      connectionGeneration: state.pollGeneration
    )
    let update = emitUpdate(for: &state)
    states[profileID] = state
    if isRunning && !isPausedInBackground {
      startMissingTasks()
    }
    return update
  }

  /// Dismisses a pending endpoint identity confirmation for a background-monitored server profile.
  public func dismissPendingEndpointSwitch(for profileID: UUID, confirmationID: UUID? = nil) {
    guard var state = states[profileID],
      let request = state.pendingEndpointConfirmation
    else {
      return
    }
    if let confirmationID, request.id != confirmationID {
      return
    }
    state.pendingEndpointConfirmation = nil
    _ = emitUpdate(for: &state)
    states[profileID] = state
  }

  private func isFailoverCurrent(
    profileID: UUID,
    expectedProfile: ServerProfile,
    generation: UInt64,
    attemptID: UInt64,
    requireRunningLoop: Bool
  ) -> Bool {
    guard !Task.isCancelled,
      let current = states[profileID],
      current.pollGeneration == generation,
      current.latestAttemptID == attemptID,
      current.profile.matchesEndpointConfiguration(of: expectedProfile)
    else {
      return false
    }
    if requireRunningLoop && (!isRunning || isPausedInBackground) {
      return false
    }
    return true
  }

  private func makeEndpointBackend(
    profile: ServerProfile,
    endpoint: ServerEndpoint,
    transport: any RPCTransport
  ) -> any TorrentBackend {
    let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
      for: profile,
      to: endpoint
    )
    let targetProfile = profile.profile(
      using: endpoint,
      includeStoredCredentials: sendCredentials
    )
    return backendFactory(targetProfile, transport)
  }

  private func attemptFailoverIfEligible(
    for profileID: UUID,
    generation: UInt64,
    attemptID: UInt64,
    overlapsEnforcement: Bool,
    fallbackOutcome: PollOutcome,
    requireRunningLoop: Bool = false
  ) async -> FleetSnapshotUpdate? {
    guard let snapshotState = states[profileID],
      snapshotState.pollGeneration == generation,
      snapshotState.latestAttemptID == attemptID
    else {
      return nil
    }
    let profile = snapshotState.profile
    let currentEndpoint = snapshotState.activeEndpoint
    let baselineIdentity = snapshotState.lastIdentity
    let activeTransport = transport
    let timeout = requestTimeout
    let sleepFn = sleepHandler

    let failoverPolicy = EndpointFailoverPolicy(probeTimeout: timeout)
    let result = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: currentEndpoint,
      baselineIdentity: baselineIdentity,
      policy: failoverPolicy,
      sleepHandler: sleepFn,
      isCurrent: { [weak self] in
        guard let self else { return false }
        return await self.isFailoverCurrent(
          profileID: profileID,
          expectedProfile: profile,
          generation: generation,
          attemptID: attemptID,
          requireRunningLoop: requireRunningLoop
        )
      },
      backendFactory: { [backendFactory] probeProfile in
        backendFactory(probeProfile, activeTransport)
      }
    )

    guard !Task.isCancelled,
      var latest = states[profileID],
      latest.pollGeneration == generation,
      latest.latestAttemptID == attemptID,
      latest.profile.matchesEndpointConfiguration(of: profile)
    else {
      return nil
    }

    switch result {
    case .switched(let endpoint, let session, let stats, let identity, let summaries, let records):
      for record in records {
        latest.endpointRecords[record.endpointID] = record
      }
      latest.activeEndpoint = endpoint
      latest.client = makeEndpointBackend(
        profile: latest.profile,
        endpoint: endpoint,
        transport: activeTransport
      )
      latest.pollGeneration = allocatePollGeneration()
      latest.lastIdentity = identity
      latest.pendingEndpointConfirmation = nil
      latest.consecutiveFailures = 0
      latest.tickCount &+= 1
      latest.lastSessionConfig = session
      // Always re-verify PT Safe Mode on the next cycle after switching endpoints.
      latest.needsSessionRefresh = true
      let errorCount = summaries.filter(\.hasError).count
      let health = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: true,
        isPTSafe: session.isPTSafe,
        errorTorrentCount: errorCount,
        lastErrorMessage: nil
      )
      latest.snapshot = FleetServerSnapshot(
        id: latest.profile.id,
        profileName: latest.profile.name,
        displayAddress: endpoint.displayAddress,
        engine: latest.profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: health,
        isConnected: true,
        downloadSpeed: stats.downloadSpeed,
        uploadSpeed: stats.uploadSpeed,
        activeTorrentCount: stats.activeTorrentCount,
        totalTorrentCount: max(stats.torrentCount, summaries.count),
        errorTorrentCount: errorCount,
        isPTSafe: session.isPTSafe,
        unsafeProtocols: session.unsafeProtocols,
        lastErrorMessage: nil,
        lastUpdatedAt: Date(),
        connectionGeneration: latest.pollGeneration,
        torrentSummaries: summaries
      )
      latest.safetyUpdatedAt = latest.snapshot.lastUpdatedAt
      let update = emitUpdate(for: &latest)
      states[profileID] = latest
      return update

    case .needsConfirmation(let request, let records):
      for record in records {
        latest.endpointRecords[record.endpointID] = record
      }
      latest.pendingEndpointConfirmation = request
      latest.consecutiveFailures += 1
      latest.lastSessionConfig = nil
      latest.needsSessionRefresh = true
      let message = SensitiveTextRedactor.redactSensitiveText(request.reason)
      latest.snapshot = FleetServerSnapshot(
        id: latest.profile.id,
        profileName: latest.profile.name,
        displayAddress: latest.activeEndpoint.displayAddress,
        engine: latest.profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: .error,
        isConnected: false,
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 0,
        totalTorrentCount: 0,
        errorTorrentCount: 0,
        isPTSafe: nil,
        unsafeProtocols: [],
        lastErrorMessage: message,
        lastUpdatedAt: Date(),
        connectionGeneration: latest.pollGeneration,
        torrentSummaries: []
      )
      latest.safetyUpdatedAt = latest.snapshot.lastUpdatedAt
      let update = emitUpdate(for: &latest)
      states[profileID] = latest
      return update

    case .stopped(_, _, let redactedMessage, let records):
      for record in records {
        latest.endpointRecords[record.endpointID] = record
      }
      latest.consecutiveFailures += 1
      latest.lastSessionConfig = nil
      latest.needsSessionRefresh = true
      latest.snapshot = FleetServerSnapshot(
        id: latest.profile.id,
        profileName: latest.profile.name,
        displayAddress: latest.activeEndpoint.displayAddress,
        engine: latest.profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: .error,
        isConnected: false,
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 0,
        totalTorrentCount: 0,
        errorTorrentCount: 0,
        isPTSafe: nil,
        unsafeProtocols: [],
        lastErrorMessage: redactedMessage,
        lastUpdatedAt: Date(),
        connectionGeneration: latest.pollGeneration,
        torrentSummaries: []
      )
      latest.safetyUpdatedAt = latest.snapshot.lastUpdatedAt
      let update = emitUpdate(for: &latest)
      states[profileID] = latest
      return update

    case .exhausted(let records):
      for record in records {
        latest.endpointRecords[record.endpointID] = record
      }
      return applyOutcome(
        fallbackOutcome,
        to: &latest,
        profileID: profileID,
        overlapsEnforcement: overlapsEnforcement
      )

    case .cancelled:
      return nil
    }
  }

  @discardableResult
  private func applyOutcome(
    _ outcome: PollOutcome,
    to state: inout ProfileState,
    profileID: UUID,
    overlapsEnforcement: Bool
  ) -> FleetSnapshotUpdate {
    if outcome.succeeded {
      state.consecutiveFailures = 0
      state.tickCount &+= 1
      state.lastSessionConfig = outcome.sessionConfig
      if let identity = outcome.identity {
        state.lastIdentity = identity
      }
      state.pendingEndpointConfirmation = nil
      // A concurrent session-set may have reached the server after this poll read its config.
      state.needsSessionRefresh = outcome.needsSessionRefresh || overlapsEnforcement
    } else {
      state.consecutiveFailures += 1
      state.lastSessionConfig = nil
      state.needsSessionRefresh = true
    }
    if outcome.refreshedSafety {
      state.safetyUpdatedAt = outcome.snapshot.lastUpdatedAt ?? Date()
    }
    let raw = outcome.snapshot
    let preservedUpdatedAt = outcome.succeeded ? raw.lastUpdatedAt : state.snapshot.lastUpdatedAt
    state.snapshot = FleetServerSnapshot(
      id: raw.id,
      profileName: raw.profileName,
      displayAddress: raw.displayAddress,
      engine: raw.engine,
      isSelected: raw.isSelected,
      isMonitoringEnabled: raw.isMonitoringEnabled,
      health: raw.health,
      isConnected: raw.isConnected,
      downloadSpeed: raw.downloadSpeed,
      uploadSpeed: raw.uploadSpeed,
      activeTorrentCount: raw.activeTorrentCount,
      totalTorrentCount: raw.totalTorrentCount,
      errorTorrentCount: raw.errorTorrentCount,
      isPTSafe: raw.isPTSafe,
      unsafeProtocols: raw.unsafeProtocols,
      lastErrorMessage: raw.lastErrorMessage,
      lastUpdatedAt: preservedUpdatedAt,
      connectionGeneration: state.pollGeneration,
      torrentSummaries: raw.torrentSummaries,
      didInspectTrackersForErrors: raw.didInspectTrackersForErrors,
      hasIncompleteTrackerInspection: raw.hasIncompleteTrackerInspection
    )
    let update = emitUpdate(for: &state)
    states[profileID] = state
    return update
  }

  private static func executePoll(
    profile: ServerProfile,
    activeEndpoint: ServerEndpoint,
    client: any TorrentBackend,
    timeout: TimeInterval,
    fetchSession: Bool,
    previousSession: SessionConfig?,
    inspectAllErrors: Bool = false
  ) async -> PollOutcome? {
    if Task.isCancelled {
      return nil
    }
    let shouldInspectTrackers = inspectAllErrors && client is QBittorrentBackend
    let errorBox = NetworkErrorObservation.Box()
    do {
      let (telemetry, sessionOutcome) = try await NetworkErrorObservation.$current.withValue(
        errorBox
      ) {
        async let telemetryTask: FleetPollTelemetry = {
          if shouldInspectTrackers, let qb = client as? QBittorrentBackend {
            return try await qb.getFleetTelemetry(timeout: timeout, inspectAllErrors: true)
          }
          return try await client.getFleetTelemetry(timeout: timeout)
        }()
        async let sessionOutcomeTask = fetchSessionOutcome(
          client: client,
          timeout: timeout,
          fetchSession: fetchSession
        )
        let fetchedTelemetry = try await telemetryTask
        let fetchedSession = await sessionOutcomeTask
        return (fetchedTelemetry, fetchedSession)
      }
      if Task.isCancelled || sessionOutcome == .cancelled {
        return nil
      }

      let resolvedSession: SessionConfig?
      let isPTSafe: Bool?
      let unsafeProtocols: [String]
      let needsSessionRefresh: Bool

      switch sessionOutcome {
      case .skipped:
        resolvedSession = previousSession
        isPTSafe = previousSession?.isPTSafe
        unsafeProtocols = previousSession?.unsafeProtocols ?? []
        needsSessionRefresh = previousSession == nil
      case .fetched(let config):
        resolvedSession = config
        isPTSafe = config.isPTSafe
        unsafeProtocols = config.unsafeProtocols
        needsSessionRefresh = false
      case .failed:
        if let previousSession, previousSession.isPTSafe == false {
          resolvedSession = previousSession
          isPTSafe = false
          unsafeProtocols = previousSession.unsafeProtocols
        } else {
          resolvedSession = nil
          isPTSafe = nil
          unsafeProtocols = []
        }
        needsSessionRefresh = true
      case .cancelled:
        return nil
      }

      let stats = telemetry.stats
      let summaries = telemetry.summaries
      let identity = resolvedSession.map {
        ServerIdentitySnapshot.capture(
          engine: profile.engine,
          session: $0,
          stats: stats,
          summaries: summaries
        )
      }
      let errorCount = summaries.filter(\.hasError).count
      let health = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: true,
        isPTSafe: isPTSafe,
        errorTorrentCount: errorCount,
        lastErrorMessage: nil
      )
      let snapshot = FleetServerSnapshot(
        id: profile.id,
        profileName: profile.name,
        displayAddress: activeEndpoint.displayAddress,
        engine: profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: health,
        isConnected: true,
        downloadSpeed: stats.downloadSpeed,
        uploadSpeed: stats.uploadSpeed,
        activeTorrentCount: stats.activeTorrentCount,
        totalTorrentCount: max(stats.torrentCount, summaries.count),
        errorTorrentCount: errorCount,
        isPTSafe: isPTSafe,
        unsafeProtocols: unsafeProtocols,
        lastErrorMessage: nil,
        lastUpdatedAt: Date(),
        torrentSummaries: summaries,
        didInspectTrackersForErrors: shouldInspectTrackers,
        hasIncompleteTrackerInspection: telemetry.hasIncompleteTrackerInspection
      )
      return PollOutcome(
        snapshot: snapshot,
        sessionConfig: resolvedSession,
        identity: identity,
        needsSessionRefresh: needsSessionRefresh,
        succeeded: true,
        refreshedSafety: fetchSession,
        failureClassification: nil
      )
    } catch {
      if isCancellationError(error) {
        return nil
      }
      let failureClassification = EndpointFailureClassification.classify(
        error: error,
        observedURLErrorCode: errorBox.lastURLErrorCode
      )
      let redactedError = SafetyRedactor.redactError(error, secrets: [profile.password])
      let health = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: false,
        isPTSafe: nil,
        errorTorrentCount: 0,
        lastErrorMessage: redactedError
      )
      let snapshot = FleetServerSnapshot(
        id: profile.id,
        profileName: profile.name,
        displayAddress: activeEndpoint.displayAddress,
        engine: profile.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: health,
        isConnected: false,
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 0,
        totalTorrentCount: 0,
        errorTorrentCount: 0,
        isPTSafe: nil,
        unsafeProtocols: [],
        lastErrorMessage: redactedError,
        lastUpdatedAt: nil,
        torrentSummaries: []
      )
      return PollOutcome(
        snapshot: snapshot,
        sessionConfig: nil,
        identity: nil,
        needsSessionRefresh: true,
        succeeded: false,
        refreshedSafety: true,
        failureClassification: failureClassification
      )
    }
  }

  private static func fetchSessionOutcome(
    client: any TorrentBackend,
    timeout: TimeInterval,
    fetchSession: Bool
  ) async -> SessionFetchOutcome {
    guard fetchSession else { return .skipped }
    do {
      let config = try await client.getSession(timeout: timeout)
      return .fetched(config)
    } catch {
      if isCancellationError(error) {
        return .cancelled
      }
      return .failed
    }
  }

  private static func isCancellationError(_ error: Error) -> Bool {
    // Only treat genuine task cancellation or profile/generation changes as cancellation.
    // Transient transport cancellations (URLError(.cancelled), which RPC clients map to
    // CancellationError) while !Task.isCancelled must retry with backoff instead of
    // terminating the polling loop.
    if Task.isCancelled {
      return true
    }
    if case TransmissionRPCError.profileChanged = error {
      return true
    }
    return false
  }
}
