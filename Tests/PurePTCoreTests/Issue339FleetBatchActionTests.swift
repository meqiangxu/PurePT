import Foundation
import Testing

@testable import PurePTCore

private final class BatchTestGate: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var isOpen = false

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeNow = lock.withLock { () -> Bool in
        if isOpen { return true }
        waiters.append(continuation)
        return false
      }
      if resumeNow { continuation.resume() }
    }
  }

  func open() {
    let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      guard !isOpen else { return [] }
      isOpen = true
      let copy = waiters
      waiters.removeAll()
      return copy
    }
    for continuation in pending {
      continuation.resume()
    }
  }
}

private final class BatchTestSignal: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func fire() {
    let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      guard !fired else { return [] }
      fired = true
      let copy = waiters
      waiters.removeAll()
      return copy
    }
    for continuation in pending {
      continuation.resume()
    }
  }

  func wait(timeoutSeconds: Double = 5.0) async throws {
    if lock.withLock({ fired }) { return }
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await withCheckedContinuation { continuation in
          let resumeNow = self.lock.withLock { () -> Bool in
            if self.fired { return true }
            self.waiters.append(continuation)
            return false
          }
          if resumeNow { continuation.resume() }
        }
      }
      group.addTask {
        try await Task.sleep(for: .seconds(timeoutSeconds))
        throw URLError(.timedOut)
      }
      _ = try await group.next()
      group.cancelAll()
    }
  }
}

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

  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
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

    let enteredB = BatchTestSignal()
    let releaseB = BatchTestGate()
    await backendB.setVerifyHandler { _ in
      enteredB.fire()
      await releaseB.wait()
      throw CancellationError()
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
      await FleetBatchExecutor.execute(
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

    try await enteredB.wait()
    task.cancel()
    releaseB.open()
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

    // Case 2: loadTargetsWithTrackers tracker fetch fails -> fails closed as unverifiedTarget.
    await transport.setFailTrackers(true, after: baselineFetches + 1)
    let failedResult = await FleetBatchExecutor.execute(
      preview: preview, config: config, dependencies: deps
    )
    #expect(await transport.stopCalls == 0)
    #expect(
      failedResult.serverResults.first?.outcomes.first?.failureCategory
        == BatchFailureCategory.unverifiedTarget
    )
  }
}
