import Foundation
import Testing

@testable import PurePTCore

private actor Issue616MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var sessionConfig: SessionConfig
  private(set) var startCalls: [[TorrentID]] = []
  private var onStart: (@Sendable (Int, [TorrentID]) async throws -> Void)?

  init(
    profile: ServerProfile,
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.sessionConfig = sessionConfig
  }

  func setOnStart(_ handler: (@Sendable (Int, [TorrentID]) async throws -> Void)?) {
    onStart = handler
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue616-mock", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}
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
    (ids ?? []).map { id in
      Torrent(
        id: id,
        name: "Row",
        status: .stopped,
        percentDone: 1.0,
        totalSize: 1_024,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 0,
        uploadRatio: 1.0,
        uploadedEver: 1_024,
        downloadedEver: 1_024,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 1_750_000_000,
        trackerStats: [],
        labels: []
      )
    }
  }
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
  }
  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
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
    let callIndex = startCalls.count
    let resolved = ids ?? []
    startCalls.append(resolved)
    if let onStart {
      try await onStart(callIndex, resolved)
    }
  }
  func stopTorrents(ids: [TorrentID]?) async throws {}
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

private final class Issue616MaterializationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var calls = 0
  private var elements = 0

  func record(count: Int) {
    lock.withLock {
      calls += 1
      elements += count
    }
  }

  func snapshot() -> (calls: Int, elements: Int) {
    lock.withLock { (calls, elements) }
  }
}

private final class Issue616TaskBox: @unchecked Sendable {
  private let lock = NSLock()
  private var task: Task<FleetBatchExecutionResult, Never>?
  private var cancelRequested = false

  func set(_ newTask: Task<FleetBatchExecutionResult, Never>) {
    let shouldCancel = lock.withLock {
      task = newTask
      return cancelRequested
    }
    if shouldCancel {
      newTask.cancel()
    }
  }

  func cancel() {
    let current = lock.withLock {
      cancelRequested = true
      return task
    }
    current?.cancel()
  }
}

@Suite("Issue #616 FleetBatchExecutor Remaining Slice")
struct Issue616FleetRemainingSliceTests {
  private static func makeHash(seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: "SliceTest",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: EngineKind.transmission.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: "test-password",
      engine: .transmission
    )
  }

  private static func makeTempDir(scope: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-616-\(scope)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func makePreview(
    profile: ServerProfile,
    rowCount: Int,
    baseTime: Date
  ) -> (preview: FleetBatchPreview, ids: [TorrentID]) {
    let generation: UInt64 = 1
    var targets: [FleetBatchTarget] = []
    var ids: [TorrentID] = []
    targets.reserveCapacity(rowCount)
    ids.reserveCapacity(rowCount)
    for index in 1...rowCount {
      let tid = TorrentID(Self.makeHash(seed: index))
      ids.append(tid)
      targets.append(
        FleetBatchTarget(
          rowID: FleetRowID(
            serverID: profile.id,
            connectionGeneration: generation,
            torrentID: tid
          ),
          serverID: profile.id,
          connectionToken: profile.fleetConnectionToken,
          connectionGeneration: generation,
          torrentID: tid,
          displayName: "Row \(index)",
          observedStatus: .stopped,
          observedAvailability: .live
        )
      )
    }
    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: generation,
          availability: .live,
          isPTSafe: true
        )
      ],
      ptSafeModeEnabled: true,
      now: baseTime
    )
    return (preview, ids)
  }

  @Test("Successful dispatch materializes zero remaining elements across batch sizes")
  func successPathSkipsRemainingCopiesAtTwoSizes() async throws {
    let chunkSize = 50
    let sizes = [2_000, 4_000]
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)

    for rowCount in sizes {
      let tempDir = try Self.makeTempDir(scope: "success-\(rowCount)")
      defer { try? FileManager.default.removeItem(at: tempDir) }
      let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      let profile = Self.makeProfile()
      let (preview, _) = Self.makePreview(
        profile: profile,
        rowCount: rowCount,
        baseTime: baseTime
      )
      let backend = Issue616MockBackend(profile: profile)
      let dependencies = FleetBatchDependencies(
        resolveServer: { serverID in
          guard serverID == profile.id else { return nil }
          return FleetBatchResolvedServer(
            profile: profile,
            connectionToken: profile.fleetConnectionToken,
            connectionGeneration: 1,
            isAvailable: true,
            unavailableReason: nil,
            backend: backend
          )
        },
        logStore: store,
        rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
        nowProvider: { baseTime }
      )
      let config = FleetBatchExecutionConfig(
        maxConcurrentServers: 1,
        maxChunkSizePerRequest: chunkSize,
        ptSafeModeEnabled: true
      )

      let counter = Issue616MaterializationCounter()
      let observer: @Sendable (Int) -> Void = { count in counter.record(count: count) }
      let result = await FleetBatchExecutor.$remainingMaterializationObserver.withValue(observer) {
        await FleetBatchExecutor.execute(
          preview: preview,
          config: config,
          dependencies: dependencies
        )
      }
      store.waitForPendingCompaction()

      let snapshot = counter.snapshot()
      let expectedChunks = rowCount / chunkSize
      let legacyCopiedElements = rowCount * (expectedChunks - 1) / 2
      #expect(result.totalCounts.confirmed == rowCount)
      #expect(await backend.startCalls.count == expectedChunks)
      #expect(snapshot.calls == 0)
      #expect(snapshot.elements == 0)
      print(
        "[Issue616 size=\(rowCount)] materialized=\(snapshot.elements) "
          + "legacyEstimate=\(legacyCopiedElements)"
      )
    }
  }

  @Test("Cancellation before dispatch materializes exact unsent suffix once")
  func cancelBeforeDispatchRecordsExactUnsentSuffix() async throws {
    let rowCount = 250
    let chunkSize = 50
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
    let tempDir = try Self.makeTempDir(scope: "cancel-before-send")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let store = FileBatchOperationLogStore(fileURL: fileURL)
    let profile = Self.makeProfile()
    let (preview, ids) = Self.makePreview(
      profile: profile,
      rowCount: rowCount,
      baseTime: baseTime
    )
    let backend = Issue616MockBackend(profile: profile)
    let taskBox = Issue616TaskBox()
    let secondChunkIDs = Set(ids[chunkSize..<(chunkSize * 2)])

    let dependencies = FleetBatchDependencies(
      resolveServer: { serverID in
        guard serverID == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionToken: profile.fleetConnectionToken,
          connectionGeneration: 1,
          isAvailable: true,
          unavailableReason: nil,
          backend: backend
        )
      },
      logStore: store,
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { baseTime },
      beforeChunkDispatch: { _, dispatchIDs in
        if Set(dispatchIDs) == secondChunkIDs {
          taskBox.cancel()
        }
      }
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: chunkSize,
      ptSafeModeEnabled: true
    )

    let counter = Issue616MaterializationCounter()
    let observer: @Sendable (Int) -> Void = { count in counter.record(count: count) }
    let (startStream, startContinuation) = AsyncStream<Void>.makeStream()
    let task = Task {
      for await _ in startStream { break }
      return await FleetBatchExecutor.$remainingMaterializationObserver.withValue(observer) {
        await FleetBatchExecutor.execute(
          preview: preview,
          config: config,
          dependencies: dependencies
        )
      }
    }
    taskBox.set(task)
    startContinuation.finish()
    let result = await task.value
    store.waitForPendingCompaction()

    let outcomes = try #require(result.serverResults.first).outcomes
    let confirmedIDs = Set(outcomes.filter { $0.status == .confirmed }.map(\.torrentID))
    let cancelledIDs = Set(
      outcomes
        .filter { $0.status == .skipped && $0.skipReason == .cancelledBeforeSend }
        .map(\.torrentID)
    )
    let expectedConfirmed = Set(ids[0..<chunkSize])
    let expectedCancelled = Set(ids[chunkSize..<rowCount])
    let snapshot = counter.snapshot()

    #expect(result.wasCancelled)
    #expect(await backend.startCalls.count == 1)
    #expect(confirmedIDs == expectedConfirmed)
    #expect(cancelledIDs == expectedCancelled)
    // Chunk 1 is combined with remaining (150 items) once on cancellation stop path.
    #expect(snapshot.calls == 1)
    #expect(snapshot.elements == rowCount - (chunkSize * 2))
  }

  @Test("Cancellation error from RPC materializes exact remaining suffix once")
  func cancelErrorDuringRPCMarksRemainingSuffix() async throws {
    let rowCount = 250
    let chunkSize = 50
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
    let tempDir = try Self.makeTempDir(scope: "cancel-rpc")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let store = FileBatchOperationLogStore(fileURL: fileURL)
    let profile = Self.makeProfile()
    let (preview, ids) = Self.makePreview(
      profile: profile,
      rowCount: rowCount,
      baseTime: baseTime
    )
    let backend = Issue616MockBackend(profile: profile)
    await backend.setOnStart { callIndex, _ in
      if callIndex == 1 {
        throw CancellationError()
      }
    }
    let dependencies = FleetBatchDependencies(
      resolveServer: { serverID in
        guard serverID == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionToken: profile.fleetConnectionToken,
          connectionGeneration: 1,
          isAvailable: true,
          unavailableReason: nil,
          backend: backend
        )
      },
      logStore: store,
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { baseTime }
    )
    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: chunkSize,
      ptSafeModeEnabled: true
    )

    let counter = Issue616MaterializationCounter()
    let observer: @Sendable (Int) -> Void = { count in counter.record(count: count) }
    let result = await FleetBatchExecutor.$remainingMaterializationObserver.withValue(observer) {
      await FleetBatchExecutor.execute(
        preview: preview,
        config: config,
        dependencies: dependencies
      )
    }
    store.waitForPendingCompaction()

    let outcomes = try #require(result.serverResults.first).outcomes
    let confirmedIDs = Set(outcomes.filter { $0.status == .confirmed }.map(\.torrentID))
    let cancelledIDs = Set(
      outcomes
        .filter { $0.status == .skipped && $0.skipReason == .cancelledBeforeSend }
        .map(\.torrentID)
    )
    let expectedConfirmed = Set(ids[0..<chunkSize])
    let expectedSuffix = Set(ids[(chunkSize * 2)..<rowCount])
    let snapshot = counter.snapshot()

    #expect(result.wasCancelled)
    #expect(await backend.startCalls.count == 2)
    #expect(confirmedIDs == expectedConfirmed)
    #expect(cancelledIDs == expectedSuffix)
    #expect(snapshot.calls == 1)
    #expect(snapshot.elements == expectedSuffix.count)
  }
}
