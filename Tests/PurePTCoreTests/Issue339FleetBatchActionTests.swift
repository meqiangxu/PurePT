import Foundation
import Testing

@testable import PurePTCore

private actor BatchConcurrencyTracker {
  private(set) var current = 0
  private(set) var peak = 0

  func enter() {
    current += 1
    if current > peak { peak = current }
  }

  func exit() {
    current = max(0, current - 1)
  }
}

private actor BatchMockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private var sessionConfig: SessionConfig
  private var enforceSucceeds: Bool
  private var enforceMakesSafe: Bool

  private(set) var stopCalls: [[TorrentID]] = []
  private(set) var startCalls: [[TorrentID]] = []
  private(set) var verifyCalls: [[TorrentID]] = []
  private(set) var reannounceCalls: [[TorrentID]] = []
  private(set) var removeCalls: [([TorrentID], Bool)] = []
  private(set) var enforceCalls = 0
  private(set) var getSessionCalls = 0
  private(set) var currentInFlightMutations = 0
  private(set) var peakInFlightMutations = 0

  private var stopHandler: (@Sendable ([TorrentID]) async throws -> Void)?
  private var startHandler: (@Sendable ([TorrentID]) async throws -> Void)?
  private var verifyHandler: (@Sendable ([TorrentID]) async throws -> Void)?
  private var reannounceHandler: (@Sendable ([TorrentID]) async throws -> Void)?
  private var getTorrentsHandler: (@Sendable ([TorrentID]?) async throws -> [Torrent])?

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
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

  func setTorrents(_ newTorrents: [Torrent]) { torrents = newTorrents }
  func setSessionConfig(_ newConfig: SessionConfig) { sessionConfig = newConfig }
  func setEnforceBehavior(succeeds: Bool, makesSafe: Bool) {
    enforceSucceeds = succeeds
    enforceMakesSafe = makesSafe
  }
  func setStopHandler(_ handler: (@Sendable ([TorrentID]) async throws -> Void)?) {
    stopHandler = handler
  }
  func setStartHandler(_ handler: (@Sendable ([TorrentID]) async throws -> Void)?) {
    startHandler = handler
  }
  func setVerifyHandler(_ handler: (@Sendable ([TorrentID]) async throws -> Void)?) {
    verifyHandler = handler
  }
  func setReannounceHandler(_ handler: (@Sendable ([TorrentID]) async throws -> Void)?) {
    reannounceHandler = handler
  }
  func setGetTorrentsHandler(_ handler: (@Sendable ([TorrentID]?) async throws -> [Torrent])?) {
    getTorrentsHandler = handler
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "batch-mock", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    getSessionCalls += 1
    return sessionConfig
  }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    getSessionCalls += 1
    return sessionConfig
  }
  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {
    enforceCalls += 1
    guard enforceSucceeds else {
      throw TransmissionRPCError.rpcError(result: "cannot enforce")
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
    if let getTorrentsHandler {
      return try await getTorrentsHandler(ids)
    }
    guard let ids else { return torrents }
    let set = Set(ids)
    return torrents.filter { set.contains($0.id) }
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
    currentInFlightMutations += 1
    peakInFlightMutations = max(peakInFlightMutations, currentInFlightMutations)
    defer { currentInFlightMutations = max(0, currentInFlightMutations - 1) }
    if let startHandler { try await startHandler(resolved) }
  }

  func stopTorrents(ids: [TorrentID]?) async throws {
    let resolved = ids ?? []
    stopCalls.append(resolved)
    currentInFlightMutations += 1
    peakInFlightMutations = max(peakInFlightMutations, currentInFlightMutations)
    defer { currentInFlightMutations = max(0, currentInFlightMutations - 1) }
    if let stopHandler { try await stopHandler(resolved) }
  }

  func verifyTorrents(ids: [TorrentID]) async throws {
    verifyCalls.append(ids)
    currentInFlightMutations += 1
    peakInFlightMutations = max(peakInFlightMutations, currentInFlightMutations)
    defer { currentInFlightMutations = max(0, currentInFlightMutations - 1) }
    if let verifyHandler { try await verifyHandler(ids) }
  }

  func reannounceTorrents(ids: [TorrentID]) async throws {
    reannounceCalls.append(ids)
    currentInFlightMutations += 1
    peakInFlightMutations = max(peakInFlightMutations, currentInFlightMutations)
    defer { currentInFlightMutations = max(0, currentInFlightMutations - 1) }
    if let reannounceHandler { try await reannounceHandler(ids) }
  }

  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    removeCalls.append((ids, deleteLocalData))
  }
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

@Suite("Issue #339 Cross-Server Batch Actions Core")
struct Issue339FleetBatchActionTests {
  private static let hashShared = TorrentID(String(repeating: "a", count: 40))
  private static let hashTwo = TorrentID(String(repeating: "b", count: 40))
  private static let hashThree = TorrentID(String(repeating: "c", count: 40))

  private static func makeProfile(
    name: String,
    host: String,
    port: Int = 9091,
    engine: EngineKind = .transmission
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: port,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      fleetMonitoringEnabled: true,
      engine: engine
    )
  }

  private static func makeTorrent(
    id: TorrentID,
    name: String = "Release",
    status: TorrentStatus = .seed,
    isPrivate: Bool = true,
    secondsSeeding: Int64 = 100,
    uploadRatio: Double = 0.2,
    trackerHost: String = "tracker.example"
  ) -> Torrent {
    Torrent(
      id: id,
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: 200,
      downloadedEver: 1_024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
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
      ],
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding
    )
  }

  private static func makeTarget(
    profile: ServerProfile,
    generation: UInt64 = 1,
    torrent: Torrent,
    availability: FleetServerAvailability = .live,
    hitAndRunState: FleetHitAndRunState = .notApplicable
  ) -> FleetBatchTarget {
    FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: generation, torrentID: torrent.id),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: generation,
      torrentID: torrent.id,
      fallbackExpectedName: torrent.id.isFallbackTransmissionID ? torrent.name : nil,
      displayName: torrent.name,
      observedStatus: torrent.status,
      observedHitAndRunState: hitAndRunState,
      observedAvailability: availability
    )
  }

  @Test("Empty selection never translates into an all-torrents call or history record")
  func emptySelectionIsNoOp() async {
    let serverA = Self.makeProfile(name: "A", host: "10.0.0.1")
    let backendA = BatchMockBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(id: Self.hashShared)]
    )
    let logStore = InMemoryBatchOperationLogStore()
    let limiter = ReannounceRateLimiter(cooldownSeconds: 60)

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    #expect(preview.isEmptySelection)
    #expect(!preview.canExecute)
    #expect(preview.serverGroups.isEmpty)

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(),
      dependencies: FleetBatchDependencies(
        resolveServer: { id in
          guard id == serverA.id else { return nil }
          return FleetBatchResolvedServer(
            profile: serverA,
            connectionGeneration: 1,
            isAvailable: true,
            backend: backendA
          )
        },
        logStore: logStore,
        rateLimiter: limiter
      )
    )

    #expect(result.serverResults.isEmpty)
    #expect(await backendA.stopCalls.isEmpty)
    #expect(await backendA.startCalls.isEmpty)
    #expect(await backendA.verifyCalls.isEmpty)
    #expect(await backendA.reannounceCalls.isEmpty)
    #expect(await backendA.removeCalls.isEmpty)
    #expect(logStore.loadAll().isEmpty)
  }

  @Test("Mixed batch: same hash on two servers, H&R on only one, and disconnected host")
  func mixedBatchExactCallsAndHistory() async {
    let serverA = Self.makeProfile(name: "Alpha", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Beta", host: "10.0.0.2")
    let serverC = Self.makeProfile(name: "Gamma", host: "10.0.0.3")

    // Same infohash: protected by H&R on A (tracker override), unprotected on B.
    let torrentA = Self.makeTorrent(
      id: Self.hashShared,
      name: "Shared.Release",
      secondsSeeding: 120,
      uploadRatio: 0.1,
      trackerHost: "hr.tracker.example"
    )
    let torrentB = Self.makeTorrent(
      id: Self.hashShared,
      name: "Shared.Release",
      secondsSeeding: 100_000,
      uploadRatio: 2.0,
      trackerHost: "free.tracker.example"
    )
    let torrentC = Self.makeTorrent(id: Self.hashTwo, name: "Offline.Release")

    let backendA = BatchMockBackend(profile: serverA, torrents: [torrentA])
    let backendB = BatchMockBackend(profile: serverB, torrents: [torrentB])
    let backendC = BatchMockBackend(profile: serverC, torrents: [torrentC])

    let policy = HitAndRunPolicy(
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

    let targets = [
      Self.makeTarget(profile: serverA, torrent: torrentA),
      Self.makeTarget(profile: serverB, torrent: torrentB),
      Self.makeTarget(profile: serverC, torrent: torrentC, availability: .disconnected),
    ]
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: targets,
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live),
        serverC.id: FleetBatchServerPreviewContext(
          profile: serverC, connectionGeneration: 1, availability: .disconnected),
      ],
      hitAndRunPolicy: policy
    )

    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(hitAndRunPolicy: policy),
      dependencies: FleetBatchDependencies(
        resolveServer: { id in
          if id == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          if id == serverB.id {
            return FleetBatchResolvedServer(
              profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
          }
          if id == serverC.id {
            return FleetBatchResolvedServer(
              profile: serverC,
              connectionGeneration: 1,
              isAvailable: false,
              unavailableReason: .serverDisconnected,
              backend: nil
            )
          }
          return nil
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    // Exact daemon calls: ONLY Server B gets stopTorrents. Zero remove calls anywhere.
    #expect(await backendA.stopCalls.isEmpty)
    #expect(await backendB.stopCalls == [[Self.hashShared]])
    #expect(await backendC.stopCalls.isEmpty)
    #expect(await backendA.removeCalls.isEmpty)
    #expect(await backendB.removeCalls.isEmpty)
    #expect(await backendC.removeCalls.isEmpty)

    // Exact #338 history records sharing the same parentBatchID.
    let records = logStore.loadAll()
    #expect(records.count == 3)
    #expect(Set(records.compactMap(\.parentBatchID)) == [result.parentBatchID])

    let recordA = records.first { $0.serverID == serverA.id }
    let recordB = records.first { $0.serverID == serverB.id }
    let recordC = records.first { $0.serverID == serverC.id }
    #expect(recordA?.items.first?.status == .skipped)
    #expect(recordA?.items.first?.failureCategory == .hitAndRunProtected)
    #expect(recordB?.items.first?.status == .confirmed)
    #expect(recordC?.items.first?.status == .failed)
    #expect(recordC?.items.first?.failureCategory == .serverUnavailable)
  }

  @Test("Resume blocks when PT Safe Mode cannot be verified and allows after enforcement succeeds")
  func resumeChecksPTSafeMode() async {
    let serverUnsafe = Self.makeProfile(name: "Unsafe", host: "10.0.0.10")
    let serverFixable = Self.makeProfile(name: "Fixable", host: "10.0.0.11")
    let paused = Self.makeTorrent(id: Self.hashShared, status: .stopped)

    let unsafeBackend = BatchMockBackend(
      profile: serverUnsafe,
      torrents: [paused],
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    let fixableBackend = BatchMockBackend(
      profile: serverFixable,
      torrents: [paused],
      sessionConfig: SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false),
      enforceSucceeds: true,
      enforceMakesSafe: true
    )

    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: [
        Self.makeTarget(profile: serverUnsafe, torrent: paused),
        Self.makeTarget(profile: serverFixable, torrent: paused),
      ],
      servers: [
        serverUnsafe.id: FleetBatchServerPreviewContext(
          profile: serverUnsafe, connectionGeneration: 1, availability: .live),
        serverFixable.id: FleetBatchServerPreviewContext(
          profile: serverFixable, connectionGeneration: 1, availability: .live),
      ],
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true
    )

    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(ptSafeModeEnabled: true, enforcePTSafeModeIfUnsafe: true),
      dependencies: FleetBatchDependencies(
        resolveServer: { id in
          if id == serverUnsafe.id {
            return FleetBatchResolvedServer(
              profile: serverUnsafe, connectionGeneration: 1, isAvailable: true,
              backend: unsafeBackend)
          }
          if id == serverFixable.id {
            return FleetBatchResolvedServer(
              profile: serverFixable, connectionGeneration: 1, isAvailable: true,
              backend: fixableBackend)
          }
          return nil
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await unsafeBackend.enforceCalls == 1)
    #expect(await unsafeBackend.startCalls.isEmpty)
    #expect(await fixableBackend.enforceCalls == 1)
    #expect(await fixableBackend.startCalls == [[Self.hashShared]])
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.failed == 1)

    let unsafeRecord = logStore.loadAll().first { $0.serverID == serverUnsafe.id }
    #expect(unsafeRecord?.items.first?.failureCategory == .ptSafeBlocked)
  }

  @Test("Reannounce checks cooldowns and retains reservation on uncertain timeout")
  func reannounceCooldownAndUncertainReservation() async {
    let server = Self.makeProfile(name: "TrackerBox", host: "10.0.0.20")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1")
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2")
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2])
    await backend.setReannounceHandler { ids in
      if ids.contains(Self.hashTwo) {
        throw URLError(.timedOut)
      }
    }

    let limiter = ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 10)
    let logStore = InMemoryBatchOperationLogStore()
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

    let preview = FleetBatchExecutor.buildPreview(
      action: .reannounce,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let firstResult = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: limiter,
        nowProvider: { baseTime }
      )
    )
    #expect(firstResult.totalCounts.confirmed == 1)
    #expect(firstResult.totalCounts.unknown == 1)
    #expect(await backend.reannounceCalls == [[Self.hashShared], [Self.hashTwo]])

    // Immediate retry must skip BOTH: T1 (committed cooldown) & T2 (in-flight reservation).
    let secondResult = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: limiter,
        nowProvider: { baseTime.addingTimeInterval(5) }
      )
    )
    #expect(secondResult.totalCounts.skipped == 2)
    #expect(await backend.reannounceCalls.count == 2)
  }

  @Test("Mid-request cancellation skips unsent chunks and servers without rolling back completed")
  func midRequestCancellationAndConcurrencyCap() async throws {
    let serverA = Self.makeProfile(name: "A-Done", host: "10.0.0.31")
    let serverB = Self.makeProfile(name: "B-InFlight", host: "10.0.0.32")
    let serverC = Self.makeProfile(name: "C-Queued", host: "10.0.0.33")

    let tA = Self.makeTorrent(id: Self.hashShared, name: "A1")
    let tB1 = Self.makeTorrent(id: Self.hashShared, name: "B1")
    let tB2 = Self.makeTorrent(id: Self.hashTwo, name: "B2")
    let tC = Self.makeTorrent(id: Self.hashThree, name: "C1")

    let backendA = BatchMockBackend(profile: serverA, torrents: [tA])
    let backendB = BatchMockBackend(profile: serverB, torrents: [tB1, tB2])
    let backendC = BatchMockBackend(profile: serverC, torrents: [tC])

    let enteredB = AsyncStream<Void>.makeStream()
    let releaseB = AsyncStream<Void>.makeStream()
    await backendB.setVerifyHandler { _ in
      enteredB.continuation.yield()
      for await _ in releaseB.stream { break }
      try Task.checkCancellation()
    }

    let preview = FleetBatchExecutor.buildPreview(
      action: .verify,
      targets: [
        Self.makeTarget(profile: serverA, torrent: tA),
        Self.makeTarget(profile: serverB, torrent: tB1),
        Self.makeTarget(profile: serverB, torrent: tB2),
        Self.makeTarget(profile: serverC, torrent: tC),
      ],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live),
        serverC.id: FleetBatchServerPreviewContext(
          profile: serverC, connectionGeneration: 1, availability: .live),
      ]
    )

    let logStore = InMemoryBatchOperationLogStore()
    let tracker = BatchConcurrencyTracker()

    let task = Task {
      // Wake the test even if execution finishes without dispatching to B.
      defer { enteredB.continuation.finish() }
      return await FleetBatchExecutor.execute(
        preview: preview,
        config: FleetBatchExecutionConfig(maxConcurrentServers: 1, maxChunkSizePerRequest: 1),
        dependencies: FleetBatchDependencies(
          resolveServer: { id in
            if id == serverA.id {
              return FleetBatchResolvedServer(
                profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
            }
            if id == serverB.id {
              return FleetBatchResolvedServer(
                profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
            }
            if id == serverC.id {
              return FleetBatchResolvedServer(
                profile: serverC, connectionGeneration: 1, isAvailable: true, backend: backendC)
            }
            return nil
          },
          logStore: logStore,
          rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
          beforeChunkDispatch: { _, _ in
            await tracker.enter()
            await tracker.exit()
          }
        )
      )
    }

    var requests = enteredB.stream.makeAsyncIterator()
    let didEnterB = await requests.next() != nil
    task.cancel()
    releaseB.continuation.finish()
    try #require(didEnterB, "Expected an in-flight verify request on server B")
    let result = await task.value

    // Peak concurrent mutations on B is strictly 1; C never received a call.
    #expect(await backendB.peakInFlightMutations == 1)
    #expect(await backendA.verifyCalls == [[Self.hashShared]])
    #expect(await backendB.verifyCalls == [[Self.hashShared]])
    #expect(await backendC.verifyCalls.isEmpty)
    #expect(await backendA.removeCalls.isEmpty)
    #expect(await backendB.removeCalls.isEmpty)
    #expect(await backendC.removeCalls.isEmpty)

    let resultA = result.serverResults.first { $0.serverID == serverA.id }
    let resultB = result.serverResults.first { $0.serverID == serverB.id }
    let resultC = result.serverResults.first { $0.serverID == serverC.id }
    #expect(resultA?.counts.confirmed == 1)
    #expect(resultB?.counts.unknown == 1)
    #expect(resultB?.counts.skipped == 1)
    #expect(resultC?.counts.skipped == 1)
    #expect(result.wasCancelled)
  }

  @Test("Retry reconciles unknowns first and previews only confirmed failures")
  func retryReconcilesUnknownsFirst() async {
    let serverA = Self.makeProfile(name: "A", host: "10.0.0.41")
    let serverB = Self.makeProfile(name: "B", host: "10.0.0.42")

    let torrentA1 = Self.makeTorrent(id: Self.hashShared, name: "A1", status: .seed)
    let torrentA2 = Self.makeTorrent(id: Self.hashTwo, name: "A2", status: .seed)
    let torrentB1 = Self.makeTorrent(id: Self.hashThree, name: "B1", status: .stopped)

    let backendA = BatchMockBackend(profile: serverA, torrents: [torrentA1, torrentA2])
    let backendB = BatchMockBackend(profile: serverB, torrents: [torrentB1])

    let recordA = BatchOperationRecord(
      serverID: serverA.id,
      serverEngine: serverA.engine,
      serverConnectionToken: serverA.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(torrentID: Self.hashShared, status: .confirmed),
        BatchOperationItem(
          torrentID: Self.hashTwo, status: .failed, failureCategory: .rpcRejected),
      ]
    )
    let recordB = BatchOperationRecord(
      serverID: serverB.id,
      serverEngine: serverB.engine,
      serverConnectionToken: serverB.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(torrentID: Self.hashThree, status: .unknown, failureCategory: .timeout)
      ]
    )
    let logStore = InMemoryBatchOperationLogStore(records: [recordA, recordB])

    // While server B is unreachable, retry must be blocked until unknowns reconcile.
    let blocked = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [recordA, recordB],
      dependencies: FleetBatchDependencies(
        resolveServer: { id in
          if id == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: false, backend: nil)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      ),
      config: FleetBatchExecutionConfig()
    )
    #expect(blocked == .blockedReconciliationRequired(unknownRecordIDs: [recordB.id]))

    // Once server B comes back with B1 confirmed paused, retry previews ONLY A2 (confirmed fail).
    let ready = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [recordA, recordB],
      dependencies: FleetBatchDependencies(
        resolveServer: { id in
          if id == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      ),
      config: FleetBatchExecutionConfig()
    )

    guard case .ready(let retryPreview) = ready else {
      Issue.record("Expected ready retry preview, got \(ready)")
      return
    }
    #expect(retryPreview.isRetryPreview)
    #expect(retryPreview.totalSelectedCount == 1)
    #expect(retryPreview.totalEligibleCount == 1)
    #expect(retryPreview.serverGroups.first?.serverID == serverA.id)
    #expect(retryPreview.serverGroups.first?.items.first?.target.torrentID == Self.hashTwo)

    // Verify B1 was reconciled to confirmed in the store.
    let persistedB = logStore.loadAll().first { $0.id == recordB.id }
    #expect(persistedB?.items.first?.status == .confirmed)
  }

  @Test("Stale connection generation and reassigned fallback numeric ID are excluded")
  func staleGenerationAndFallbackIDExcluded() async {
    let server = Self.makeProfile(name: "Legacy", host: "10.0.0.50")
    let fallbackID = TorrentID.fallback(transmissionID: 42)
    let liveTorrent = Self.makeTorrent(id: fallbackID, name: "New.Different.Task")
    let backend = BatchMockBackend(profile: server, torrents: [liveTorrent])

    let staleGenTarget = FleetBatchTarget(
      rowID: FleetRowID(serverID: server.id, connectionGeneration: 1, torrentID: Self.hashShared),
      serverID: server.id,
      connectionToken: server.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashShared,
      displayName: "Stale",
      observedAvailability: .live
    )
    let fallbackTarget = FleetBatchTarget(
      rowID: FleetRowID(serverID: server.id, connectionGeneration: 2, torrentID: fallbackID),
      serverID: server.id,
      connectionToken: server.fleetConnectionToken,
      connectionGeneration: 2,
      torrentID: fallbackID,
      fallbackExpectedName: "Original.Task",
      displayName: "Original.Task",
      observedAvailability: .live
    )

    // Execute stale generation target against bumped generation 2 -> excluded.
    let stalePreview = FleetBatchExecutor.buildPreview(
      action: .verify,
      targets: [staleGenTarget],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )
    let logStore = InMemoryBatchOperationLogStore()
    let staleResult = await FleetBatchExecutor.execute(
      preview: stalePreview,
      config: FleetBatchExecutionConfig(),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 2, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(staleResult.totalCounts.skipped == 1)
    #expect(staleResult.serverResults.first?.outcomes.first?.failureCategory == .staleTarget)

    // Execute reassigned fallback numeric ID -> excluded.
    let fallbackPreview = FleetBatchExecutor.buildPreview(
      action: .verify,
      targets: [fallbackTarget],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 2, availability: .live)
      ]
    )
    let fallbackResult = await FleetBatchExecutor.execute(
      preview: fallbackPreview,
      config: FleetBatchExecutionConfig(),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 2, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(fallbackResult.totalCounts.skipped == 1)
    #expect(fallbackResult.serverResults.first?.outcomes.first?.failureCategory == .staleTarget)
    #expect(await backend.verifyCalls.isEmpty)
  }

  @Test("Reconciler and retry preview refuse non-canonical fallback numeric Transmission IDs")
  func fallbackIDsRefusedByReconcilerAndRetry() async {
    let server = Self.makeProfile(name: "Legacy", host: "10.0.0.51")
    let fallbackID = TorrentID.fallback(transmissionID: 42)
    let reassigned = Self.makeTorrent(id: fallbackID, name: "Unrelated.Task", status: .stopped)
    let backend = BatchMockBackend(profile: server, torrents: [reassigned])

    let uncertainRecord = BatchOperationRecord(
      serverID: server.id,
      serverEngine: server.engine,
      serverConnectionToken: server.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(torrentID: fallbackID, status: .unknown, failureCategory: .timeout)
      ]
    )
    for kind in [BatchOperationKind.pause, .resume, .verify] {
      let rec = BatchOperationRecord(
        serverID: server.id,
        serverEngine: server.engine,
        serverConnectionToken: server.fleetConnectionToken,
        kind: kind,
        items: [
          BatchOperationItem(torrentID: fallbackID, status: .unknown, failureCategory: .timeout)
        ]
      )
      let report = BatchOperationReconciler.reconcile(
        record: rec,
        liveProfile: server,
        liveTorrentsByID: [fallbackID: reassigned]
      )
      #expect(report.itemResults.first?.outcome == .requiresManualVerification)
      #expect(report.updatedRecord.items.first?.status == .unknown)
    }

    let failedFallbackRecord = BatchOperationRecord(
      serverID: server.id,
      serverEngine: server.engine,
      serverConnectionToken: server.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(torrentID: fallbackID, status: .failed, failureCategory: .rpcRejected)
      ]
    )
    let logStore = InMemoryBatchOperationLogStore(records: [uncertainRecord, failedFallbackRecord])
    let retryOutcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [failedFallbackRecord],
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      ),
      config: FleetBatchExecutionConfig()
    )
    #expect(retryOutcome == .nothingToRetry)
  }

  @Test("Unreadable tracker profiles fail closed on pause when tracker overrides exist")
  func unreadableTrackerProfilesFailClosedOnPause() async {
    let server = Self.makeProfile(name: "Box", host: "10.0.0.52")
    let torrent = Self.makeTorrent(
      id: Self.hashShared,
      name: "Unverified.Tracker",
      secondsSeeding: 100,
      uploadRatio: 0.1,
      trackerHost: "other.tracker.example"
    )
    let backend = BatchMockBackend(profile: server, torrents: [torrent])
    let policy = HitAndRunPolicy(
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

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [Self.makeTarget(profile: server, torrent: torrent)],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy,
      trackerProfilesUnreadable: true,
      hasActiveTrackerOverrides: true
    )
    #expect(preview.totalEligibleCount == 0)
    #expect(preview.totalSkippedCount == 1)
    #expect(preview.serverGroups.first?.items.first?.skipReason == .hitAndRunUnverified)

    // Even if executed directly with an eligible preview, execution must still fail closed.
    let forcedPreview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [Self.makeTarget(profile: server, torrent: torrent)],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy,
      trackerProfilesUnreadable: false
    )
    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: forcedPreview,
      config: FleetBatchExecutionConfig(
        hitAndRunPolicy: policy,
        trackerProfilesUnreadable: true
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(await backend.stopCalls.isEmpty)
    #expect(result.totalCounts.skipped == 1)
    #expect(result.serverResults.first?.outcomes.first?.failureCategory == .unverifiedTarget)
  }

  @Test("Reannounce caps chunk size to rateLimiter.maxBatchSize so excess items still send")
  func reannounceCapsChunkSizeToRateLimiterMaxBatchSize() async {
    let server = Self.makeProfile(name: "RateBox", host: "10.0.0.53")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1")
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2")
    let t3 = Self.makeTorrent(id: Self.hashThree, name: "T3")
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2, t3])
    let limiter = ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 2)
    let logStore = InMemoryBatchOperationLogStore()

    let preview = FleetBatchExecutor.buildPreview(
      action: .reannounce,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
        Self.makeTarget(profile: server, torrent: t3),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 50),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: limiter
      )
    )
    #expect(result.totalCounts.confirmed == 3)
    #expect(result.totalCounts.skipped == 0)
    #expect(
      await backend.reannounceCalls == [
        [Self.hashShared, Self.hashTwo],
        [Self.hashThree],
      ]
    )
  }

  @Test("reconcileAndPrepareRetry preserves live state and cooldowns across same-server records")
  func retryMergesMultipleRecordsForSameServer() async {
    let server = Self.makeProfile(name: "SharedServer", host: "10.0.0.54")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "First.Release", status: .seed)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "Second.Release", status: .seed)
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2])
    let fetchCount = BatchConcurrencyTracker()
    await backend.setGetTorrentsHandler { ids in
      await fetchCount.enter()
      let set = Set(ids ?? [])
      return [t1, t2].filter { set.contains($0.id) }
    }

    let rec1 = BatchOperationRecord(
      serverID: server.id,
      serverEngine: server.engine,
      serverConnectionToken: server.fleetConnectionToken,
      kind: .reannounce,
      items: [
        BatchOperationItem(
          torrentID: Self.hashShared, status: .failed, failureCategory: .rpcRejected)
      ]
    )
    let rec2 = BatchOperationRecord(
      serverID: server.id,
      serverEngine: server.engine,
      serverConnectionToken: server.fleetConnectionToken,
      kind: .reannounce,
      items: [
        BatchOperationItem(torrentID: Self.hashTwo, status: .failed, failureCategory: .rpcRejected)
      ]
    )

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let limiter = ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 10)
    let reservation = try? await limiter.reserveBatch(
      profileID: server.id,
      torrentIDs: [Self.hashShared],
      now: now
    )
    if let reservation {
      await limiter.commitReservation(reservation, now: now)
    }

    let logStore = InMemoryBatchOperationLogStore(records: [rec1, rec2])
    let retryOutcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [rec1, rec2],
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: limiter,
        nowProvider: { now.addingTimeInterval(5) }
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(await fetchCount.current == 1)
    guard case .ready(let preview) = retryOutcome else {
      Issue.record("Expected ready retry preview, got \(retryOutcome)")
      return
    }
    let items = preview.serverGroups.first?.items ?? []
    #expect(items.count == 2)
    let firstItem = items.first { $0.target.torrentID == Self.hashShared }
    let secondItem = items.first { $0.target.torrentID == Self.hashTwo }
    #expect(firstItem?.target.displayName == "First.Release")
    #expect(secondItem?.target.displayName == "Second.Release")
    #expect(firstItem?.target.observedStatus == .seed)
    #expect(secondItem?.target.observedStatus == .seed)
    if case .reannounceCooldown(let seconds) = firstItem?.skipReason {
      #expect(seconds > 0)
    } else {
      Issue.record("Expected cooldown skip on First.Release")
    }
    #expect(secondItem?.isEligible == true)
  }

  @Test("qBittorrent pause loads full tracker lists and fails closed when tracker fetch fails")
  func qbittorrentPauseChecksLinkedTrackers() async {
    let profile = Self.makeProfile(
      name: "qBitBox",
      host: "10.0.0.55",
      port: 8080,
      engine: .qbittorrent
    )
    let overrideID = UUID()
    let linkedProfile = TrackerProfile(
      displayName: "LinkedHR",
      hostRules: [TrackerHostRule(host: "secondary.hr.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: overrideID
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 0, targetRatio: nil, conditionMode: .either),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          id: overrideID,
          trackerHost: "override-alias.example",
          rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
        )
      ]
    )

    actor QBitBatchTransport: RPCTransport {
      var failTrackers = false
      var failTrackersAfter = 0
      private(set) var trackerFetches = 0
      private(set) var stopCalls = 0
      private(set) var removeCalls = 0

      func setFailTrackers(_ fail: Bool, after: Int = 0) {
        failTrackers = fail
        failTrackersAfter = after
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let path = url.path
        var bodyData = Data()
        var statusCode = 200
        var headers: [String: String] = ["Content-Type": "application/json"]

        if path.hasSuffix("/auth/login") {
          bodyData = Data("Ok.".utf8)
          headers["Set-Cookie"] = "SID=mock-qbit-sid; Path=/; HttpOnly"
        } else if path.hasSuffix("/app/webapiVersion") {
          bodyData = Data("2.11.4".utf8)
        } else if path.hasSuffix("/torrents/info") {
          let rows: [[String: Any]] = [
            [
              "hash": Issue339FleetBatchActionTests.hashShared.rawValue,
              "name": "QBitRelease",
              "size": 1024,
              "total_size": 1024,
              "amount_left": 0,
              "progress": 1.0,
              "dlspeed": 0,
              "upspeed": 0,
              "ratio": 0.1,
              "uploaded": 100,
              "downloaded": 1024,
              "eta": 8_640_000,
              "state": "uploading",
              "save_path": "/downloads",
              "added_on": 1_700_000_000,
              "seeding_time": 100,
              "tracker": "https://free.example/announce",
              "trackers_count": 2,
              "private": true,
            ]
          ]
          bodyData = try JSONSerialization.data(withJSONObject: rows)
        } else if path.hasSuffix("/torrents/properties") {
          let props: [String: Any] = [
            "save_path": "/downloads",
            "creation_date": 1_700_000_000,
            "comment": "",
            "total_wasted": 0,
            "total_uploaded": 100,
            "total_uploaded_session": 0,
            "total_downloaded": 1024,
            "total_downloaded_session": 0,
            "up_limit": 0,
            "dl_limit": 0,
            "time_elapsed": 100,
            "seeding_time": 100,
            "nb_connections": 0,
            "nb_connections_limit": 100,
            "share_ratio": 0.1,
            "addition_date": 1_700_000_000,
            "completion_date": 1_700_000_000,
            "created_by": "",
            "dl_speed_avg": 0,
            "dl_speed": 0,
            "eta": 8_640_000,
            "last_seen": 0,
            "peers": 0,
            "peers_total": 0,
            "pieces_have": 1,
            "pieces_num": 1,
            "reannounce": 0,
            "seeds": 1,
            "seeds_total": 1,
            "total_size": 1024,
            "up_speed_avg": 0,
            "up_speed": 0,
            "is_private": true,
          ]
          bodyData = try JSONSerialization.data(withJSONObject: props)
        } else if path.hasSuffix("/torrents/trackers") {
          trackerFetches += 1
          if failTrackers && trackerFetches > failTrackersAfter {
            statusCode = 500
          } else {
            let trackers: [[String: Any]] = [
              ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5],
              [
                "url": "https://secondary.hr.example/announce",
                "status": 2,
                "tier": 1,
                "num_seeds": 2,
              ],
            ]
            bodyData = try JSONSerialization.data(withJSONObject: trackers)
          }
        } else if path.hasSuffix("/torrents/stop") || path.hasSuffix("/torrents/pause") {
          stopCalls += 1
        } else if path.hasSuffix("/torrents/delete") {
          removeCalls += 1
        }

        guard
          let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
          )
        else {
          throw URLError(.badServerResponse)
        }
        return (bodyData, response)
      }
    }

    let transport = QBitBatchTransport()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let target = FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: 1, torrentID: Self.hashShared),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashShared,
      displayName: "QBitRelease",
      observedStatus: .seed,
      observedHitAndRunState: .notApplicable,
      observedAvailability: .live
    )
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [target],
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy
    )
    let logStore = InMemoryBatchOperationLogStore()
    let config = FleetBatchExecutionConfig(
      hitAndRunPolicy: policy,
      trackerProfiles: [linkedProfile]
    )
    let deps = FleetBatchDependencies(
      resolveServer: { _ in
        FleetBatchResolvedServer(
          profile: profile, connectionGeneration: 1, isAvailable: true, backend: backend)
      },
      logStore: logStore,
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )

    // Case 1: full tracker list reveals linked H&R tracker -> skipped as hitAndRunProtected.
    let protectedResult = await FleetBatchExecutor.execute(
      preview: preview, config: config, dependencies: deps
    )
    let baselineFetches = await transport.trackerFetches
    #expect(baselineFetches >= 1)
    #expect(await transport.stopCalls == 0)
    #expect(await transport.removeCalls == 0)
    #expect(
      protectedResult.serverResults.first?.outcomes.first?.failureCategory
        == BatchFailureCategory.hitAndRunProtected
    )

    // Case 2: complete tracker verification fetch fails -> fails closed as unverifiedTarget.
    await transport.setFailTrackers(true, after: baselineFetches)
    let failedResult = await FleetBatchExecutor.execute(
      preview: preview, config: config, dependencies: deps
    )
    #expect(await transport.stopCalls == 0)
    #expect(
      failedResult.serverResults.first?.outcomes.first?.failureCategory
        == BatchFailureCategory.unverifiedTarget
    )
  }

  @Test("Pause revalidates H&R protection for later chunks when a torrent finishes mid-batch")
  func pauseRevalidatesLaterChunkHitAndRun() async {
    let server = Self.makeProfile(name: "Seedbox", host: "10.0.0.60")
    let t1 = Self.makeTorrent(
      id: Self.hashShared,
      name: "Already.Safe",
      status: .seed,
      isPrivate: true,
      secondsSeeding: 100_000,
      uploadRatio: 2.0
    )
    let t2Incomplete = Torrent(
      id: Self.hashTwo,
      name: "Finishing.Soon",
      status: .download,
      percentDone: 0.9,
      totalSize: 1_024,
      leftUntilDone: 102,
      rateDownload: 50,
      rateUpload: 0,
      uploadRatio: 0.1,
      uploadedEver: 100,
      downloadedEver: 922,
      eta: 2,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: t1.trackerStats,
      isPrivate: true,
      secondsSeeding: 0
    )
    let t2CompletedProtected = Self.makeTorrent(
      id: Self.hashTwo,
      name: "Finishing.Soon",
      status: .seed,
      isPrivate: true,
      secondsSeeding: 60,
      uploadRatio: 0.1
    )

    let backend = BatchMockBackend(profile: server, torrents: [t1, t2Incomplete])
    await backend.setStopHandler { ids in
      if ids == [Self.hashShared] {
        await backend.setTorrents([t1, t2CompletedProtected])
      }
    }

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either),
      privateTorrentsOnly: true
    )
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2Incomplete),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy
    )

    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1, hitAndRunPolicy: policy),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared]])
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.skipped == 1)
    let outcomes = result.serverResults.first?.outcomes ?? []
    let outcome2 = outcomes.first { $0.torrentID == Self.hashTwo }
    #expect(outcome2?.status == .skipped)
    #expect(outcome2?.failureCategory == .hitAndRunProtected)

    let persisted = logStore.loadAll().first
    let persistedT2 = persisted?.items.first { $0.torrentID == Self.hashTwo }
    #expect(persistedT2?.status == .skipped)
    #expect(persistedT2?.failureCategory == .hitAndRunProtected)
  }

  @Test("Pause skips a chunk that became paused mid-batch and continues to later chunks")
  func pauseSkipsChangedMiddleChunkAndContinues() async {
    let server = Self.makeProfile(name: "Seedbox2", host: "10.0.0.61")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .seed, isPrivate: false)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .seed, isPrivate: false)
    let t2Paused = Self.makeTorrent(
      id: Self.hashTwo, name: "T2", status: .stopped, isPrivate: false
    )
    let t3 = Self.makeTorrent(id: Self.hashThree, name: "T3", status: .seed, isPrivate: false)

    let backend = BatchMockBackend(profile: server, torrents: [t1, t2, t3])
    await backend.setStopHandler { ids in
      if ids == [Self.hashShared] {
        await backend.setTorrents([t1, t2Paused, t3])
      }
    }

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
        Self.makeTarget(profile: server, torrent: t3),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared], [Self.hashThree]])
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.skipped == 1)
    let outcome2 = result.serverResults.first?.outcomes.first { $0.torrentID == Self.hashTwo }
    #expect(outcome2?.skipReason == .alreadyInDesiredState)
    #expect(outcome2?.failureCategory == .noChange)
  }

  @Test("Resume re-verifies PT Safe Mode before later chunks when DHT changes mid-batch")
  func resumeReverifiesPTSafeModeForLaterChunks() async {
    let server = Self.makeProfile(name: "ResumeBox", host: "10.0.0.62")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .stopped)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .stopped)
    let t3 = Self.makeTorrent(id: Self.hashThree, name: "T3", status: .stopped)

    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
        Self.makeTarget(profile: server, torrent: t3),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ],
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true
    )

    // Case 1: enforcePTSafeMode succeeds -> re-enforces before chunk 2 and starts all 3.
    let fixableBackend = BatchMockBackend(
      profile: server,
      torrents: [t1, t2, t3],
      enforceSucceeds: true,
      enforceMakesSafe: true
    )
    await fixableBackend.setStartHandler { ids in
      if ids == [Self.hashShared] {
        await fixableBackend.setSessionConfig(
          SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
        )
      }
    }
    let fixableResult = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: fixableBackend)
        },
        logStore: InMemoryBatchOperationLogStore(),
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(await fixableBackend.enforceCalls == 1)
    #expect(await fixableBackend.getSessionCalls >= 4)
    #expect(
      await fixableBackend.startCalls == [
        [Self.hashShared], [Self.hashTwo], [Self.hashThree],
      ]
    )
    #expect(fixableResult.totalCounts.confirmed == 3)

    // Case 2: enforcePTSafeMode fails -> blocks chunk 2 and remaining chunk 3.
    let unfixableBackend = BatchMockBackend(
      profile: server,
      torrents: [t1, t2, t3],
      enforceSucceeds: false,
      enforceMakesSafe: false
    )
    await unfixableBackend.setStartHandler { ids in
      if ids == [Self.hashShared] {
        await unfixableBackend.setSessionConfig(
          SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
        )
      }
    }
    let unfixableStore = InMemoryBatchOperationLogStore()
    let unfixableResult = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: unfixableBackend)
        },
        logStore: unfixableStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(await unfixableBackend.enforceCalls == 1)
    #expect(await unfixableBackend.startCalls == [[Self.hashShared]])
    #expect(unfixableResult.totalCounts.confirmed == 1)
    #expect(unfixableResult.totalCounts.failed == 2)
    let unfixableOutcomes = unfixableResult.serverResults.first?.outcomes ?? []
    #expect(
      unfixableOutcomes.first { $0.torrentID == Self.hashTwo }?.failureCategory == .ptSafeBlocked
    )
    #expect(
      unfixableOutcomes.first { $0.torrentID == Self.hashThree }?.failureCategory == .ptSafeBlocked
    )
    let unfixableRecord = unfixableStore.loadAll().first
    #expect(
      unfixableRecord?.items.first { $0.torrentID == Self.hashTwo }?.failureCategory
        == .ptSafeBlocked
    )

    // Case 3: enforcePTSafeModeIfUnsafe == false -> does not enforce, blocks chunk 2 & 3.
    let observeOnlyBackend = BatchMockBackend(
      profile: server,
      torrents: [t1, t2, t3],
      enforceSucceeds: true,
      enforceMakesSafe: true
    )
    await observeOnlyBackend.setStartHandler { ids in
      if ids == [Self.hashShared] {
        await observeOnlyBackend.setSessionConfig(
          SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
        )
      }
    }
    let observeOnlyResult = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: false
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true,
            backend: observeOnlyBackend)
        },
        logStore: InMemoryBatchOperationLogStore(),
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )
    #expect(await observeOnlyBackend.enforceCalls == 0)
    #expect(await observeOnlyBackend.startCalls == [[Self.hashShared]])
    #expect(observeOnlyResult.totalCounts.confirmed == 1)
    #expect(observeOnlyResult.totalCounts.failed == 2)
  }

  @Test("Resume blocks later chunk if server rotates during PT Safe Mode re-verification")
  func resumeStopsIfServerRotatesDuringChunkSafetyCheck() async {
    actor GenerationState {
      var current: UInt64 = 1
      func bump() { current = 2 }
      func read() -> UInt64 { current }
    }

    let server = Self.makeProfile(name: "RotatingResume", host: "10.0.0.63")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .stopped)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .stopped)
    let genState = GenerationState()
    let backend = BatchMockBackend(
      profile: server,
      torrents: [t1, t2],
      enforceSucceeds: true,
      enforceMakesSafe: true
    )
    await backend.setStartHandler { ids in
      if ids == [Self.hashShared] {
        await backend.setSessionConfig(
          SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
        )
      }
    }
    let resolveCount = BatchConcurrencyTracker()
    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ],
      ptSafeModeEnabled: true,
      enforcePTSafeModeIfUnsafe: true
    )
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          await resolveCount.enter()
          let callNumber = await resolveCount.current
          // Call 1: initial resolve; call 2: chunk 0 resolve; call 3: chunk 1 resolve;
          // call 4: authorizeEnforcement inside chunk 1 PT Safe Mode check -> bump generation.
          if callNumber == 4 {
            await genState.bump()
          }
          return FleetBatchResolvedServer(
            profile: server,
            connectionGeneration: await genState.read(),
            isAvailable: true,
            backend: backend
          )
        },
        logStore: InMemoryBatchOperationLogStore(),
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.enforceCalls == 0)
    #expect(await backend.startCalls == [[Self.hashShared]])
    let outcome2 = result.serverResults.first?.outcomes.first { $0.torrentID == Self.hashTwo }
    #expect(outcome2?.status == .skipped)
    #expect(outcome2?.skipReason == .serverConnectionChanged)
  }

  @Test("qBittorrent pause refreshes linked trackers for later chunks and fails closed")
  func qbittorrentPauseRevalidatesLaterChunkTrackers() async {
    let profile = Self.makeProfile(
      name: "qBitLaterChunk",
      host: "10.0.0.64",
      port: 8080,
      engine: .qbittorrent
    )
    let overrideID = UUID()
    let linkedProfile = TrackerProfile(
      displayName: "LinkedHR",
      hostRules: [TrackerHostRule(host: "secondary.hr.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: overrideID
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 0, targetRatio: nil, conditionMode: .either),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          id: overrideID,
          trackerHost: "override-alias.example",
          rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
        )
      ]
    )

    actor QBitLaterChunkTransport: RPCTransport {
      var secondCompleted = false
      var failSecondTrackerFetch = false
      private(set) var trackerFetchesForSecond = 0
      private(set) var trackerFetchesAfterSecondCompleted = 0
      private(set) var stoppedHashes: [String] = []

      func setFailSecondTrackerFetch(_ fail: Bool) {
        failSecondTrackerFetch = fail
      }

      func reset() {
        secondCompleted = false
        trackerFetchesForSecond = 0
        trackerFetchesAfterSecondCompleted = 0
        stoppedHashes = []
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let path = url.path
        var bodyData = Data()
        var statusCode = 200
        var headers: [String: String] = ["Content-Type": "application/json"]

        if path.hasSuffix("/auth/login") {
          bodyData = Data("Ok.".utf8)
          headers["Set-Cookie"] = "SID=mock-qbit-later; Path=/; HttpOnly"
        } else if path.hasSuffix("/app/webapiVersion") {
          bodyData = Data("2.11.4".utf8)
        } else if path.hasSuffix("/torrents/info") {
          let row1: [String: Any] = [
            "hash": Issue339FleetBatchActionTests.hashShared.rawValue,
            "name": "FirstRelease",
            "size": 1024,
            "total_size": 1024,
            "amount_left": 0,
            "progress": 1.0,
            "dlspeed": 0,
            "upspeed": 0,
            "ratio": 2.0,
            "uploaded": 2048,
            "downloaded": 1024,
            "eta": 8_640_000,
            "state": "uploading",
            "save_path": "/downloads",
            "added_on": 1_700_000_000,
            "seeding_time": 400_000,
            "tracker": "https://free.example/announce",
            "trackers_count": 1,
            "private": true,
          ]
          let row2: [String: Any] = [
            "hash": Issue339FleetBatchActionTests.hashTwo.rawValue,
            "name": "SecondRelease",
            "size": 1024,
            "total_size": 1024,
            "amount_left": secondCompleted ? 0 : 100,
            "progress": secondCompleted ? 1.0 : 0.9,
            "dlspeed": secondCompleted ? 0 : 50,
            "upspeed": 0,
            "ratio": 0.1,
            "uploaded": 100,
            "downloaded": secondCompleted ? 1024 : 924,
            "eta": secondCompleted ? 8_640_000 : 2,
            "state": secondCompleted ? "uploading" : "downloading",
            "save_path": "/downloads",
            "added_on": 1_700_000_000,
            "seeding_time": secondCompleted ? 60 : 0,
            "tracker": "https://free.example/announce",
            "trackers_count": 2,
            "private": true,
          ]
          let query = url.query ?? ""
          let allRows = [row1, row2]
          let filtered = allRows.filter { row in
            guard let hash = row["hash"] as? String else { return false }
            return !query.contains("hashes=") || query.contains(hash)
          }
          bodyData = try JSONSerialization.data(withJSONObject: filtered)
        } else if path.hasSuffix("/torrents/properties") {
          let isFirst = (url.query ?? "").contains(
            Issue339FleetBatchActionTests.hashShared.rawValue)
          let props: [String: Any] = [
            "save_path": "/downloads",
            "creation_date": 1_700_000_000,
            "comment": "",
            "total_wasted": 0,
            "total_uploaded": isFirst ? 2048 : 100,
            "total_uploaded_session": 0,
            "total_downloaded": 1024,
            "total_downloaded_session": 0,
            "up_limit": 0,
            "dl_limit": 0,
            "time_elapsed": isFirst ? 400_000 : 100,
            "seeding_time": isFirst ? 400_000 : (secondCompleted ? 60 : 0),
            "nb_connections": 0,
            "nb_connections_limit": 100,
            "share_ratio": isFirst ? 2.0 : 0.1,
            "addition_date": 1_700_000_000,
            "completion_date": 1_700_000_000,
            "created_by": "",
            "dl_speed_avg": 0,
            "dl_speed": 0,
            "eta": 8_640_000,
            "last_seen": 0,
            "peers": 0,
            "peers_total": 0,
            "pieces_have": 1,
            "pieces_num": 1,
            "reannounce": 0,
            "seeds": 1,
            "seeds_total": 1,
            "total_size": 1024,
            "up_speed_avg": 0,
            "up_speed": 0,
            "is_private": true,
          ]
          bodyData = try JSONSerialization.data(withJSONObject: props)
        } else if path.hasSuffix("/torrents/trackers") {
          let query = url.query ?? ""
          let isSecond = query.contains(Issue339FleetBatchActionTests.hashTwo.rawValue)
          if isSecond {
            trackerFetchesForSecond += 1
            if secondCompleted {
              trackerFetchesAfterSecondCompleted += 1
            }
            if failSecondTrackerFetch && trackerFetchesAfterSecondCompleted >= 1 {
              statusCode = 500
            } else {
              let trackers: [[String: Any]] = [
                ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5],
                [
                  "url": "https://secondary.hr.example/announce",
                  "status": 2,
                  "tier": 1,
                  "num_seeds": 2,
                ],
              ]
              bodyData = try JSONSerialization.data(withJSONObject: trackers)
            }
          } else {
            let trackers: [[String: Any]] = [
              ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5]
            ]
            bodyData = try JSONSerialization.data(withJSONObject: trackers)
          }
        } else if path.hasSuffix("/torrents/stop") || path.hasSuffix("/torrents/pause") {
          let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
          if bodyString.contains(Issue339FleetBatchActionTests.hashShared.rawValue) {
            stoppedHashes.append(Issue339FleetBatchActionTests.hashShared.rawValue)
            secondCompleted = true
          }
          if bodyString.contains(Issue339FleetBatchActionTests.hashTwo.rawValue) {
            stoppedHashes.append(Issue339FleetBatchActionTests.hashTwo.rawValue)
          }
        }

        guard
          let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
          )
        else {
          throw URLError(.badServerResponse)
        }
        return (bodyData, response)
      }
    }

    let transport = QBitLaterChunkTransport()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let target1 = FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: 1, torrentID: Self.hashShared),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashShared,
      displayName: "FirstRelease",
      observedStatus: .seed,
      observedHitAndRunState: .notApplicable,
      observedAvailability: .live
    )
    let target2 = FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: 1, torrentID: Self.hashTwo),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashTwo,
      displayName: "SecondRelease",
      observedStatus: .download,
      observedHitAndRunState: .notApplicable,
      observedAvailability: .live
    )
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [target1, target2],
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 1,
      hitAndRunPolicy: policy,
      trackerProfiles: [linkedProfile]
    )
    let deps = FleetBatchDependencies(
      resolveServer: { _ in
        FleetBatchResolvedServer(
          profile: profile, connectionGeneration: 1, isAvailable: true, backend: backend)
      },
      logStore: InMemoryBatchOperationLogStore(),
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )

    // Case 1: second completes during chunk 1 stop -> linked tracker re-fetched & blocked.
    let protectedResult = await FleetBatchExecutor.execute(
      preview: preview, config: config, dependencies: deps
    )
    #expect(await transport.trackerFetchesAfterSecondCompleted >= 1)
    #expect(await transport.stoppedHashes == [Self.hashShared.rawValue])
    let outcome2 = protectedResult.serverResults.first?.outcomes.first {
      $0.torrentID == Self.hashTwo
    }
    #expect(outcome2?.status == .skipped)
    #expect(outcome2?.failureCategory == .hitAndRunProtected)

    // Case 2: tracker fetch fails during chunk 2 -> fails closed as unverifiedTarget.
    await transport.reset()
    await transport.setFailSecondTrackerFetch(true)
    let failedResult = await FleetBatchExecutor.execute(
      preview: preview, config: config, dependencies: deps
    )
    #expect(await transport.stoppedHashes == [Self.hashShared.rawValue])
    let failedOutcome2 = failedResult.serverResults.first?.outcomes.first {
      $0.torrentID == Self.hashTwo
    }
    #expect(failedOutcome2?.status == .skipped)
    #expect(failedOutcome2?.failureCategory == .unverifiedTarget)
  }

  @Test("Decoding error during later chunk revalidation records failed instead of unknown")
  func decodingErrorDuringLaterChunkRecordsFailedNotUnknown() async {
    let server = Self.makeProfile(name: "DecodeErrBox", host: "10.0.0.65")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .seed, isPrivate: false)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .seed, isPrivate: false)
    let t3 = Self.makeTorrent(id: Self.hashThree, name: "T3", status: .seed, isPrivate: false)

    let backend = BatchMockBackend(profile: server, torrents: [t1, t2, t3])
    await backend.setGetTorrentsHandler { ids in
      let requested = Set(ids ?? [])
      if requested == [Self.hashTwo] {
        throw TransmissionRPCError.decodingError("corrupt chunk payload")
      }
      return [t1, t2, t3].filter { requested.contains($0.id) }
    }

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
        Self.makeTarget(profile: server, torrent: t3),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let logStore = InMemoryBatchOperationLogStore()
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared]])
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.failed == 2)
    #expect(result.totalCounts.unknown == 0)

    let outcomes = result.serverResults.first?.outcomes ?? []
    let outcome2 = outcomes.first { $0.torrentID == Self.hashTwo }
    let outcome3 = outcomes.first { $0.torrentID == Self.hashThree }
    #expect(outcome2?.status == .failed)
    #expect(outcome2?.skipReason == .rpcError(category: .unknown))
    #expect(outcome3?.status == .failed)
    #expect(outcome3?.skipReason == .rpcError(category: .unknown))

    let record = logStore.loadAll().first
    #expect(record?.needsReconciliation == false)
    #expect(record?.items.first { $0.torrentID == Self.hashTwo }?.status == .failed)
    #expect(record?.items.first { $0.torrentID == Self.hashThree }?.status == .failed)
  }

  @Test("qBittorrent direct trackerOverrides fail closed on truncated chunk 2 tracker list")
  func qbittorrentDirectTrackerOverrideRejectsTruncatedChunk2Trackers() async {
    let profile = Self.makeProfile(
      name: "qBitDirectOverride",
      host: "10.0.0.66",
      port: 8080,
      engine: .qbittorrent
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 0, targetRatio: nil, conditionMode: .either),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "secondary.hr.example",
          rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
        )
      ]
    )

    actor QBitTruncatedTrackerTransport: RPCTransport {
      var secondCompleted = false
      private(set) var trackerFetchesAfterSecondCompleted = 0
      private(set) var stoppedHashes: [String] = []

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let path = url.path
        var bodyData = Data()
        var headers: [String: String] = ["Content-Type": "application/json"]

        if path.hasSuffix("/auth/login") {
          bodyData = Data("Ok.".utf8)
          headers["Set-Cookie"] = "SID=mock-qbit-trunc; Path=/; HttpOnly"
        } else if path.hasSuffix("/app/webapiVersion") {
          bodyData = Data("2.11.4".utf8)
        } else if path.hasSuffix("/torrents/info") {
          let row1: [String: Any] = [
            "hash": Issue339FleetBatchActionTests.hashShared.rawValue,
            "name": "FirstRelease",
            "size": 1024,
            "total_size": 1024,
            "amount_left": 0,
            "progress": 1.0,
            "dlspeed": 0,
            "upspeed": 0,
            "ratio": 2.0,
            "uploaded": 2048,
            "downloaded": 1024,
            "eta": 8_640_000,
            "state": "uploading",
            "save_path": "/downloads",
            "added_on": 1_700_000_000,
            "seeding_time": 400_000,
            "tracker": "https://free.example/announce",
            "trackers_count": 1,
            "private": true,
          ]
          let row2: [String: Any] = [
            "hash": Issue339FleetBatchActionTests.hashTwo.rawValue,
            "name": "SecondRelease",
            "size": 1024,
            "total_size": 1024,
            "amount_left": secondCompleted ? 0 : 100,
            "progress": secondCompleted ? 1.0 : 0.9,
            "dlspeed": secondCompleted ? 0 : 50,
            "upspeed": 0,
            "ratio": 0.1,
            "uploaded": 100,
            "downloaded": secondCompleted ? 1024 : 924,
            "eta": secondCompleted ? 8_640_000 : 2,
            "state": secondCompleted ? "uploading" : "downloading",
            "save_path": "/downloads",
            "added_on": 1_700_000_000,
            "seeding_time": secondCompleted ? 60 : 0,
            "tracker": "https://free.example/announce",
            "trackers_count": 2,
            "private": true,
          ]
          let query = url.query ?? ""
          let filtered = [row1, row2].filter { row in
            guard let hash = row["hash"] as? String else { return false }
            return !query.contains("hashes=") || query.contains(hash)
          }
          bodyData = try JSONSerialization.data(withJSONObject: filtered)
        } else if path.hasSuffix("/torrents/properties") {
          let isFirst = (url.query ?? "").contains(
            Issue339FleetBatchActionTests.hashShared.rawValue)
          let props: [String: Any] = [
            "save_path": "/downloads",
            "creation_date": 1_700_000_000,
            "comment": "",
            "total_wasted": 0,
            "total_uploaded": isFirst ? 2048 : 100,
            "total_uploaded_session": 0,
            "total_downloaded": 1024,
            "total_downloaded_session": 0,
            "up_limit": 0,
            "dl_limit": 0,
            "time_elapsed": isFirst ? 400_000 : 100,
            "seeding_time": isFirst ? 400_000 : (secondCompleted ? 60 : 0),
            "nb_connections": 0,
            "nb_connections_limit": 100,
            "share_ratio": isFirst ? 2.0 : 0.1,
            "addition_date": 1_700_000_000,
            "completion_date": 1_700_000_000,
            "created_by": "",
            "dl_speed_avg": 0,
            "dl_speed": 0,
            "eta": 8_640_000,
            "last_seen": 0,
            "peers": 0,
            "peers_total": 0,
            "pieces_have": 1,
            "pieces_num": 1,
            "reannounce": 0,
            "seeds": 1,
            "seeds_total": 1,
            "total_size": 1024,
            "up_speed_avg": 0,
            "up_speed": 0,
            "is_private": true,
          ]
          bodyData = try JSONSerialization.data(withJSONObject: props)
        } else if path.hasSuffix("/torrents/trackers") {
          let isSecond = (url.query ?? "").contains(Issue339FleetBatchActionTests.hashTwo.rawValue)
          if isSecond {
            if secondCompleted {
              trackerFetchesAfterSecondCompleted += 1
              // Omit the secondary H&R tracker even though trackers_count == 2.
              let truncated: [[String: Any]] = [
                ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5]
              ]
              bodyData = try JSONSerialization.data(withJSONObject: truncated)
            } else {
              let trackers: [[String: Any]] = [
                ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5],
                [
                  "url": "https://secondary.hr.example/announce",
                  "status": 2,
                  "tier": 1,
                  "num_seeds": 2,
                ],
              ]
              bodyData = try JSONSerialization.data(withJSONObject: trackers)
            }
          } else {
            let trackers: [[String: Any]] = [
              ["url": "https://free.example/announce", "status": 2, "tier": 0, "num_seeds": 5]
            ]
            bodyData = try JSONSerialization.data(withJSONObject: trackers)
          }
        } else if path.hasSuffix("/torrents/stop") || path.hasSuffix("/torrents/pause") {
          let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
          if bodyString.contains(Issue339FleetBatchActionTests.hashShared.rawValue) {
            stoppedHashes.append(Issue339FleetBatchActionTests.hashShared.rawValue)
            secondCompleted = true
          }
          if bodyString.contains(Issue339FleetBatchActionTests.hashTwo.rawValue) {
            stoppedHashes.append(Issue339FleetBatchActionTests.hashTwo.rawValue)
          }
        }

        guard
          let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
          )
        else {
          throw URLError(.badServerResponse)
        }
        return (bodyData, response)
      }
    }

    let transport = QBitTruncatedTrackerTransport()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let target1 = FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: 1, torrentID: Self.hashShared),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashShared,
      displayName: "FirstRelease",
      observedStatus: .seed,
      observedHitAndRunState: .notApplicable,
      observedAvailability: .live
    )
    let target2 = FleetBatchTarget(
      rowID: FleetRowID(
        serverID: profile.id, connectionGeneration: 1, torrentID: Self.hashTwo),
      serverID: profile.id,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      torrentID: Self.hashTwo,
      displayName: "SecondRelease",
      observedStatus: .download,
      observedHitAndRunState: .notApplicable,
      observedAvailability: .live
    )
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [target1, target2],
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile, connectionGeneration: 1, availability: .live)
      ],
      hitAndRunPolicy: policy
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        hitAndRunPolicy: policy,
        trackerProfiles: []
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: profile, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: InMemoryBatchOperationLogStore(),
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await transport.trackerFetchesAfterSecondCompleted == 1)
    #expect(await transport.stoppedHashes == [Self.hashShared.rawValue])
    let outcome2 = result.serverResults.first?.outcomes.first { $0.torrentID == Self.hashTwo }
    #expect(outcome2?.status == .skipped)
    #expect(outcome2?.skipReason == .hitAndRunUnverified)
    #expect(outcome2?.failureCategory == .unverifiedTarget)
  }

  @Test("One-shot outcome write failure stops chunk 2 and waiting server in Fleet pause (#517)")
  func oneShotUpdateFailureStopsUnsentChunkAndWaitingServer() async {
    let serverA = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let serverB = Self.makeProfile(name: "Beta", host: "10.0.0.11")
    let torrentsA = (0..<51).map { index in
      let hex = String(format: "%040x", index + 1)
      return Self.makeTorrent(
        id: TorrentID(hex),
        name: "Release \(index + 1)",
        status: .seed,
        isPrivate: false
      )
    }
    let torrentB = Self.makeTorrent(
      id: Self.hashShared,
      name: "Beta Release",
      status: .seed,
      isPrivate: false
    )
    let backendA = BatchMockBackend(profile: serverA, torrents: torrentsA)
    let backendB = BatchMockBackend(profile: serverB, torrents: [torrentB])
    let logStore = ConfigurableFailingBatchLogStore(failOnUpdateAttempt: 1)
    let resolvedIDs = LockedUUIDList()

    let targetsA = torrentsA.map { Self.makeTarget(profile: serverA, torrent: $0) }
    let targetB = Self.makeTarget(profile: serverB, torrent: torrentB)
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: targetsA + [targetB],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live),
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxConcurrentServers: 1, maxChunkSizePerRequest: 50),
      dependencies: FleetBatchDependencies(
        resolveServer: { serverID in
          resolvedIDs.append(serverID)
          if serverID == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    // Only chunk 1 (50 IDs) dispatched; torrent #51 and waiting Server B never sent.
    let callsA = await backendA.stopCalls
    #expect(callsA.count == 1)
    #expect(callsA[0].count == 50)
    #expect(await backendB.stopCalls.isEmpty)
    #expect(!resolvedIDs.values.contains(serverB.id))

    let resA = result.serverResults.first { $0.serverID == serverA.id }
    let resB = result.serverResults.first { $0.serverID == serverB.id }
    let first50IDs = Set(torrentsA.prefix(50).map(\.id))
    let lastID = torrentsA[50].id

    let submittedOutcomes = resA?.outcomes.filter { first50IDs.contains($0.torrentID) } ?? []
    #expect(submittedOutcomes.count == 50)
    #expect(
      submittedOutcomes.allSatisfy {
        $0.status == .unknown && $0.failureCategory == .loggingFailed
          && $0.skipReason == .loggingFailed
      }
    )

    let unsentOutcome = resA?.outcomes.first { $0.torrentID == lastID }
    #expect(unsentOutcome?.status == .failed)
    #expect(unsentOutcome?.failureCategory == .loggingFailed)
    #expect(unsentOutcome?.skipReason == .loggingFailed)

    // Persisted record distinguishes submitted `.requested` items from unsent `.failed`.
    let records = logStore.loadAll()
    #expect(records.count == 1)
    let persisted = records[0]
    #expect(persisted.needsReconciliation == true)
    #expect(persisted.items.filter { $0.status == .requested }.count == 50)
    let persistedLast = persisted.items.first { $0.torrentID == lastID }
    #expect(persistedLast?.status == .failed)
    #expect(persistedLast?.failureCategory == .loggingFailed)

    #expect(resB?.recordID == nil)
    #expect(resB?.outcomes.first?.status == .failed)
    #expect(resB?.outcomes.first?.failureCategory == .loggingFailed)
    #expect(resB?.outcomes.first?.skipReason == .loggingFailed)
  }

  @Test("Persistent outcome write failure keeps unsent chunk distinct from submitted chunk (#517)")
  func persistentUpdateFailureDistinguishesUnsentFromSubmitted() async {
    let server = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .seed, isPrivate: false)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .seed, isPrivate: false)
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2])
    let logStore = ConfigurableFailingBatchLogStore(failOnUpdateAlways: true)

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared]])
    let outcomes = result.serverResults.first?.outcomes ?? []
    #expect(outcomes.first { $0.torrentID == Self.hashShared }?.status == .unknown)
    #expect(outcomes.first { $0.torrentID == Self.hashShared }?.failureCategory == .loggingFailed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.status == .failed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.failureCategory == .loggingFailed)
  }

  @Test("Post-RPC error with failed outcome write stops remaining chunks (#517)")
  func postRPCErrorWithUpdateFailureStopsRemainingChunks() async {
    let server = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .seed, isPrivate: false)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .seed, isPrivate: false)
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2])
    await backend.setStopHandler { _ in
      throw TransmissionRPCError.rpcError(result: "rejected")
    }
    let logStore = ConfigurableFailingBatchLogStore(failOnUpdateAttempt: 1)

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared]])
    let outcomes = result.serverResults.first?.outcomes ?? []
    #expect(outcomes.first { $0.torrentID == Self.hashShared }?.status == .unknown)
    #expect(outcomes.first { $0.torrentID == Self.hashShared }?.failureCategory == .loggingFailed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.status == .failed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.failureCategory == .loggingFailed)
  }

  @Test("Intent write failure on server A prevents waiting server B from starting (#517)")
  func intentFailureStopsWaitingServer() async {
    let serverA = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let serverB = Self.makeProfile(name: "Beta", host: "10.0.0.11")
    let tA = Self.makeTorrent(id: Self.hashShared, name: "TA", status: .seed, isPrivate: false)
    let tB = Self.makeTorrent(id: Self.hashTwo, name: "TB", status: .seed, isPrivate: false)
    let backendA = BatchMockBackend(profile: serverA, torrents: [tA])
    let backendB = BatchMockBackend(profile: serverB, torrents: [tB])
    let logStore = ConfigurableFailingBatchLogStore(failOnIntentAttempt: 1)
    let resolvedIDs = LockedUUIDList()

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: serverA, torrent: tA),
        Self.makeTarget(profile: serverB, torrent: tB),
      ],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live),
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxConcurrentServers: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { serverID in
          resolvedIDs.append(serverID)
          if serverID == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backendA.stopCalls.isEmpty)
    #expect(await backendB.stopCalls.isEmpty)
    #expect(!resolvedIDs.values.contains(serverB.id))
    #expect(result.serverResults.allSatisfy { $0.recordID == nil })
    #expect(
      result.serverResults.flatMap(\.outcomes).allSatisfy {
        $0.status == .failed && $0.failureCategory == .loggingFailed
      }
    )
  }

  @Test("Concurrent server stops before dispatch when sibling hits logging failure (#517)")
  func concurrentServerStopsBeforeDispatchOnSiblingLoggingFailure() async {
    let serverA = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let serverB = Self.makeProfile(name: "Beta", host: "10.0.0.11")
    let tA = Self.makeTorrent(id: Self.hashShared, name: "TA", status: .seed, isPrivate: false)
    let tB = Self.makeTorrent(id: Self.hashTwo, name: "TB", status: .seed, isPrivate: false)
    let backendA = BatchMockBackend(profile: serverA, torrents: [tA])
    let backendB = BatchMockBackend(profile: serverB, torrents: [tB])
    let gate = AsyncGate()
    let logStore = ConfigurableFailingBatchLogStore(failIntentForServerID: serverA.id)

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: serverA, torrent: tA),
        Self.makeTarget(profile: serverB, torrent: tB),
      ],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live),
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxConcurrentServers: 2),
      dependencies: FleetBatchDependencies(
        resolveServer: { serverID in
          if serverID == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
        beforeChunkDispatch: { serverID, _ in
          if serverID == serverB.id {
            await gate.wait()
          }
        },
        onServerCompleted: { serverResult in
          if serverResult.serverID == serverA.id {
            await gate.open()
          }
        }
      )
    )

    #expect(await backendA.stopCalls.isEmpty)
    #expect(await backendB.stopCalls.isEmpty)
    #expect(
      result.serverResults.flatMap(\.outcomes).allSatisfy {
        $0.status == .failed && $0.failureCategory == .loggingFailed
      }
    )
  }

  @Test("Reannounce cooldown skip write failure stops dispatch and releases reservation (#517)")
  func reannounceCooldownSkipWriteFailureStopsAndReleases() async {
    let server = Self.makeProfile(name: "TrackerBox", host: "10.0.0.20")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1")
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2")
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2])
    let limiter = ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 10)
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
    let logStore = ConfigurableFailingBatchLogStore(failOnUpdateAttempt: 1)
    let resolveCount = LockedCounter()

    let preview = FleetBatchExecutor.buildPreview(
      action: .reannounce,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 10),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          // Race T1 into cooldown between partitionAllowed/recordIntent and reserveBatch.
          if resolveCount.increment() == 2 {
            let seeded = try? await limiter.reserveBatch(
              profileID: server.id,
              torrentIDs: [Self.hashShared],
              now: baseTime
            )
            if let seeded {
              await limiter.commitReservation(seeded, now: baseTime)
            }
          }
          return FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: limiter,
        nowProvider: { baseTime }
      )
    )

    #expect(await backend.reannounceCalls.isEmpty)
    #expect(
      result.serverResults.flatMap(\.outcomes).allSatisfy {
        $0.status == .failed && $0.failureCategory == .loggingFailed
      }
    )
    // T2 reservation must have been released so it is not stuck on cooldown.
    let partition = await limiter.partitionAllowed(
      profileID: server.id,
      torrentIDs: [Self.hashTwo],
      now: baseTime.addingTimeInterval(1)
    )
    #expect(partition.allowed == [Self.hashTwo])

    // Persisted record must not leave unsent rows stranded in `.requested`.
    let records = logStore.loadAll()
    #expect(records.count == 1)
    #expect(records[0].needsReconciliation == false)
    #expect(
      records[0].items.allSatisfy {
        $0.status == .failed && $0.failureCategory == .loggingFailed
      }
    )
  }

  @Test("Later-chunk pre-send decision write failure stops subsequent chunks (#517)")
  func laterChunkDecisionWriteFailureStopsSubsequentChunks() async {
    let server = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let t1 = Self.makeTorrent(id: Self.hashShared, name: "T1", status: .seed, isPrivate: false)
    let t2 = Self.makeTorrent(id: Self.hashTwo, name: "T2", status: .seed, isPrivate: false)
    let t3 = Self.makeTorrent(id: Self.hashThree, name: "T3", status: .seed, isPrivate: false)
    let backend = BatchMockBackend(profile: server, torrents: [t1, t2, t3])
    await backend.setStopHandler { _ in
      let pausedT2 = Self.makeTorrent(
        id: Self.hashTwo, name: "T2", status: .stopped, isPrivate: false)
      await backend.setTorrents([t1, pausedT2, t3])
    }
    // Attempt 1 succeeds for chunk 1 confirmation; attempt 2 fails on chunk 2 skipped update.
    let logStore = ConfigurableFailingBatchLogStore(failOnUpdateAttempt: 2)

    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: [
        Self.makeTarget(profile: server, torrent: t1),
        Self.makeTarget(profile: server, torrent: t2),
        Self.makeTarget(profile: server, torrent: t3),
      ],
      servers: [
        server.id: FleetBatchServerPreviewContext(
          profile: server, connectionGeneration: 1, availability: .live)
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxChunkSizePerRequest: 1),
      dependencies: FleetBatchDependencies(
        resolveServer: { _ in
          FleetBatchResolvedServer(
            profile: server, connectionGeneration: 1, isAvailable: true, backend: backend)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
      )
    )

    #expect(await backend.stopCalls == [[Self.hashShared]])
    let outcomes = result.serverResults.first?.outcomes ?? []
    #expect(outcomes.first { $0.torrentID == Self.hashShared }?.status == .confirmed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.status == .failed)
    #expect(outcomes.first { $0.torrentID == Self.hashTwo }?.failureCategory == .loggingFailed)
    #expect(outcomes.first { $0.torrentID == Self.hashThree }?.status == .failed)
    #expect(outcomes.first { $0.torrentID == Self.hashThree }?.failureCategory == .loggingFailed)

    // Persisted record keeps T1 confirmed and marks unsent T2/T3 `.failed / .loggingFailed`.
    let records = logStore.loadAll()
    #expect(records.count == 1)
    #expect(records[0].needsReconciliation == false)
    #expect(records[0].items.first { $0.torrentID == Self.hashShared }?.status == .confirmed)
    #expect(records[0].items.first { $0.torrentID == Self.hashTwo }?.status == .failed)
    #expect(
      records[0].items.first { $0.torrentID == Self.hashTwo }?.failureCategory == .loggingFailed
    )
    #expect(records[0].items.first { $0.torrentID == Self.hashThree }?.status == .failed)
    #expect(
      records[0].items.first { $0.torrentID == Self.hashThree }?.failureCategory == .loggingFailed
    )
  }

  @Test("Concurrent resume skips PT Safe Mode enforcement after sibling logging failure (#517)")
  func concurrentResumeSkipsPTSafeEnforcementAfterSiblingLoggingFailure() async {
    let serverA = Self.makeProfile(name: "Alpha", host: "10.0.0.10")
    let serverB = Self.makeProfile(name: "Beta", host: "10.0.0.11")
    let tA = Self.makeTorrent(id: Self.hashShared, name: "TA", status: .stopped, isPrivate: false)
    let tB = Self.makeTorrent(id: Self.hashTwo, name: "TB", status: .stopped, isPrivate: false)
    let backendA = BatchMockBackend(profile: serverA, torrents: [tA])
    let unsafeSession = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    let backendB = BatchMockBackend(
      profile: serverB,
      torrents: [tB],
      sessionConfig: unsafeSession
    )
    let gate = AsyncGate()
    let resolveBCount = LockedCounter()
    let logStore = ConfigurableFailingBatchLogStore(failIntentForServerID: serverA.id)

    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: [
        Self.makeTarget(profile: serverA, torrent: tA),
        Self.makeTarget(profile: serverB, torrent: tB),
      ],
      servers: [
        serverA.id: FleetBatchServerPreviewContext(
          profile: serverA, connectionGeneration: 1, availability: .live, isPTSafe: true),
        serverB.id: FleetBatchServerPreviewContext(
          profile: serverB, connectionGeneration: 1, availability: .live, isPTSafe: false),
      ]
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxConcurrentServers: 2,
        ptSafeModeEnabled: true,
        enforcePTSafeModeIfUnsafe: true
      ),
      dependencies: FleetBatchDependencies(
        resolveServer: { serverID in
          if serverID == serverA.id {
            return FleetBatchResolvedServer(
              profile: serverA, connectionGeneration: 1, isAvailable: true, backend: backendA)
          }
          // Park Server B inside authorizeEnforcement right before enforcePTSafeMode would run.
          if resolveBCount.increment() == 2 {
            await gate.wait()
          }
          return FleetBatchResolvedServer(
            profile: serverB, connectionGeneration: 1, isAvailable: true, backend: backendB)
        },
        logStore: logStore,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
        onServerCompleted: { serverResult in
          if serverResult.serverID == serverA.id {
            await gate.open()
          }
        }
      )
    )

    #expect(await backendA.startCalls.isEmpty)
    #expect(await backendB.startCalls.isEmpty)
    #expect(await backendB.enforceCalls == 0)
    let resB = result.serverResults.first { $0.serverID == serverB.id }
    #expect(resB?.recordID == nil)
    #expect(
      resB?.outcomes.allSatisfy {
        $0.status == .failed && $0.failureCategory == .loggingFailed
      } == true
    )
  }
}

private final class LockedUUIDList: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [UUID] = []
  var values: [UUID] { lock.withLock { items } }
  func append(_ id: UUID) { lock.withLock { items.append(id) } }
}

private final class LockedCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

private final class ConfigurableFailingBatchLogStore: BatchOperationLogStoring, @unchecked Sendable
{
  private let lock = NSLock()
  private let inner = InMemoryBatchOperationLogStore()
  private let failOnIntentAttempt: Int?
  private let failIntentForServerID: UUID?
  private let failOnUpdateAttempt: Int?
  private let failOnUpdateAlways: Bool
  private var intentAttempts = 0
  private var updateAttempts = 0

  init(
    failOnIntentAttempt: Int? = nil,
    failIntentForServerID: UUID? = nil,
    failOnUpdateAttempt: Int? = nil,
    failOnUpdateAlways: Bool = false
  ) {
    self.failOnIntentAttempt = failOnIntentAttempt
    self.failIntentForServerID = failIntentForServerID
    self.failOnUpdateAttempt = failOnUpdateAttempt
    self.failOnUpdateAlways = failOnUpdateAlways
  }

  func loadAll() -> [BatchOperationRecord] { inner.loadAll() }
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy { inner.loadRetentionPolicy() }
  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try inner.updateRetentionPolicy(policy, now: now)
  }

  func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    let attempt = lock.withLock {
      intentAttempts += 1
      return intentAttempts
    }
    if failOnIntentAttempt == attempt || failIntentForServerID == record.serverID {
      throw BatchOperationLogError.writeFailed("disk full")
    }
    try inner.recordIntent(record, now: now)
  }

  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    let attempt = lock.withLock {
      updateAttempts += 1
      return updateAttempts
    }
    if failOnUpdateAlways || failOnUpdateAttempt == attempt {
      throw BatchOperationLogError.writeFailed("disk full")
    }
    try inner.updateItemStatuses(recordID: recordID, updates: updates, now: now)
  }

  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try inner.replaceRecord(record, now: now)
  }

  @discardableResult
  func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try inner.markRestartPendingAsUnknown(now: now)
  }

  func clearAll() throws { try inner.clearAll() }
  func clear(olderThan cutoff: Date) throws { try inner.clear(olderThan: cutoff) }
  func pruneExpired(now: Date) throws { try inner.pruneExpired(now: now) }
}
