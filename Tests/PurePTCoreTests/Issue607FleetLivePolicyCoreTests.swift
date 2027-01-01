import Foundation
import Testing

@testable import PurePTCore

private actor LivePolicyBox {
  private var policy: FleetBatchProtectionPolicy

  init(_ policy: FleetBatchProtectionPolicy) {
    self.policy = policy
  }

  func current() -> FleetBatchProtectionPolicy {
    policy
  }

  func set(_ newPolicy: FleetBatchProtectionPolicy) {
    policy = newPolicy
  }
}

private actor CountingLivePolicyBox {
  private var sequence: [FleetBatchProtectionPolicy]
  private var index = 0

  init(_ sequence: [FleetBatchProtectionPolicy]) {
    self.sequence = sequence
  }

  func next() -> FleetBatchProtectionPolicy {
    let clamped = min(index, max(0, sequence.count - 1))
    index += 1
    return sequence[clamped]
  }
}

private actor LivePolicyGate {
  private var isOpen = false
  private var entered = false
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var openWaiters: [CheckedContinuation<Void, Never>] = []

  func markEnteredAndWait() async {
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if isOpen { return }
    await withCheckedContinuation { continuation in
      if isOpen {
        continuation.resume()
      } else {
        openWaiters.append(continuation)
      }
    }
  }

  func waitUntilEntered(timeoutSeconds: TimeInterval = 30) async -> Bool {
    if entered { return true }
    return await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitEntered()
        return true
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      return result
    }
  }

  private func awaitEntered() async {
    if entered { return }
    await withCheckedContinuation { continuation in
      if entered {
        continuation.resume()
      } else {
        enteredWaiters.append(continuation)
      }
    }
  }

  func open() {
    isOpen = true
    let waiters = openWaiters
    openWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private actor LivePolicyMockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private var sessionConfig: SessionConfig
  private var enforceSucceeds: Bool
  private var enforceMakesSafe: Bool

  private(set) var startCalls: [[TorrentID]] = []
  private(set) var stopCalls: [[TorrentID]] = []
  private(set) var getSessionCalls = 0
  private(set) var enforceCalls = 0
  private(set) var getTorrentsCalls = 0
  private(set) var eventLog: [String] = []

  private var getTorrentsHook: (@Sendable () async -> Void)?
  private var startHook: (@Sendable ([TorrentID]) async -> Void)?
  private var stopHook: (@Sendable ([TorrentID]) async -> Void)?

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig,
    enforceSucceeds: Bool = true,
    enforceMakesSafe: Bool = true
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.enforceSucceeds = enforceSucceeds
    self.enforceMakesSafe = enforceMakesSafe
  }

  func setGetTorrentsHook(_ hook: (@Sendable () async -> Void)?) {
    getTorrentsHook = hook
  }

  func setStartHook(_ hook: (@Sendable ([TorrentID]) async -> Void)?) {
    startHook = hook
  }

  func setStopHook(_ hook: (@Sendable ([TorrentID]) async -> Void)?) {
    stopHook = hook
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue-607-mock", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    getSessionCalls += 1
    eventLog.append("session-get")
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    getSessionCalls += 1
    eventLog.append("session-get")
    return sessionConfig
  }

  func setSession(_ updates: SessionUpdate) async throws {}

  func enforcePTSafeMode() async throws {
    enforceCalls += 1
    eventLog.append("enforce")
    guard enforceSucceeds else {
      throw TransmissionRPCError.rpcError(result: "enforce failed")
    }
    if enforceMakesSafe {
      sessionConfig = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    }
  }

  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: SessionStats(), summaries: [])
  }
  func portTest() async throws -> Bool { true }
  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    FreeSpaceResult(path: path, sizeBytes: 1_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    getTorrentsCalls += 1
    eventLog.append("torrent-get")
    if let getTorrentsHook {
      await getTorrentsHook()
    }
    guard let ids else { return torrents }
    let idSet = Set(ids)
    return torrents.filter { idSet.contains($0.id) }
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    throw TransmissionRPCError.rpcError(result: "unused")
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    throw TransmissionRPCError.rpcError(result: "unused")
  }

  func startTorrents(ids: [TorrentID]?) async throws {
    let resolved = ids ?? []
    startCalls.append(resolved)
    eventLog.append("start:\(resolved.count)")
    if let startHook {
      await startHook(resolved)
    }
  }

  func stopTorrents(ids: [TorrentID]?) async throws {
    let resolved = ids ?? []
    stopCalls.append(resolved)
    eventLog.append("stop:\(resolved.count)")
    if let stopHook {
      await stopHook(resolved)
    }
  }

  func verifyTorrents(ids: [TorrentID]) async throws {}
  func reannounceTorrents(ids: [TorrentID]) async throws {}
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {}
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {}
}

private actor LivePolicyTestCounter {
  private var value = 0
  func increment() -> Int {
    value += 1
    return value
  }
}

@Suite("Issue #607 Fleet Batch Live Protection Policy (Core)")
struct Issue607FleetLivePolicyCoreTests {
  private static let now = Date(timeIntervalSince1970: 1_700_000_000)

  private static func makeHash(_ seed: Int) -> String {
    let hex = String(seed, radix: 16)
    return String(repeating: "0", count: max(0, 40 - hex.count)) + hex
  }

  private static func makeTorrent(
    seed: Int,
    status: TorrentStatus,
    trackerHost: String = "hr.tracker.example",
    secondsSeeding: Int64 = 60,
    ratio: Double = 0.1,
    hasTrackerStats: Bool = true,
    isPrivate: Bool = true
  ) -> Torrent {
    let hash = makeHash(seed)
    var torrent = Torrent(
      id: TorrentID(hash),
      name: "Torrent-\(seed)",
      status: status,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: ratio,
      uploadedEver: 100,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: hasTrackerStats
        ? [
          TrackerStat(
            id: 0,
            announce: "https://\(trackerHost)/announce",
            host: trackerHost,
            lastAnnounceSucceeded: true,
            lastAnnounceResult: "Success",
            lastAnnounceTime: 1_700_000_000,
            seederCount: 5,
            leecherCount: 1,
            downloadCount: 10
          )
        ] : [],
      hashString: hash,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding
    )
    torrent.telemetry.trackerStats = hasTrackerStats
    return torrent
  }

  private static func makePreview(
    action: FleetBatchActionKind,
    servers: [(profile: ServerProfile, torrents: [Torrent])],
    ptSafeModeEnabled: Bool,
    hitAndRunPolicy: HitAndRunPolicy
  ) -> FleetBatchPreview {
    var targets: [FleetBatchTarget] = []
    var contexts: [UUID: FleetBatchServerPreviewContext] = [:]
    for entry in servers {
      contexts[entry.profile.id] = FleetBatchServerPreviewContext(
        profile: entry.profile,
        connectionGeneration: 1,
        availability: .live,
        isPTSafe: false,
        unsafeProtocols: ["DHT"]
      )
      for torrent in entry.torrents {
        targets.append(
          FleetBatchTarget(
            rowID: FleetRowID(
              serverID: entry.profile.id,
              connectionGeneration: 1,
              torrentID: torrent.id
            ),
            serverID: entry.profile.id,
            connectionToken: entry.profile.fleetConnectionToken,
            connectionGeneration: 1,
            torrentID: torrent.id,
            fallbackExpectedName: nil,
            displayName: torrent.name,
            observedStatus: torrent.status,
            observedHitAndRunState: nil,
            observedAvailability: .live
          )
        )
      }
    }
    return FleetBatchExecutor.buildPreview(
      action: action,
      targets: targets,
      servers: contexts,
      hitAndRunPolicy: hitAndRunPolicy,
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: true,
      now: now
    )
  }

  private static func makeHRPolicy(
    isEnabled: Bool,
    minSeedHours: Double = 72
  ) -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: isEnabled,
      defaultRule: HitAndRunRule(
        minimumSeedHours: minSeedHours,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true
    )
  }

  @Test("Resume blocks chunk 2 when PT Safe Mode turns ON and enforcement fails")
  func resumeBlocksChunk2WhenPTSafeModeEnabledAndEnforceFails() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...4).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )
    let startCounter = LivePolicyTestCounter()
    await backend.setStartHook { _ in
      if await startCounter.increment() == 1 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
          )
        )
      }
    }

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let startCalls = await backend.startCalls
    let getSessionCalls = await backend.getSessionCalls
    let enforceCalls = await backend.enforceCalls
    #expect(startCalls.count == 1)
    #expect(startCalls[0].count == 2)
    #expect(getSessionCalls == 1)
    #expect(enforceCalls == 1)
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 2)
    let blockedOutcomes = result.serverResults[0].outcomes.filter {
      if case .ptSafeModeBlocked = $0.skipReason { return true }
      return false
    }
    #expect(blockedOutcomes.count == 2)
  }

  @Test("Resume verifies and enforces PT Safe Mode before chunk 2 when toggled ON")
  func resumeVerifiesAndEnforcesBeforeChunk2WhenToggledOn() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...4).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: true,
      enforceMakesSafe: true
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let startCounter = LivePolicyTestCounter()
    await backend.setStartHook { _ in
      if await startCounter.increment() == 1 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let eventLog = await backend.eventLog
    let enforceIndex = eventLog.firstIndex(of: "enforce")
    let lastStartIndex = eventLog.lastIndex(of: "start:2")
    let firstStartIndex = eventLog.firstIndex(of: "start:2")
    #expect(await backend.startCalls.count == 2)
    #expect(await backend.enforceCalls == 1)
    #expect(enforceIndex != nil && firstStartIndex != nil && lastStartIndex != nil)
    if let enforceIndex, let firstStartIndex, let lastStartIndex {
      #expect(firstStartIndex < enforceIndex)
      #expect(enforceIndex < lastStartIndex)
    }
    #expect(result.totalCounts.confirmed == 4)
  }

  @Test("Resume blocks chunk 2 without enforce when enforcePTSafeModeIfUnsafe flips false")
  func resumeRespectsLiveEnforceFlagBeforeEnforcing() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...4).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: true,
      enforceMakesSafe: true
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let startCounter = LivePolicyTestCounter()
    await backend.setStartHook { _ in
      if await startCounter.increment() == 1 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: false,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.startCalls.count == 1)
    #expect(await backend.getSessionCalls == 1)
    #expect(await backend.enforceCalls == 0)
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 2)
  }

  @Test("Resume catches PT Safe Mode toggle inside beforeChunkDispatch")
  func resumeCatchesPTSafeModeToggleInsideBeforeChunkDispatch() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...2).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )

    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      beforeChunkDispatch: { _, _ in
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
          )
        )
      },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.startCalls.isEmpty)
    #expect(await backend.getSessionCalls == 1)
    #expect(result.totalCounts.confirmed == 0)
    #expect(result.totalCounts.failed == 2)
  }

  @Test("Resume catches PT Safe Mode toggle during chunk 2 revalidateItems")
  func resumeCatchesPTSafeModeToggleDuringChunk2RevalidateItems() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...4).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let fetchCounter = LivePolicyTestCounter()
    await backend.setGetTorrentsHook {
      if await fetchCounter.increment() == 2 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.startCalls.count == 1)
    #expect(await backend.getSessionCalls == 1)
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 2)
  }

  @Test("Pause skips newly protected targets in chunk 2 when H&R turns ON")
  func pauseSkipsNewlyProtectedTargetsWhenHRToggledOn() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = [
      Self.makeTorrent(seed: 1, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 2, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 3, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 4, status: .seed, secondsSeeding: 500_000, ratio: 3.0),
    ]
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let stopCounter = LivePolicyTestCounter()
    await backend.setStopHook { _ in
      if await stopCounter.increment() == 1 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let stopCalls = await backend.stopCalls
    #expect(stopCalls.count == 2)
    #expect(stopCalls[0].count == 2)
    #expect(stopCalls[1] == [torrents[3].id])
    #expect(result.totalCounts.confirmed == 3)
    #expect(result.totalCounts.skipped == 1)
    let hrOutcome = result.serverResults[0].outcomes.first { $0.torrentID == torrents[2].id }
    let isHRProtected: Bool
    if case .hitAndRunProtected = hrOutcome?.skipReason {
      isHRProtected = true
    } else {
      isHRProtected = false
    }
    #expect(isHRProtected)
  }

  @Test("Pause skips newly protected targets when H&R tightens inside beforeChunkDispatch")
  func pauseSkipsTargetsWhenHRTightensInsideBeforeChunkDispatch() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = [
      Self.makeTorrent(seed: 1, status: .seed, secondsSeeding: 3600 * 24, ratio: 0.5),
      Self.makeTorrent(seed: 2, status: .seed, secondsSeeding: 3600 * 100, ratio: 2.0),
    ]
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let relaxedPolicy = Self.makeHRPolicy(isEnabled: true, minSeedHours: 12)
    let strictPolicy = Self.makeHRPolicy(isEnabled: true, minSeedHours: 72)
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: relaxedPolicy
      )
    )

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: relaxedPolicy
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: relaxedPolicy
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      beforeChunkDispatch: { _, _ in
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: strictPolicy
          )
        )
      },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let stopCalls = await backend.stopCalls
    #expect(stopCalls == [[torrents[1].id]])
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.skipped == 1)
  }

  @Test("Pause skips targets when trackerProfilesUnreadable flips true inside hook")
  func pauseSkipsUnverifiedWhenTrackerProfilesUnreadableFlipsTrue() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrent = Self.makeTorrent(
      seed: 1,
      status: .seed,
      trackerHost: "other.tracker.example",
      secondsSeeding: 500_000,
      ratio: 3.0,
      hasTrackerStats: false
    )
    let hrWithOverride = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 0, targetRatio: nil, conditionMode: .either),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "hr.tracker.example",
          rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
        )
      ]
    )
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: [torrent],
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: hrWithOverride,
        trackerProfiles: [],
        trackerProfilesUnreadable: false
      )
    )

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, [torrent])],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: hrWithOverride
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: hrWithOverride,
      trackerProfilesUnreadable: false
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      beforeChunkDispatch: { _, _ in
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: hrWithOverride,
            trackerProfiles: [],
            trackerProfilesUnreadable: true
          )
        )
      },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.stopCalls.isEmpty)
    #expect(result.serverResults[0].outcomes[0].skipReason == .hitAndRunUnverified)
  }

  @Test("Queued server observes PT Safe Mode toggle before its first chunk")
  func queuedServerObservesPTSafeModeToggleBeforeFirstChunk() async {
    let serverA = ServerProfile(name: "ServerA", host: "10.0.0.1", port: 9091)
    let serverB = ServerProfile(name: "ServerB", host: "10.0.0.2", port: 9091)
    let torrentsA = [Self.makeTorrent(seed: 1, status: .stopped)]
    let torrentsB = [Self.makeTorrent(seed: 2, status: .stopped)]
    let backendA = LivePolicyMockBackend(
      profile: serverA,
      torrents: torrentsA,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let backendB = LivePolicyMockBackend(
      profile: serverB,
      torrents: torrentsB,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: false,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let gate = LivePolicyGate()

    let preview = Self.makePreview(
      action: .resume,
      servers: [(serverA, torrentsA), (serverB, torrentsB)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        if id == serverA.id {
          return FleetBatchResolvedServer(
            profile: serverA,
            connectionGeneration: 1,
            isAvailable: true,
            backend: backendA
          )
        }
        if id == serverB.id {
          return FleetBatchResolvedServer(
            profile: serverB,
            connectionGeneration: 1,
            isAvailable: true,
            backend: backendB
          )
        }
        return nil
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      beforeChunkDispatch: { serverID, _ in
        if serverID == serverA.id {
          await gate.markEnteredAndWait()
        }
      },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let task = Task {
      await FleetBatchExecutor.execute(preview: preview, config: config, dependencies: deps)
    }

    let entered = await gate.waitUntilEntered(timeoutSeconds: 30)
    #expect(entered)
    await policyBox.set(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    await gate.open()

    let result = await task.value
    #expect(await backendA.startCalls.count == 1)
    #expect(await backendA.getSessionCalls == 1)
    #expect(await backendB.startCalls.isEmpty)
    #expect(await backendB.getSessionCalls == 1)
    #expect(result.serverResults.first { $0.serverID == serverA.id }?.counts.confirmed == 1)
    #expect(result.serverResults.first { $0.serverID == serverB.id }?.counts.failed == 1)
  }

  @Test("Oscillating pause policy during post-hook recheck fails closed cleanly")
  func oscillatingPausePolicyFailsClosed() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrent = Self.makeTorrent(seed: 1, status: .seed, secondsSeeding: 500_000, ratio: 3.0)
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: [torrent],
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let p1 = FleetBatchProtectionPolicy(
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true, minSeedHours: 1)
    )
    let p2 = FleetBatchProtectionPolicy(
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true, minSeedHours: 2)
    )
    let p3 = FleetBatchProtectionPolicy(
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true, minSeedHours: 3)
    )
    let p4 = FleetBatchProtectionPolicy(
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true, minSeedHours: 4)
    )
    let box = CountingLivePolicyBox([p1, p1, p2, p3, p4])

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, [torrent])],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: p1.hitAndRunPolicy
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: p1.hitAndRunPolicy
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await box.next()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.stopCalls.isEmpty)
    #expect(result.serverResults[0].outcomes[0].skipReason == .hitAndRunUnverified)
  }

  @Test("Pause catches H&R toggle during chunk 2 revalidateItems")
  func pauseCatchesHRToggleDuringChunk2RevalidateItems() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = [
      Self.makeTorrent(seed: 1, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 2, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 3, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 4, status: .seed, secondsSeeding: 500_000, ratio: 3.0),
    ]
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let fetchCounter = LivePolicyTestCounter()
    await backend.setGetTorrentsHook {
      if await fetchCounter.increment() == 2 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let stopCalls = await backend.stopCalls
    #expect(stopCalls.count == 2)
    #expect(stopCalls[0].count == 2)
    #expect(stopCalls[1] == [torrents[3].id])
    #expect(result.totalCounts.confirmed == 3)
    #expect(result.totalCounts.skipped == 1)
  }

  @Test("Pause catches H&R toggle during chunk 0 initial revalidateItems")
  func pauseCatchesHRToggleDuringChunk0InitialRevalidateItems() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = [
      Self.makeTorrent(seed: 1, status: .seed, secondsSeeding: 60, ratio: 0.1),
      Self.makeTorrent(seed: 2, status: .seed, secondsSeeding: 500_000, ratio: 3.0),
    ]
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let fetchCounter = LivePolicyTestCounter()
    await backend.setGetTorrentsHook {
      if await fetchCounter.increment() == 1 {
        await policyBox.set(
          FleetBatchProtectionPolicy(
            ptSafeModeEnabled: true,
            hitAndRunPolicy: Self.makeHRPolicy(isEnabled: true)
          )
        )
      }
    }

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      liveProtectionPolicy: {
        await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    let stopCalls = await backend.stopCalls
    #expect(stopCalls == [[torrents[1].id]])
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.skipped == 1)
  }

  @Test("Unavailable liveProtectionPolicy returning nil fails closed mid-chunk")
  func unavailableLiveProtectionPolicyFailsClosed() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let publicTorrent = Self.makeTorrent(
      seed: 1,
      status: .seed,
      secondsSeeding: 60,
      ratio: 0.1,
      isPrivate: false
    )
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: [publicTorrent],
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let policyBox = LivePolicyBox(
      FleetBatchProtectionPolicy(
        ptSafeModeEnabled: true,
        hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
      )
    )
    let isAvailableBox = LivePolicyTestCounter()

    let preview = Self.makePreview(
      action: .pause,
      servers: [(profile, [publicTorrent])],
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now },
      beforeChunkDispatch: { _, _ in
        _ = await isAvailableBox.increment()
      },
      liveProtectionPolicy: {
        // Flip to nil right after beforeChunkDispatch to simulate deallocated AppState.
        let count = await isAvailableBox.increment()
        if count >= 4 {
          return nil
        }
        return await policyBox.current()
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.stopCalls.isEmpty)
    #expect(result.serverResults[0].outcomes[0].skipReason == .serverMissing)
    #expect(result.totalCounts.confirmed == 0)
  }

  @Test("Nil liveProtectionPolicy preserves static config fallback")
  func nilLiveProtectionPolicyUsesStaticConfig() async {
    let profile = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let torrents = (1...2).map { Self.makeTorrent(seed: $0, status: .stopped) }
    let backend = LivePolicyMockBackend(
      profile: profile,
      torrents: torrents,
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    )
    let preview = Self.makePreview(
      action: .resume,
      servers: [(profile, torrents)],
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: 2,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: Self.makeHRPolicy(isEnabled: false)
    )
    let deps = FleetBatchDependencies(
      resolveServer: { id in
        guard id == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionGeneration: 1,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { Self.now }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: deps
    )

    #expect(await backend.getSessionCalls == 0)
    #expect(await backend.startCalls.count == 1)
    #expect(result.totalCounts.confirmed == 2)
  }
}
