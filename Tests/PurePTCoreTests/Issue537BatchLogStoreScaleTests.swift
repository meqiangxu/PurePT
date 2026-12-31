import Foundation
import Testing

@testable import PurePTCore

private actor Issue537ScaleMockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var sessionConfig: SessionConfig
  private(set) var startCalls: [[TorrentID]] = []
  private var onStart: (@Sendable ([TorrentID]) async throws -> Void)?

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

  func setOnStart(_ handler: (@Sendable ([TorrentID]) async throws -> Void)?) {
    onStart = handler
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue537-mock", rotationCount: 0)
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
    let resolved = ids ?? []
    startCalls.append(resolved)
    if let onStart {
      try await onStart(resolved)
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

private final class Issue537Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func set(_ newValue: Bool) {
    lock.withLock { value = newValue }
  }

  func get() -> Bool {
    lock.withLock { value }
  }
}

@Suite("Issue #537 Batch Operation Delta WAL & Compaction")
struct Issue537BatchLogStoreScaleTests {
  private static func makeHash(seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeProfile(
    id: UUID = UUID(),
    name: String = "Primary",
    host: String = "127.0.0.1",
    port: Int = 9091,
    password: String = "test-password"
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      rpcPath: EngineKind.transmission.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: password,
      engine: .transmission
    )
  }

  private static func makeTempDir(scope: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-537-\(scope)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func seedRetainedHistory(
    store: FileBatchOperationLogStore,
    profile: ServerProfile,
    recordCount: Int,
    itemsPerRecord: Int,
    baseTime: Date
  ) throws -> [UUID] {
    var ids: [UUID] = []
    ids.reserveCapacity(recordCount)
    for r in 0..<recordCount {
      var items: [BatchOperationItem] = []
      items.reserveCapacity(itemsPerRecord)
      let ts = baseTime.addingTimeInterval(Double(-recordCount - 10 + r))
      for i in 0..<itemsPerRecord {
        items.append(
          BatchOperationItem(
            torrentID: TorrentID(makeHash(seed: 100_000 + r * 10_000 + i)),
            status: .confirmed,
            updatedAt: ts
          )
        )
      }
      let record = BatchOperationRecord(
        createdAt: ts,
        updatedAt: ts,
        serverID: profile.id,
        serverEngine: profile.engine,
        serverConnectionToken: profile.fleetConnectionToken,
        kind: .verify,
        items: items
      )
      try store.recordIntent(record, now: ts)
      ids.append(record.id)
    }
    try store.compactNow()
    return ids
  }

  @Test("20,000-row batch with retained history avoids 400 full archive rewrites")
  func largeBatchScaleAndEncodedBytes() async throws {
    let tempDir = try Self.makeTempDir(scope: "scale-20k")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    // Seed 10 retained records x 1,000 items = 10,000 retained history items.
    let retainedIDs = try Self.seedRetainedHistory(
      store: store,
      profile: profile,
      recordCount: 10,
      itemsPerRecord: 1_000,
      baseTime: baseTime
    )
    let metricsAfterSeed = store.persistenceMetrics

    let rowCount = 20_000
    let chunkSize = 50
    let expectedChunks = rowCount / chunkSize
    let generation: UInt64 = 1
    var targets: [FleetBatchTarget] = []
    targets.reserveCapacity(rowCount)
    for i in 1...rowCount {
      let tid = TorrentID(Self.makeHash(seed: i))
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
          displayName: "Row \(i)",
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
    let backend = Issue537ScaleMockBackend(profile: profile)
    let dependencies = FleetBatchDependencies(
      resolveServer: { serverID in
        guard serverID == profile.id else { return nil }
        return FleetBatchResolvedServer(
          profile: profile,
          connectionToken: profile.fleetConnectionToken,
          connectionGeneration: generation,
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

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: dependencies
    )
    store.waitForPendingCompaction()

    let finalMetrics = store.persistenceMetrics
    let batchDeltaBytes = finalMetrics.encodedDeltaBytes - metricsAfterSeed.encodedDeltaBytes
    let batchSnapshotBytes =
      finalMetrics.encodedSnapshotBytes - metricsAfterSeed.encodedSnapshotBytes
    let batchTotalBytes = batchDeltaBytes + batchSnapshotBytes
    let batchSnapshotWrites = finalMetrics.snapshotWriteCount - metricsAfterSeed.snapshotWriteCount
    let batchCompactions = finalMetrics.compactionCount - metricsAfterSeed.compactionCount

    #expect(result.totalCounts.confirmed == rowCount)
    #expect(await backend.startCalls.count == expectedChunks)
    #expect(!finalMetrics.compactionExecutedOnMainThread)
    // With 400 chunk updates + 1 intent delta and 256-delta threshold, only 1 compaction runs.
    #expect(batchSnapshotWrites <= 2)
    #expect(batchCompactions == 1)

    // Measure size of a single compacted snapshot (30,000 items across 11 records).
    let snapshotSize =
      try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]
      as? NSNumber
    let singleSnapshotBytes = snapshotSize?.int64Value ?? 0
    #expect(singleSnapshotBytes > 0)

    // Old behavior rewrote the entire archive 401 times (~401 * singleSnapshotBytes > 2 GB).
    // Delta WAL + single background compaction must stay well under 4x a single snapshot.
    #expect(batchDeltaBytes < 12 * 1024 * 1024)
    #expect(batchTotalBytes < singleSnapshotBytes * 4)
    print(
      "[Issue537 Core 20k] deltaBytes=\(batchDeltaBytes) "
        + "snapshotBytes=\(batchSnapshotBytes) totalBytes=\(batchTotalBytes) "
        + "singleSnapshot=\(singleSnapshotBytes) snapshotWrites=\(batchSnapshotWrites) "
        + "compactions=\(batchCompactions)"
    )

    // Relaunch a fresh store from disk and confirm all 20,000 items + 10 retained records survive.
    let relaunched = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(relaunched.loadError == nil, "loadError: \(String(describing: relaunched.loadError))")
    let loaded = relaunched.loadAll()
    #expect(loaded.count == 11)
    let batchRecord = loaded.first { $0.kind == .resume }
    #expect(batchRecord?.items.count == rowCount)
    #expect(batchRecord?.statusCounts.confirmed == rowCount)
    for id in retainedIDs {
      #expect(loaded.contains { $0.id == id && $0.items.count == 1_000 })
    }
  }

  @Test("Write-before-dispatch persists intent on disk before first chunk RPC")
  func writeBeforeDispatchGuarantee() async throws {
    let tempDir = try Self.makeTempDir(scope: "wbd")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)
    let generation: UInt64 = 1
    let targets = (1...10).map { i -> FleetBatchTarget in
      let tid = TorrentID(Self.makeHash(seed: i))
      return FleetBatchTarget(
        rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: tid),
        serverID: profile.id,
        connectionToken: profile.fleetConnectionToken,
        connectionGeneration: generation,
        torrentID: tid,
        displayName: "Item \(i)",
        observedStatus: .stopped,
        observedAvailability: .live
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
      now: now
    )
    let sawPersistedIntentBeforeDispatch = Issue537Flag()
    let backend = Issue537ScaleMockBackend(profile: profile)
    let dependencies = FleetBatchDependencies(
      resolveServer: { _ in
        FleetBatchResolvedServer(
          profile: profile,
          connectionToken: profile.fleetConnectionToken,
          connectionGeneration: generation,
          isAvailable: true,
          unavailableReason: nil,
          backend: backend
        )
      },
      logStore: store,
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      nowProvider: { now },
      beforeChunkDispatch: { _, _ in
        // A brand-new store instance reading from disk must already observe `.requested` intent.
        let reader = FileBatchOperationLogStore(fileURL: fileURL)
        let records = reader.loadAll()
        let ok =
          reader.loadError == nil
          && records.count == 1
          && records[0].items.count == 10
          && records[0].statusCounts.requested == 10
        sawPersistedIntentBeforeDispatch.set(ok)
      }
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(maxConcurrentServers: 1, maxChunkSizePerRequest: 10),
      dependencies: dependencies
    )
    #expect(sawPersistedIntentBeforeDispatch.get())
    #expect(result.totalCounts.confirmed == 10)
    // After execution completes, a fresh reader sees all 10 confirmed from the delta WAL alone.
    let afterReader = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterReader.loadError == nil)
    #expect(afterReader.loadAll().first?.statusCounts.confirmed == 10)
  }

  @Test("Uncompacted deltas and stale-watermark replay preserve exact state across restarts")
  func watermarkReplayAndRestartPendingTransition() throws {
    let tempDir = try Self.makeTempDir(scope: "replay-watermark")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    let itemA = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 1)), status: .requested)
    let itemB = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 2)), status: .requested)
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [itemA, itemB]
    )
    try store.recordIntent(record, now: now)
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [itemA.id: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(1)
    )

    // Save a copy of the delta file containing seq 1 (intent) and seq 2 (itemA confirmed).
    let savedDelta = try Data(contentsOf: store.deltaFileURL)

    // Compact snapshot (appliedDeltaSequence = 2), then append seq 3 (itemB confirmed).
    #expect(try store.compactNow())
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [itemB.id: BatchOperationItemUpdate(status: .failed, failureCategory: .rpcRejected)],
      now: now.addingTimeInterval(2)
    )
    let newerDelta = try Data(contentsOf: store.deltaFileURL)

    // Simulate a crash right after snapshot rename before delta trim: stale seq 1..2 + seq 3.
    try (savedDelta + newerDelta).write(to: store.deltaFileURL)

    let relaunched = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(relaunched.loadError == nil, "loadError: \(String(describing: relaunched.loadError))")
    let loaded = relaunched.loadAll()
    #expect(loaded.count == 1)
    #expect(loaded[0].items[0].status == .confirmed)
    #expect(loaded[0].items[1].status == .failed)
    #expect(loaded[0].items[1].failureCategory == .rpcRejected)

    // Verify markRestartPendingAsUnknown persists via delta WAL without full compaction.
    let pendingRecord = BatchOperationRecord(
      createdAt: now.addingTimeInterval(5),
      updatedAt: now.addingTimeInterval(5),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: [BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 3)), status: .requested)]
    )
    try relaunched.recordIntent(pendingRecord, now: now.addingTimeInterval(5))
    let relaunched2 = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(try relaunched2.markRestartPendingAsUnknown(now: now.addingTimeInterval(6)) == 1)
    let relaunched3 = FileBatchOperationLogStore(fileURL: fileURL)
    let pauseLoaded = relaunched3.loadAll().first { $0.id == pendingRecord.id }
    #expect(pauseLoaded?.items.first?.status == .unknown)
    #expect(pauseLoaded?.items.first?.failureCategory == .interrupted)
  }

  @Test("Concurrent append during compaction preserves update and clearAll prevents resurrection")
  func concurrentAppendAndClearDuringCompaction() throws {
    let tempDir = try Self.makeTempDir(scope: "compact-race")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    let itemA = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 1)), status: .requested)
    let itemB = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 2)), status: .requested)
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .verify,
      items: [itemA, itemB]
    )
    try store.recordIntent(record, now: now)

    // Inject concurrent updateItemStatuses right after snapshot encoding, before rename commit.
    store.beforeCompactionCommitForTesting = {
      try? store.updateItemStatuses(
        recordID: record.id,
        updates: [itemB.id: BatchOperationItemUpdate(status: .confirmed)],
        now: now.addingTimeInterval(2)
      )
    }
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [itemA.id: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(1)
    )
    #expect(try store.compactNow())
    store.beforeCompactionCommitForTesting = nil

    // Both updates must survive in a brand-new reader.
    let readerAfterAppendRace = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(readerAfterAppendRace.loadError == nil)
    #expect(readerAfterAppendRace.loadAll().first?.statusCounts.confirmed == 2)

    // Inject clearAll() during compaction and confirm cleared records are never resurrected.
    store.beforeCompactionCommitForTesting = {
      try? store.clearAll()
    }
    let didCommit = try store.compactNow()
    store.beforeCompactionCommitForTesting = nil
    #expect(!didCommit)
    let readerAfterClear = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(readerAfterClear.loadError == nil)
    #expect(readerAfterClear.loadAll().isEmpty)
  }

  @Test("Corrupt delta WAL fails closed, backs up on clearAll, and preserves 0600 permissions")
  func corruptDeltaFailsClosedAndChecksPermissions() throws {
    let tempDir = try Self.makeTempDir(scope: "corrupt-delta")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let dummyPasskey = "pk99887766554433221100aabbccddeeff"
    let dummyRemotePath = "/mnt/secret-nas/private/releases/SecretMovie"
    let dummyTrackerURL = "https://tracker.secret.example/announce?passkey=\(dummyPasskey)"
    let dummyPassword = "ultra-secret-rpc-password-999"
    let dummyTorrentName = "TopSecret.Internal.2026.2160p.REMUX"

    let profile = Self.makeProfile(
      name: "Seedbox-\(dummyPasskey)",
      host: "secret-box.example.com",
      password: dummyPassword
    )
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    let record = BatchOperationRecord(
      createdAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .moveData,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.makeHash(seed: 42)),
          status: .requested,
          evidenceDigest: BatchOperationDigest.forMove(location: dummyRemotePath, moveFiles: true)
        ),
        BatchOperationItem(
          torrentID: TorrentID(dummyTorrentName),
          status: .requested,
          evidenceDigest: BatchOperationDigest.forTrackerChange(
            action: "replace",
            urls: [dummyTrackerURL]
          )
        ),
      ]
    )
    try store.recordIntent(record, now: now)

    let snapshotText = try String(contentsOf: fileURL, encoding: .utf8)
    let deltaText = try String(contentsOf: store.deltaFileURL, encoding: .utf8)
    for text in [snapshotText, deltaText] {
      #expect(!text.contains(dummyPasskey))
      #expect(!text.contains(dummyRemotePath))
      #expect(!text.contains(dummyTrackerURL))
      #expect(!text.contains(dummyPassword))
      #expect(!text.contains(dummyTorrentName))
      #expect(!text.contains("secret-box.example.com"))
    }

    #if canImport(Darwin)
      for url in [fileURL, store.deltaFileURL] {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
      }
    #endif

    // Missing recordID throws recordNotFound without appending a delta line.
    let deltaCountBefore = store.persistenceMetrics.deltaWriteCount
    #expect(throws: BatchOperationLogError.recordNotFound) {
      try store.updateItemStatuses(
        recordID: UUID(),
        updates: [UUID(): BatchOperationItemUpdate(status: .confirmed)],
        now: now
      )
    }
    #expect(store.persistenceMetrics.deltaWriteCount == deltaCountBefore)

    // Corrupt the delta WAL and confirm relaunch fails closed.
    let corruptPayload = "{not valid delta json\n"
    try Data(corruptPayload.utf8).write(to: store.deltaFileURL)
    let corruptReader = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(corruptReader.loadError != nil)
    #expect(throws: BatchOperationLogError.self) {
      try corruptReader.recordIntent(record, now: now)
    }
    #expect(try String(contentsOf: store.deltaFileURL, encoding: .utf8) == corruptPayload)

    // clearAll backs up the corrupt delta sidecar and resets cleanly.
    try corruptReader.clearAll()
    #expect(corruptReader.loadError == nil)
    let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(files.contains { $0.hasPrefix("batch-operation-log-deltas-corrupt-") })
    #expect(!FileManager.default.fileExists(atPath: store.deltaFileURL.path))

    #if canImport(Darwin)
      let backupNames = files.filter { $0.hasPrefix("batch-operation-log-deltas-corrupt-") }
      for name in backupNames {
        let backupURL = tempDir.appendingPathComponent(name)
        let attrs = try FileManager.default.attributesOfItem(atPath: backupURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
      }
    #endif
  }

  @Test("Non-allowlisted resolvedTorrentID is stripped before writing delta WAL")
  func nonAllowlistedResolvedTorrentIDIsSanitized() throws {
    let tempDir = try Self.makeTempDir(scope: "sanitize-tid")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    let item = BatchOperationItem(
      torrentID: BatchOperationSanitizer.makePendingImportTorrentID(),
      status: .requested,
      updatedAt: now
    )
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .importTorrent,
      items: [item]
    )
    try store.recordIntent(record, now: now)

    let secretTID = "https://tracker.example/announce?passkey=deadbeef1234567890"
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [
        item.id: BatchOperationItemUpdate(
          status: .confirmed,
          resolvedTorrentID: TorrentID(secretTID)
        )
      ],
      now: now.addingTimeInterval(1)
    )

    let deltaText = try String(contentsOf: store.deltaFileURL, encoding: .utf8)
    #expect(!deltaText.contains(secretTID))
    #expect(!deltaText.contains("passkey"))

    let relaunched = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(relaunched.loadError == nil, "loadError: \(String(describing: relaunched.loadError))")
    #expect(relaunched.loadAll().first?.items.first?.status == .confirmed)
    #expect(relaunched.loadAll().first?.items.first?.torrentID == item.torrentID)
  }

  @Test("Delta WAL replays retention, replace, clearOlderThan, pruneExpired, and ties exactly")
  func deltaReplayMatchesInMemoryAcrossAllMutations() throws {
    let tempDir = try Self.makeTempDir(scope: "replay-all")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let base = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    // Two records sharing the same createdAt second, exercising tie re-ordering on update.
    let item1 = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 1)), status: .requested)
    let item2 = BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 2)), status: .requested)
    let rec1 = BatchOperationRecord(
      createdAt: base,
      updatedAt: base.addingTimeInterval(1),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [item1]
    )
    let rec2 = BatchOperationRecord(
      createdAt: base,
      updatedAt: base.addingTimeInterval(2),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: [item2]
    )
    try store.recordIntent(rec1, now: base.addingTimeInterval(1))
    try store.recordIntent(rec2, now: base.addingTimeInterval(2))

    // Updating rec1 to a newer updatedAt breaks the createdAt tie in rec1's favor.
    try store.updateItemStatuses(
      recordID: rec1.id,
      updates: [item1.id: BatchOperationItemUpdate(status: .confirmed)],
      now: base.addingTimeInterval(10)
    )
    let afterTie = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterTie.loadError == nil)
    #expect(afterTie.loadAll().map(\.id) == store.loadAll().map(\.id))
    #expect(afterTie.loadAll().first?.id == rec1.id)

    // replaceRecord persists before compaction.
    var replaced = rec2
    replaced.items[0].status = .failed
    replaced.items[0].failureCategory = .rpcRejected
    replaced.updatedAt = base.addingTimeInterval(11)
    try store.replaceRecord(replaced, now: base.addingTimeInterval(11))
    let afterReplace = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterReplace.loadError == nil)
    let loadedRec2 = afterReplace.loadAll().first { $0.id == rec2.id }
    #expect(loadedRec2?.items.first?.status == .failed)
    #expect(loadedRec2?.items.first?.failureCategory == .rpcRejected)

    // Fractional-second clear(olderThan:) must remove T.0 without resurrecting on relaunch.
    let subSecondCutoff = base.addingTimeInterval(0.6)
    let newerRecord = BatchOperationRecord(
      createdAt: base.addingTimeInterval(0.8),
      updatedAt: base.addingTimeInterval(0.8),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .verify,
      items: [BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 3)), status: .confirmed)]
    )
    try store.recordIntent(newerRecord, now: base.addingTimeInterval(12))
    try store.clear(olderThan: subSecondCutoff)
    let afterClear = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterClear.loadError == nil)
    #expect(afterClear.loadAll().map(\.id) == [newerRecord.id])

    // Adding an already-expired record must not reappear on relaunch before compaction.
    let expiredRecord = BatchOperationRecord(
      createdAt: base.addingTimeInterval(-40 * 86_400),
      updatedAt: base.addingTimeInterval(-40 * 86_400),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: [BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 4)), status: .confirmed)]
    )
    try store.recordIntent(expiredRecord, now: base.addingTimeInterval(13))
    let afterExpiredIntent = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterExpiredIntent.loadError == nil)
    #expect(afterExpiredIntent.loadAll().map(\.id) == [newerRecord.id])

    // updateRetentionPolicy and pruneExpired replay accurately before compaction.
    let agedRecord = BatchOperationRecord(
      createdAt: base.addingTimeInterval(2 * 86_400),
      updatedAt: base.addingTimeInterval(2 * 86_400),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .verify,
      items: [BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 5)), status: .confirmed)]
    )
    try store.recordIntent(agedRecord, now: base.addingTimeInterval(2 * 86_400))
    try store.updateRetentionPolicy(
      BatchHistoryRetentionPolicy(maxRecords: 10, maxAgeDays: 1),
      now: base.addingTimeInterval(2 * 86_400)
    )
    let afterPolicy = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterPolicy.loadError == nil)
    #expect(afterPolicy.loadRetentionPolicy().maxAgeDays == 1)
    #expect(afterPolicy.loadAll().map(\.id) == [agedRecord.id])

    // pruneExpired via fractional-second now removes agedRecord consistently across relaunch.
    try store.pruneExpired(now: base.addingTimeInterval(3 * 86_400 + 0.7))
    let afterPrune = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterPrune.loadError == nil)
    #expect(afterPrune.loadAll().isEmpty)

    // updateItemStatuses crossing expiry boundary prunes on relaunch too.
    let expiringItem = BatchOperationItem(
      torrentID: TorrentID(Self.makeHash(seed: 6)),
      status: .requested
    )
    let expiringRec = BatchOperationRecord(
      createdAt: base.addingTimeInterval(3 * 86_400),
      updatedAt: base.addingTimeInterval(3 * 86_400),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [expiringItem]
    )
    let freshItem = BatchOperationItem(
      torrentID: TorrentID(Self.makeHash(seed: 7)),
      status: .requested
    )
    let freshRec = BatchOperationRecord(
      createdAt: base.addingTimeInterval(4 * 86_400 + 10),
      updatedAt: base.addingTimeInterval(4 * 86_400 + 10),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [freshItem]
    )
    try store.recordIntent(expiringRec, now: base.addingTimeInterval(3 * 86_400))
    try store.recordIntent(freshRec, now: base.addingTimeInterval(4 * 86_400 + 10))
    try store.updateItemStatuses(
      recordID: freshRec.id,
      updates: [freshItem.id: BatchOperationItemUpdate(status: .confirmed)],
      now: base.addingTimeInterval(4 * 86_400 + 20)
    )
    let afterExpiryUpdate = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(afterExpiryUpdate.loadError == nil)
    #expect(afterExpiryUpdate.loadAll().map(\.id) == [freshRec.id])
  }

  @Test("Duplicate item IDs in delta update line fail closed without crashing")
  func duplicateItemIDsInDeltaFailClosed() throws {
    let tempDir = try Self.makeTempDir(scope: "dup-ids")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let dupItemID = UUID()
    let dupItem1 = BatchOperationItem(
      id: dupItemID,
      torrentID: TorrentID(Self.makeHash(seed: 1)),
      status: .requested,
      updatedAt: now
    )
    let dupItem2 = BatchOperationItem(
      id: dupItemID,
      torrentID: TorrentID(Self.makeHash(seed: 2)),
      status: .requested,
      updatedAt: now
    )
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .verify,
      items: [dupItem1, dupItem2]
    )
    let store = FileBatchOperationLogStore(fileURL: fileURL)
    try store.recordIntent(record, now: now)

    let badLine =
      #"{"v":1,"q":2,"k":"u","n":"2025-06-15T14:13:21Z","r":""#
      + record.id.uuidString
      + #"","u":[{"i":""#
      + dupItemID.uuidString
      + #"","s":"confirmed"},{"i":""#
      + dupItemID.uuidString
      + #"","s":"failed"}]}"#
      + "\n"
    let existing = try Data(contentsOf: store.deltaFileURL)
    try (existing + Data(badLine.utf8)).write(to: store.deltaFileURL)

    let relaunched = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(relaunched.loadError != nil)
    #expect(relaunched.loadAll().isEmpty)
  }

  @Test("clearAll backs up delta sidecar on corrupt snapshot and stays fail-closed on unlink error")
  func clearAllBacksUpDeltaAndPropagatesRemovalFailure() throws {
    let tempDir = try Self.makeTempDir(scope: "clear-corrupt-snap")
    defer {
      #if canImport(Darwin)
        try? FileManager.default.setAttributes(
          [.posixPermissions: NSNumber(value: 0o700)],
          ofItemAtPath: tempDir.path
        )
      #endif
      try? FileManager.default.removeItem(at: tempDir)
    }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let deltaURL = FileBatchOperationLogStore.deltaFileURL(for: fileURL)

    try Data("{bad snapshot".utf8).write(to: fileURL)
    try Data("{\"v\":1}\n".utf8).write(to: deltaURL)

    let corruptStore = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(corruptStore.loadError != nil)

    try corruptStore.clearAll()
    #expect(corruptStore.loadError == nil)
    let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(files.contains { $0.hasPrefix("batch-operation-log-corrupt-") })
    #expect(files.contains { $0.hasPrefix("batch-operation-log-deltas-corrupt-") })

    #if canImport(Darwin)
      // Simulate failed unlink by making parent dir read-only (skipped when running as root).
      if geteuid() != 0 {
        let profile = Self.makeProfile()
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        try corruptStore.recordIntent(
          BatchOperationRecord(
            createdAt: now,
            serverID: profile.id,
            serverEngine: profile.engine,
            serverConnectionToken: profile.fleetConnectionToken,
            kind: .pause,
            items: [BatchOperationItem(torrentID: TorrentID(Self.makeHash(seed: 9)))]
          ),
          now: now
        )
        let priorRecords = corruptStore.loadAll()
        try FileManager.default.setAttributes(
          [.posixPermissions: NSNumber(value: 0o500)],
          ofItemAtPath: tempDir.path
        )
        #expect(throws: BatchOperationLogError.self) {
          try corruptStore.clearAll()
        }
        try FileManager.default.setAttributes(
          [.posixPermissions: NSNumber(value: 0o700)],
          ofItemAtPath: tempDir.path
        )
        #expect(corruptStore.loadAll() == priorRecords)
      }
    #endif
  }
}
