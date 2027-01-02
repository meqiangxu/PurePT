import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #626 Manual Import Selection Performance")
struct Issue626ManualImportSelectionPerfTests {
  // MARK: - Helpers

  private static func appendBencodeString(_ value: String, to data: inout Data) {
    let utf8 = value.utf8
    data.append(contentsOf: "\(utf8.count):".utf8)
    data.append(contentsOf: utf8)
  }

  private static func appendBencodeInt(_ value: Int64, to data: inout Data) {
    data.append(contentsOf: "i\(value)e".utf8)
  }

  private static func makeSmallTorrentData(name: String = "Issue626-Sample") -> Data {
    var data = Data()
    data.append(contentsOf: "d8:announce".utf8)
    appendBencodeString("https://pt.example.org/announce.php", to: &data)
    data.append(contentsOf: "4:infod5:filesl".utf8)
    let files: [(String, Int64, Bool)] = [
      ("alpha.mkv", 4096, false),
      ("beta.srt", 1024, false),
      ("gamma.nfo", 512, false),
      ("pad.bin", 256, true),
    ]
    for (name, length, isPadding) in files {
      data.append(contentsOf: "d".utf8)
      if isPadding {
        data.append(contentsOf: "4:attr1:p".utf8)
      }
      data.append(contentsOf: "6:length".utf8)
      appendBencodeInt(length, to: &data)
      data.append(contentsOf: "4:pathl".utf8)
      appendBencodeString(name, to: &data)
      data.append(contentsOf: "ee".utf8)
    }
    data.append(contentsOf: "e4:name".utf8)
    appendBencodeString(name, to: &data)
    data.append(
      contentsOf: "12:piece lengthi16384e6:pieces20:012345678901234567897:privatei1eee"
        .utf8)
    return data
  }

  private static func makeLargeTorrentData(
    fileCount: Int = 200_000,
    paddingEvery: Int = 50_000
  ) -> Data {
    var data = Data()
    data.reserveCapacity(fileCount * 42 + 256)
    data.append(contentsOf: "d8:announce".utf8)
    appendBencodeString("https://pt.example.org/announce.php", to: &data)
    data.append(contentsOf: "4:infod5:filesl".utf8)
    for index in 0..<fileCount {
      let isPadding = paddingEvery > 0 && (index % paddingEvery == paddingEvery - 1)
      let length = Int64(1024 + (index % 17))
      data.append(contentsOf: "d".utf8)
      if isPadding {
        data.append(contentsOf: "4:attr1:p".utf8)
      }
      data.append(contentsOf: "6:length".utf8)
      appendBencodeInt(length, to: &data)
      data.append(contentsOf: "4:pathl".utf8)
      appendBencodeString("f\(index).bin", to: &data)
      data.append(contentsOf: "ee".utf8)
    }
    data.append(contentsOf: "e4:name".utf8)
    appendBencodeString("Large-Fixture", to: &data)
    data.append(
      contentsOf: "12:piece lengthi268435456e6:pieces20:012345678901234567897:privatei1eee"
        .utf8)
    return data
  }

  private static func measureThreadCPUMilliseconds(_ work: () -> Void) -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    work()
    let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    return Double(end &- start) / 1_000_000.0
  }

  private static func makeServer(
    name: String,
    host: String,
    engine: EngineKind = .transmission
  ) -> SavedServerState {
    let profile = ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: engine == .transmission ? 9091 : 8080,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      password: "pw-\(name)",
      engine: engine
    )
    return SavedServerState(
      profile: profile,
      hasStoredPassword: true,
      redactedEndpoint: "https://\(host)"
    )
  }

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "sess-626", rotationCount: 0)
    var sessionConfig: SessionConfig

    init(profile: ServerProfile) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        rpcVersion: profile.engine == .transmission ? 17 : 0,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func getSession() async throws -> SessionConfig { sessionConfig }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}

    func getSessionStats() async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: 0,
        uploadSpeed: 0,
        cumulativeStats: UsageStats(),
        currentStats: UsageStats()
      )
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      try await getSessionStats()
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }

    func getCategories() async throws -> [TorrentCategory] { [] }
    func portTest() async throws -> Bool { true }

    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      []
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
      AddTorrentResult(
        id: .fallback(transmissionID: 1),
        transmissionID: 1,
        name: "Torrent",
        hashString: String(repeating: "a", count: 40),
        isDuplicate: false
      )
    }

    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: .fallback(transmissionID: 2),
        transmissionID: 2,
        name: "Magnet",
        hashString: String(repeating: "b", count: 40),
        isDuplicate: false
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {}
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

  @MainActor
  private static func makeSession(
    initialServer: SavedServerState,
    backends: [UUID: StubBackend]
  ) -> MobileManualImportSession {
    let factory: (ServerProfile) -> MobileTorrentImportCoordinator = { profile in
      guard let backend = backends[profile.id] else {
        fatalError("Missing stub backend for \(profile.id)")
      }
      return MobileTorrentImportCoordinator(
        backendFactory: { _ in backend },
        safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
      )
    }
    return MobileManualImportSession(
      initialServer: initialServer,
      coordinator: factory(initialServer.profile),
      makeCoordinator: factory
    )
  }

  // MARK: - Correctness Tests

  @Test("Payload index excludes padding and matches exact totals")
  func payloadIndexExcludesPaddingAndTotals() throws {
    let data = Self.makeSmallTorrentData()
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(data))
    let payloadIndex = try #require(prepared.payloadIndex)

    #expect(payloadIndex.payloadFiles.count == 3)
    #expect(payloadIndex.paddingExcludedCount == 1)
    #expect(payloadIndex.payloadIndices == Set([0, 1, 2]))
    #expect(payloadIndex.totalBytes == 4096 + 1024 + 512)
    #expect(prepared.paddingExcludedCount == 1)

    let redacted = prepared.redacted(secrets: ["secret"])
    #expect(redacted.payloadIndex == payloadIndex)
  }

  @Test("Incremental edits keep cached count, bytes, and preferred choices accurate")
  @MainActor
  func incrementalEditsMaintainCachedTotals() async throws {
    let server = Self.makeServer(name: "ServerA", host: "a.example.org")
    let backend = StubBackend(profile: server.profile)
    let session = Self.makeSession(
      initialServer: server,
      backends: [server.id: backend]
    )

    let data = Self.makeSmallTorrentData()
    await session.prepareInput(.torrentData(data))

    guard case .preview(let initial) = session.coordinator.state else {
      Issue.record("Expected preview state")
      return
    }
    #expect(initial.selectedFileCount == 3)
    #expect(initial.selectedBytes == 5632)
    #expect(initial.hasSelectedPayloadFile)

    // Toggle file 1 off, repeat idempotently, then toggle padding index 3 and out-of-range 99.
    session.setFileWanted(false, for: 1)
    session.setFileWanted(false, for: 1)
    session.setFileWanted(false, for: 3)
    session.setFileWanted(true, for: 99)

    guard case .preview(let afterToggle) = session.coordinator.state else {
      Issue.record("Expected preview state after toggle")
      return
    }
    #expect(afterToggle.selectedFileCount == 2)
    #expect(afterToggle.selectedBytes == 4608)
    #expect(afterToggle.fileSelection.wantedIndices == Set([0, 2]))
    #expect(session.preferredFileSelection?.wantedIndices.contains(99) == true)

    // Priority change must not alter count/bytes.
    session.setFilePriority(.high, for: 0)
    session.setFilePriority(.low, for: 3)
    guard case .preview(let afterPriority) = session.coordinator.state else {
      Issue.record("Expected preview state after priority")
      return
    }
    #expect(afterPriority.selectedFileCount == 2)
    #expect(afterPriority.selectedBytes == 4608)
    #expect(afterPriority.fileSelection.priority(for: 0) == .high)
    #expect(afterPriority.fileSelection.priority(for: 3) == .normal)

    // Deselect all and re-select all.
    session.deselectAllFiles()
    guard case .preview(let afterNone) = session.coordinator.state else {
      Issue.record("Expected preview state after deselectAll")
      return
    }
    #expect(afterNone.selectedFileCount == 0)
    #expect(afterNone.selectedBytes == 0)
    #expect(!afterNone.hasSelectedPayloadFile)

    session.selectAllFiles()
    guard case .preview(let afterAll) = session.coordinator.state else {
      Issue.record("Expected preview state after selectAll")
      return
    }
    #expect(afterAll.selectedFileCount == 3)
    #expect(afterAll.selectedBytes == 5632)
    #expect(afterAll.hasSelectedPayloadFile)
    #expect(afterAll.fileSelection.priority(for: 0) == .high)
  }

  @Test("Saturating byte totals fall back safely when total hits Int64.max")
  func saturatingTotalsBoundary() {
    let halfMaxPlus = (Int64.max / 2) + 10
    let files = [
      TorrentParsedFile(index: 0, pathComponents: ["a.bin"], length: halfMaxPlus),
      TorrentParsedFile(index: 1, pathComponents: ["b.bin"], length: halfMaxPlus),
      TorrentParsedFile(index: 2, pathComponents: ["c.bin"], length: 1234),
    ]
    let index = MobileImportPayloadIndex(files: files)
    #expect(index.totalBytes == Int64.max)
    let single = index.totals(for: MobileImportFileSelection(wantedIndices: [2]))
    #expect(single.count == 1)
    #expect(single.bytes == 1234)
    let pair = index.totals(for: MobileImportFileSelection(wantedIndices: [0, 1]))
    #expect(pair.count == 2)
    #expect(pair.bytes == Int64.max)
  }

  @Test("Compatible projection reuses payload indices without including padding")
  func compatibleProjectionReusesPayloadIndices() throws {
    let data = Self.makeSmallTorrentData()
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(data))
    let payloadIndex = try #require(prepared.payloadIndex)
    let selection = MobileImportFileSelection(
      wantedIndices: Set([0, 3, 99]),
      priorities: [0: .high, 2: .low, 3: .high, 99: .low]
    )
    let projected = selection.compatible(
      with: payloadIndex.payloadIndices,
      supportedPriorities: Set([.normal, .high])
    )
    #expect(projected.wantedIndices == Set([0]))
    #expect(projected.priorities == [0: .high])
  }

  @Test("Direct coordinator updateFileSelection is not clobbered by next session edit")
  @MainActor
  func directCoordinatorUpdateIsPreserved() async throws {
    let server = Self.makeServer(name: "ServerDirect", host: "direct.example.org")
    let backend = StubBackend(profile: server.profile)
    let session = Self.makeSession(
      initialServer: server,
      backends: [server.id: backend]
    )

    let data = Self.makeSmallTorrentData()
    await session.prepareInput(.torrentData(data))

    // Mutate coordinator directly, bypassing MobileManualImportSession.
    let directSelection = MobileImportFileSelection(
      wantedIndices: Set([0]),
      priorities: [0: .low]
    )
    session.coordinator.updateFileSelection(directSelection)

    // Subsequent session edit must build on directSelection, not stale projection.
    session.setFileWanted(true, for: 2)
    guard case .preview(let updated) = session.coordinator.state else {
      Issue.record("Expected preview state after direct coordinator update")
      return
    }
    #expect(updated.fileSelection.wantedIndices == Set([0, 2]))
    #expect(updated.fileSelection.priority(for: 0) == .low)
    #expect(updated.selectedFileCount == 2)
    #expect(updated.selectedBytes == 4096 + 512)
    #expect(session.preferredFileSelection?.wantedIndices == Set([0, 2]))
    #expect(session.preferredFileSelection?.priority(for: 0) == .low)
  }

  @Test("Large 200k-file torrent edits avoid full rebuild and rescan CPU overhead")
  @MainActor
  func largeFixtureIncrementalEditPerformance() async throws {
    let fileCount = 200_000
    let data = Self.makeLargeTorrentData(fileCount: fileCount)
    let server = Self.makeServer(name: "PerfServer", host: "perf.example.org")
    let backend = StubBackend(profile: server.profile)
    let session = Self.makeSession(
      initialServer: server,
      backends: [server.id: backend]
    )

    await session.prepareInput(.torrentData(data))
    guard case .preview(let initial) = session.coordinator.state,
      let metadata = initial.prepared.metadata,
      let payloadIndex = initial.prepared.payloadIndex
    else {
      Issue.record("Expected preview with payloadIndex, got: \(session.coordinator.state)")
      return
    }
    #expect(payloadIndex.payloadFiles.count == fileCount - 4)
    #expect(initial.selectedFileCount == fileCount - 4)
    #expect(initial.selectedBytes == payloadIndex.totalBytes)

    // Measure a single legacy full-set rebuild + intersection on the same runner.
    let fullRebuildCPUMs = Self.measureThreadCPUMilliseconds {
      let compatible = initial.fileSelection.compatible(
        with: metadata.files,
        supportedPriorities: initial.supportedFilePriorities
      )
      _ = compatible.selectedFileCount(allFiles: metadata.files)
    }

    // Measure including the very first edit (no warmup exclusion).
    let editIndices = [0, 1, 2, 3, 100, 10_000, 100_000]
    let wantedCPUMs = Self.measureThreadCPUMilliseconds {
      for index in editIndices {
        session.setFileWanted(false, for: index)
      }
    }
    let priorityCPUMs = Self.measureThreadCPUMilliseconds {
      for index in editIndices {
        session.setFilePriority(.high, for: index)
      }
    }

    guard case .preview(let afterEdits) = session.coordinator.state else {
      Issue.record("Expected preview after edits")
      return
    }
    #expect(afterEdits.selectedFileCount == fileCount - 4 - editIndices.count)

    var readCount = 0
    var readBytes: Int64 = 0
    let cachedReadCPUMs = Self.measureThreadCPUMilliseconds {
      for _ in 0..<100 {
        readCount = afterEdits.selectedFileCount
        readBytes = afterEdits.selectedBytes
      }
    }
    #expect(readCount == afterEdits.selectedFileCount)
    #expect(readBytes == afterEdits.selectedBytes)

    let avgWantedMs = wantedCPUMs / Double(editIndices.count)
    let avgPriorityMs = priorityCPUMs / Double(editIndices.count)
    print(
      String(
        format:
          "Issue626 (%d files): rebuild=%.3f ms, avgWanted=%.4f ms, "
          + "avgPriority=%.4f ms, 100xRead=%.4f ms",
        fileCount,
        fullRebuildCPUMs,
        avgWantedMs,
        avgPriorityMs,
        cachedReadCPUMs
      )
    )
    #expect(avgWantedMs < 1.0)
    #expect(avgPriorityMs < 1.0)
    #expect(avgWantedMs < fullRebuildCPUMs / 10.0)
    #expect(avgPriorityMs < fullRebuildCPUMs / 10.0)
    #expect(cachedReadCPUMs < 1.0)
  }
}
