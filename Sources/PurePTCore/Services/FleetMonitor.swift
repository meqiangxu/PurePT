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
    return URLSession(configuration: configuration)
  }()

  private struct ProfileState {
    var profile: ServerProfile
    var client: TransmissionRPCClient
    var task: Task<Void, Never>?
    var consecutiveFailures: Int = 0
    var pollGeneration: UInt64 = 1
    var tickCount: Int = 0
    var lastSessionConfig: SessionConfig?
    var snapshot: FleetServerSnapshot
  }

  private struct PollOutcome: Sendable {
    let snapshot: FleetServerSnapshot
    let sessionConfig: SessionConfig?
    let succeeded: Bool
  }

  private let transport: any RPCTransport
  private let requestTimeout: TimeInterval
  private var pollingInterval: Double = defaultPollingInterval
  private var isPausedInBackground = false
  private var isRunning = false
  private var states: [UUID: ProfileState] = [:]
  private var onSnapshotUpdated: (@Sendable (FleetServerSnapshot) -> Void)?

  /// Creates a `FleetMonitor` using `transport` (defaults to `FleetMonitor.defaultSession`).
  public init(
    transport: (any RPCTransport)? = nil,
    requestTimeout: TimeInterval = defaultRequestTimeout
  ) {
    self.transport = transport ?? Self.defaultSession
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0
      ? requestTimeout
      : Self.defaultRequestTimeout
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
    isRunning: Bool
  ) {
    self.isRunning = isRunning
    let monitoredProfiles = profiles.filter {
      $0.id != selectedProfileID && $0.fleetMonitoringEnabled
    }
    let targetIDs = Set(monitoredProfiles.map(\.id))

    for existingID in Array(states.keys) where !targetIDs.contains(existingID) {
      states[existingID]?.task?.cancel()
      states.removeValue(forKey: existingID)
    }

    for profile in monitoredProfiles {
      if var existing = states[profile.id] {
        let endpointOrAuthChanged =
          !existing.profile.matchesEndpoint(of: profile)
          || existing.profile.username != profile.username
          || existing.profile.password != profile.password
        let nameChanged = existing.profile.name != profile.name
        existing.profile = profile
        if endpointOrAuthChanged {
          existing.task?.cancel()
          existing.task = nil
          existing.client = TransmissionRPCClient(profile: profile, transport: transport)
          existing.consecutiveFailures = 0
          existing.tickCount = 0
          existing.lastSessionConfig = nil
          existing.pollGeneration &+= 1
          existing.snapshot = FleetServerSnapshot.connecting(for: profile, isSelected: false)
          states[profile.id] = existing
          onSnapshotUpdated?(existing.snapshot)
        } else {
          if nameChanged {
            let previous = existing.snapshot
            existing.snapshot = FleetServerSnapshot(
              id: previous.id,
              profileName: profile.name,
              displayAddress: profile.displayAddress,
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
              torrentSummaries: previous.torrentSummaries
            )
            onSnapshotUpdated?(existing.snapshot)
          }
          states[profile.id] = existing
        }
      } else {
        let initial = FleetServerSnapshot.connecting(for: profile, isSelected: false)
        let client = TransmissionRPCClient(profile: profile, transport: transport)
        states[profile.id] = ProfileState(
          profile: profile,
          client: client,
          snapshot: initial
        )
        onSnapshotUpdated?(initial)
      }
    }

    if !isRunning || isPausedInBackground {
      cancelAllTasks()
    } else {
      startMissingTasks()
    }
  }

  /// Performs a single immediate poll for `profile` and updates cached state if monitored.
  public func pollProfileOnce(
    _ profile: ServerProfile,
    forceSessionFetch: Bool = true
  ) async -> FleetServerSnapshot {
    let existingState = states[profile.id]
    let client: TransmissionRPCClient
    let generation: UInt64
    let previousSession: SessionConfig?
    if let existingState, existingState.profile.matchesEndpoint(of: profile),
      existingState.profile.username == profile.username,
      existingState.profile.password == profile.password
    {
      client = existingState.client
      generation = existingState.pollGeneration
      previousSession = existingState.lastSessionConfig
    } else {
      client = TransmissionRPCClient(profile: profile, transport: transport)
      generation = (existingState?.pollGeneration ?? 0) &+ 1
      previousSession = nil
    }

    let outcome = await Self.executePoll(
      profile: profile,
      client: client,
      timeout: requestTimeout,
      fetchSession: forceSessionFetch || previousSession == nil,
      previousSession: previousSession
    )

    if !Task.isCancelled, var current = states[profile.id], current.pollGeneration == generation {
      applyOutcome(outcome, to: &current, profileID: profile.id)
    }
    return outcome.snapshot
  }

  /// Concurrently polls all opt-in non-selected profiles once and returns updated snapshots.
  public func pollAllMonitoredOnce(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    forceSessionFetch: Bool = true
  ) async -> [UUID: FleetServerSnapshot] {
    let targets = profiles.filter { $0.id != selectedProfileID && $0.fleetMonitoringEnabled }
    guard !targets.isEmpty else { return [:] }

    var results: [UUID: FleetServerSnapshot] = [:]
    await withTaskGroup(of: (UUID, FleetServerSnapshot).self) { group in
      for profile in targets {
        group.addTask {
          let snapshot = await self.pollProfileOnce(
            profile,
            forceSessionFetch: forceSessionFetch
          )
          return (profile.id, snapshot)
        }
      }
      for await (id, snapshot) in group {
        results[id] = snapshot
      }
    }
    return results
  }

  /// Enforces PT Safe Mode (`dht-enabled: false`, `pex-enabled: false`, `lpd-enabled: false`)
  /// on `profile` and refreshes its cached session config.
  public func enforcePTSafeMode(for profile: ServerProfile) async throws -> SessionConfig {
    let client =
      states[profile.id]?.client
      ?? TransmissionRPCClient(profile: profile, transport: transport)
    try await client.enforcePTSafeMode()
    let updatedConfig = try await client.getSession(timeout: requestTimeout)
    if var state = states[profile.id] {
      state.lastSessionConfig = updatedConfig
      let previous = state.snapshot
      let updatedHealth = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: previous.isConnected,
        isPTSafe: updatedConfig.isPTSafe,
        errorTorrentCount: previous.errorTorrentCount,
        lastErrorMessage: previous.lastErrorMessage
      )
      let updatedSnapshot = FleetServerSnapshot(
        id: previous.id,
        profileName: state.profile.name,
        displayAddress: state.profile.displayAddress,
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
        lastUpdatedAt: Date(),
        torrentSummaries: previous.torrentSummaries
      )
      state.snapshot = updatedSnapshot
      states[profile.id] = state
      onSnapshotUpdated?(updatedSnapshot)
    }
    return updatedConfig
  }

  /// Returns the current cached snapshots keyed by server profile ID.
  public func cachedSnapshots() -> [UUID: FleetServerSnapshot] {
    states.mapValues(\.snapshot)
  }

  /// Stops all background polling tasks and clears cached state.
  public func stopAll() {
    isRunning = false
    cancelAllTasks()
    states.removeAll()
  }

  private func cancelAllTasks() {
    for id in Array(states.keys) {
      states[id]?.task?.cancel()
      states[id]?.task = nil
    }
  }

  private func startMissingTasks() {
    for id in Array(states.keys) where states[id]?.task == nil {
      states[id]?.task = Task { [weak self] in
        await self?.runPollingLoop(for: id)
      }
    }
  }

  private func runPollingLoop(for profileID: UUID) async {
    while !Task.isCancelled {
      guard let state = states[profileID], isRunning, !isPausedInBackground else {
        return
      }
      let generation = state.pollGeneration
      let profile = state.profile
      let client = state.client
      let shouldFetchSession = state.lastSessionConfig == nil || (state.tickCount % 4 == 0)
      let previousSession = state.lastSessionConfig

      let outcome = await Self.executePoll(
        profile: profile,
        client: client,
        timeout: requestTimeout,
        fetchSession: shouldFetchSession,
        previousSession: previousSession
      )

      guard !Task.isCancelled else { return }
      guard var latest = states[profileID], latest.pollGeneration == generation else {
        return
      }

      applyOutcome(outcome, to: &latest, profileID: profileID)

      let delay: TimeInterval
      if latest.consecutiveFailures > 0 {
        let index = min(
          latest.consecutiveFailures - 1,
          Self.disconnectedBackoffSchedule.count - 1
        )
        delay = max(pollingInterval, Self.disconnectedBackoffSchedule[index])
      } else {
        delay = pollingInterval
      }

      try? await Task.sleep(for: .seconds(delay))
    }
  }

  private func applyOutcome(
    _ outcome: PollOutcome,
    to state: inout ProfileState,
    profileID: UUID
  ) {
    if outcome.succeeded {
      state.consecutiveFailures = 0
      state.tickCount &+= 1
      if let sessionConfig = outcome.sessionConfig {
        state.lastSessionConfig = sessionConfig
      }
    } else {
      state.consecutiveFailures += 1
    }
    state.snapshot = outcome.snapshot
    states[profileID] = state
    onSnapshotUpdated?(outcome.snapshot)
  }

  private static func executePoll(
    profile: ServerProfile,
    client: TransmissionRPCClient,
    timeout: TimeInterval,
    fetchSession: Bool,
    previousSession: SessionConfig?
  ) async -> PollOutcome {
    do {
      async let statsTask = client.getSessionStats(timeout: timeout)
      async let summariesTask = client.getFleetTorrentSummaries(timeout: timeout)
      async let sessionTask: SessionConfig? =
        fetchSession ? (try? await client.getSession(timeout: timeout)) : nil

      let stats = try await statsTask
      let summaries = try await summariesTask
      let resolvedSession = (await sessionTask) ?? previousSession

      let errorCount = summaries.filter(\.hasError).count
      let isPTSafe = resolvedSession?.isPTSafe
      let unsafeProtocols = resolvedSession?.unsafeProtocols ?? []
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
        displayAddress: profile.displayAddress,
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
        torrentSummaries: summaries
      )
      return PollOutcome(snapshot: snapshot, sessionConfig: resolvedSession, succeeded: true)
    } catch {
      let redactedError = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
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
        displayAddress: profile.displayAddress,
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
        lastUpdatedAt: Date(),
        torrentSummaries: []
      )
      return PollOutcome(snapshot: snapshot, sessionConfig: nil, succeeded: false)
    }
  }
}
