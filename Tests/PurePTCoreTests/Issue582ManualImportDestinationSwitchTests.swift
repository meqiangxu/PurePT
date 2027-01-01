import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #582 Manual Import Destination Switch")
struct Issue582ManualImportDestinationSwitchTests {
  // MARK: - Helpers

  private static func bencodeString(_ value: String) -> Data {
    let utf8 = Data(value.utf8)
    return Data("\(utf8.count):".utf8) + utf8
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func bencodeList(_ items: [Data]) -> Data {
    var data = Data("l".utf8)
    for item in items { data.append(item) }
    data.append(Data("e".utf8))
    return data
  }

  private static func bencodeDict(_ entries: [(String, Data)]) -> Data {
    var data = Data("d".utf8)
    for (key, value) in entries.sorted(by: { $0.0 < $1.0 }) {
      data.append(bencodeString(key))
      data.append(value)
    }
    data.append(Data("e".utf8))
    return data
  }

  private static func makeTorrentData(
    name: String = "Alpha-Release",
    announce: String = "https://pt.example.org/announce.php?passkey=SECRET_582"
  ) -> (data: Data, infoHash: String) {
    let files = bencodeList([
      bencodeDict([
        ("length", bencodeInt(1024)),
        ("path", bencodeList([bencodeString("notes.txt")])),
      ]),
      bencodeDict([
        ("length", bencodeInt(4096)),
        ("path", bencodeList([bencodeString("movie.mkv")])),
      ]),
      bencodeDict([
        ("length", bencodeInt(2048)),
        ("path", bencodeList([bencodeString("sample.mkv")])),
      ]),
      bencodeDict([
        ("attr", bencodeString("p")),
        ("length", bencodeInt(512)),
        ("path", bencodeList([bencodeString(".pad"), bencodeString("512")])),
      ]),
    ])
    let info = bencodeDict([
      ("files", files),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(16384)),
      ("pieces", bencodeString(String(repeating: "p", count: 20))),
      ("private", bencodeInt(1)),
    ])
    let data = bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", info),
    ])
    let parsed = try? TorrentFileParser.parse(data: data, requirePayload: true)
    return (data, parsed?.infoHash ?? "")
  }

  private static func makeTempTorrentFile(data: Data, name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTIssue582-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("\(name).torrent")
    try data.write(to: url, options: .atomic)
    return url
  }

  private static func makeServer(
    name: String,
    host: String,
    engine: EngineKind,
    presets: [String] = []
  ) -> SavedServerState {
    let profile = ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: engine == .transmission ? 9091 : 8080,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      password: "pw-\(name)",
      downloadDirPresets: presets,
      engine: engine
    )
    return SavedServerState(
      profile: profile,
      hasStoredPassword: true,
      redactedEndpoint: "https://\(host)"
    )
  }

  private actor Gate {
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var didEnter = false
    private var didRelease = false

    func enterAndWait() async {
      didEnter = true
      let waiters = enteredWaiters
      enteredWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
      if didRelease { return }
      await withCheckedContinuation { continuation in
        if didRelease {
          continuation.resume()
        } else {
          releaseWaiters.append(continuation)
        }
      }
    }

    func waitUntilEntered() async {
      if didEnter { return }
      await withCheckedContinuation { continuation in
        if didEnter {
          continuation.resume()
        } else {
          enteredWaiters.append(continuation)
        }
      }
    }

    func release() {
      didRelease = true
      let waiters = releaseWaiters
      releaseWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
    }
  }

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "sess-582", rotationCount: 0)
    var sessionConfig: SessionConfig
    var categories: [TorrentCategory]
    var torrents: [Torrent]
    var sessionGate: Gate?
    var failEnforcePTSafe: Bool
    private(set) var sessionCallCount = 0
    private(set) var addCallCount = 0
    private(set) var lastAddedUnwanted: [Int] = []
    private(set) var lastAddedPaused: Bool?

    init(
      profile: ServerProfile,
      isPTSafe: Bool,
      downloadDir: String,
      supportsLabels: Bool = true,
      categories: [TorrentCategory] = [],
      torrents: [Torrent] = [],
      sessionGate: Gate? = nil,
      failEnforcePTSafe: Bool = false
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.categories = categories
      self.torrents = torrents
      self.sessionGate = sessionGate
      self.failEnforcePTSafe = failEnforcePTSafe
      let version =
        profile.engine == .transmission
        ? (supportsLabels ? "4.0.6" : "2.94")
        : "5.0.0"
      self.sessionConfig = SessionConfig(
        version: version,
        rpcVersion: profile.engine == .transmission ? (supportsLabels ? 17 : 15) : 0,
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func getSession() async throws -> SessionConfig {
      sessionCallCount += 1
      if let sessionGate {
        await sessionGate.enterAndWait()
      }
      return sessionConfig
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }

    func setSession(_ updates: SessionUpdate) async throws {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        rpcVersion: sessionConfig.rpcVersion,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: updates.dhtEnabled ?? sessionConfig.dhtEnabled,
        pexEnabled: updates.pexEnabled ?? sessionConfig.pexEnabled,
        lpdEnabled: updates.lpdEnabled ?? sessionConfig.lpdEnabled
      )
    }

    func enforcePTSafeMode() async throws {
      if failEnforcePTSafe {
        throw TransmissionRPCError.networkError("PT Safe Mode enforcement denied")
      }
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        rpcVersion: sessionConfig.rpcVersion,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func getSessionStats() async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: torrents.count,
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

    func getCategories() async throws -> [TorrentCategory] {
      categories
    }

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
      torrents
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

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
      [:]
    }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      if let canSubmit, !(await canSubmit()) {
        throw CancellationError()
      }
      addCallCount += 1
      lastAddedPaused = paused
      lastAddedUnwanted = filesUnwanted
      let data = Data(base64Encoded: metainfoBase64) ?? Data()
      let parsed = try? TorrentFileParser.parse(data: data)
      let hash = parsed?.infoHash ?? String(repeating: "a", count: 40)
      return AddTorrentResult(
        id: TorrentID(validating: hash) ?? .fallback(transmissionID: 1),
        transmissionID: 1,
        name: parsed?.name ?? "Torrent",
        hashString: hash,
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
      if let canSubmit, !(await canSubmit()) {
        throw CancellationError()
      }
      addCallCount += 1
      lastAddedPaused = paused
      let parsed = MagnetLinkParser.parse(filenameOrMagnet)
      let hash = parsed?.infoHash ?? String(repeating: "b", count: 40)
      return AddTorrentResult(
        id: TorrentID(validating: hash) ?? .fallback(transmissionID: 2),
        transmissionID: 2,
        name: parsed?.name ?? "Magnet",
        hashString: hash,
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
    func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws
    {}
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

  private static func makeMatchingTorrent(hash: String, name: String) -> Torrent {
    Torrent(
      id: TorrentID(validating: hash) ?? .fallback(transmissionID: 9),
      transmissionID: 9,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 7168,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 7168,
      downloadedEver: 7168,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/srv/b/movies",
      addedDate: 1_750_000_000,
      labels: [],
      hashString: hash
    )
  }

  private static func makeCoordinatorFactory(
    backends: [UUID: StubBackend],
    rules: [MobileAutoCategoryRule] = [],
    ptSafeModeEnabled: Bool = true
  ) -> @MainActor (ServerProfile) -> MobileTorrentImportCoordinator {
    { target in
      MobileTorrentImportCoordinator(
        backendFactory: { profile in
          backends[profile.id] ?? StubBackend(profile: target, isPTSafe: true, downloadDir: "/tmp")
        },
        safetyGuardProvider: {
          MobileSafetyGuard(
            ptSafeModeEnabled: ptSafeModeEnabled,
            hitAndRunPolicy: HitAndRunPolicy(),
            purchaseState: .pro
          )
        },
        autoCategoryRulesProvider: { rules },
        enableAutoClassificationProvider: { !rules.isEmpty }
      )
    }
  }

  // MARK: - Tests

  @Test("Temp .torrent survives A -> B -> A, preserves compatible choices, and cleans on dismiss")
  @MainActor
  func testTempTorrentSwitchRoundTripAndCleanup() async throws {
    let fixture = Self.makeTorrentData(name: "RoundTrip-Movie")
    let tempURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-roundtrip")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([tempURL]) }

    let serverA = Self.makeServer(
      name: "NAS-A",
      host: "a.example",
      engine: .transmission,
      presets: ["/srv/a/movies"]
    )
    let serverB = Self.makeServer(
      name: "Box-B",
      host: "b.example",
      engine: .qbittorrent,
      presets: ["/srv/b/movies"]
    )
    let backendA = StubBackend(
      profile: serverA.profile,
      isPTSafe: true,
      downloadDir: "/srv/a/default",
      supportsLabels: true
    )
    let backendB = StubBackend(
      profile: serverB.profile,
      isPTSafe: false,
      downloadDir: "/srv/b/default",
      categories: [TorrentCategory(name: "Movies", savePath: "/srv/b/cat-movies")],
      torrents: [Self.makeMatchingTorrent(hash: fixture.infoHash, name: "RoundTrip-Movie")],
      failEnforcePTSafe: true
    )
    let rules = [
      MobileAutoCategoryRule(
        name: "PT Rule",
        serverID: serverB.id,
        trackerHost: "pt.example.org",
        category: "Movies",
        labels: ["rule-label"],
        directoryPreset: "/srv/b/movies"
      )
    ]
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [serverA.id: backendA, serverB.id: backendB],
      rules: rules
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator,
      livePresetsProvider: { id in
        id == serverA.id ? serverA.profile.downloadDirPresets : serverB.profile.downloadDirPresets
      }
    )

    // Prepare on A.
    await session.prepareInput(.torrentFile(tempURL, cleanupTemporaryFile: true))
    #expect(FileManager.default.fileExists(atPath: tempURL.path))
    guard case .preview(let previewA1) = session.coordinator.state else {
      Issue.record("Expected preview on server A")
      return
    }
    #expect(previewA1.safetyReport.serverName == "NAS-A")
    #expect(previewA1.safetyReport.engine == .transmission)
    #expect(previewA1.safetyReport.ptSafeAssessment.isVerified)
    #expect(previewA1.existingTaskMatch == nil)
    #expect(previewA1.destinationDir == "/srv/a/default")
    #expect(session.destinationText == "/srv/a/default")
    #expect(previewA1.supportedFilePriorities == [.low, .normal, .high])

    // Apply server-specific edits plus user file & paused choices on A.
    session.updateDestinationText("/srv/a/manual")
    session.updateLabelsFromText("manual-a, temp")
    session.updateStartImmediately(false)
    session.setFileWanted(false, for: 2)
    session.setFilePriority(.low, for: 0)
    session.setFilePriority(.high, for: 1)

    // Switch A -> B (qBittorrent, unsafe, duplicate present, no .low priority).
    await session.switchDestination(to: serverB)?.value
    #expect(FileManager.default.fileExists(atPath: tempURL.path))
    guard case .preview(let previewB) = session.coordinator.state else {
      Issue.record("Expected preview on server B")
      return
    }
    #expect(previewB.safetyReport.serverName == "Box-B")
    #expect(previewB.safetyReport.engine == .qbittorrent)
    #expect(!previewB.safetyReport.ptSafeAssessment.isVerified)
    #expect(previewB.existingTaskMatch != nil)
    #expect(previewB.destinationDir == "/srv/b/movies")
    #expect(session.destinationText == "/srv/b/movies")
    #expect(previewB.selectedCategory == "Movies")
    #expect(previewB.selectedLabels == ["rule-label"])
    #expect(session.labelsText == "rule-label")
    #expect(!previewB.startImmediately)
    #expect(previewB.supportedFilePriorities == [.normal, .high])
    #expect(previewB.fileSelection.wantedIndices == [0, 1])
    #expect(previewB.fileSelection.priority(for: 0) == .normal)
    #expect(previewB.fileSelection.priority(for: 1) == .high)

    // Mutating an unrelated file on B must not wipe the preserved .low preference on file 0.
    session.setFileWanted(false, for: 1)
    session.setFileWanted(true, for: 1)

    // Switch B -> A (Transmission, safe, no duplicate, .low restored).
    await session.switchDestination(to: serverA)?.value
    #expect(FileManager.default.fileExists(atPath: tempURL.path))
    guard case .preview(let previewA2) = session.coordinator.state else {
      Issue.record("Expected preview after returning to server A")
      return
    }
    #expect(previewA2.safetyReport.serverName == "NAS-A")
    #expect(previewA2.safetyReport.engine == .transmission)
    #expect(previewA2.safetyReport.ptSafeAssessment.isVerified)
    #expect(previewA2.existingTaskMatch == nil)
    #expect(previewA2.destinationDir == "/srv/a/default")
    #expect(session.destinationText == "/srv/a/default")
    #expect(previewA2.selectedCategory == nil)
    #expect(previewA2.selectedLabels.isEmpty)
    #expect(session.labelsText.isEmpty)
    #expect(!previewA2.startImmediately)
    #expect(previewA2.fileSelection.wantedIndices == [0, 1])
    #expect(previewA2.fileSelection.priority(for: 0) == .low)
    #expect(previewA2.fileSelection.priority(for: 1) == .high)

    // Dismiss deletes the owned temporary file.
    session.dismiss()
    #expect(!FileManager.default.fileExists(atPath: tempURL.path))
    #expect(await backendA.addCallCount == 0)
    #expect(await backendB.addCallCount == 0)
  }

  @Test("Magnet survives A -> B -> A, recomputes checks, and preserves user paused choice")
  @MainActor
  func testMagnetSwitchRoundTrip() async {
    let hash = String(repeating: "d", count: 40)
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Ubuntu-ISO"
    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)
    let backendA = StubBackend(
      profile: serverA.profile,
      isPTSafe: true,
      downloadDir: "/srv/a/dl"
    )
    let backendB = StubBackend(
      profile: serverB.profile,
      isPTSafe: false,
      downloadDir: "/srv/b/dl",
      torrents: [Self.makeMatchingTorrent(hash: hash, name: "Ubuntu-ISO")],
      failEnforcePTSafe: true
    )
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    // Auto-pause on unsafe B must not overwrite default startImmediately on safe A.
    await session.prepareInput(.magnetURI(magnet))
    guard case .preview(let previewA1) = session.coordinator.state else {
      Issue.record("Expected magnet preview on A")
      return
    }
    #expect(previewA1.startImmediately)
    #expect(previewA1.existingTaskMatch == nil)
    #expect(previewA1.destinationDir == "/srv/a/dl")

    await session.switchDestination(to: serverB)?.value
    guard case .preview(let previewB1) = session.coordinator.state else {
      Issue.record("Expected magnet preview on B")
      return
    }
    #expect(!previewB1.startImmediately)
    #expect(!previewB1.safetyReport.ptSafeAssessment.isVerified)
    #expect(previewB1.existingTaskMatch != nil)
    #expect(previewB1.destinationDir == "/srv/b/dl")

    await session.switchDestination(to: serverA)?.value
    guard case .preview(let previewA2) = session.coordinator.state else {
      Issue.record("Expected magnet preview back on A")
      return
    }
    #expect(previewA2.startImmediately)
    #expect(previewA2.existingTaskMatch == nil)
    #expect(previewA2.destinationDir == "/srv/a/dl")

    // Explicit user paused choice persists across A -> B -> A.
    session.updateStartImmediately(false)
    await session.switchDestination(to: serverB)?.value
    await session.switchDestination(to: serverA)?.value
    guard case .preview(let previewA3) = session.coordinator.state else {
      Issue.record("Expected magnet preview after explicit pause round-trip")
      return
    }
    #expect(!previewA3.startImmediately)
    session.dismiss()
    #expect(await backendA.addCallCount == 0)
    #expect(await backendB.addCallCount == 0)
  }

  @Test("Out-of-order A -> B -> A prepares never let stale responses win or delete temp file")
  @MainActor
  func testStalePrepareResponsesCannotWin() async throws {
    let fixture = Self.makeTorrentData(name: "Race-Release")
    let tempURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-race")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([tempURL]) }

    let gateA1 = Gate()
    let gateB = Gate()
    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)

    let backendA1 = StubBackend(
      profile: serverA.profile,
      isPTSafe: true,
      downloadDir: "/srv/a-stale",
      sessionGate: gateA1
    )
    let backendB = StubBackend(
      profile: serverB.profile,
      isPTSafe: true,
      downloadDir: "/srv/b-stale",
      sessionGate: gateB
    )
    let backendA2 = StubBackend(
      profile: serverA.profile,
      isPTSafe: true,
      downloadDir: "/srv/a-fresh"
    )

    let backendSlot = BackendSlot(initial: backendA1)
    let makeCoordinator: @MainActor (ServerProfile) -> MobileTorrentImportCoordinator = { target in
      let chosen = target.id == serverB.id ? backendB : backendSlot.current
      return MobileTorrentImportCoordinator(
        backendFactory: { _ in chosen },
        safetyGuardProvider: {
          MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .pro)
        }
      )
    }

    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    let taskA1 = Task { @MainActor in
      await session.prepareInput(.torrentFile(tempURL, cleanupTemporaryFile: true))
    }
    await gateA1.waitUntilEntered()

    let taskB = session.switchDestination(to: serverB)
    await gateB.waitUntilEntered()
    #expect(FileManager.default.fileExists(atPath: tempURL.path))

    backendSlot.current = backendA2
    let taskA2 = session.switchDestination(to: serverA)
    await taskA2?.value
    #expect(session.destinationText == "/srv/a-fresh")
    #expect(FileManager.default.fileExists(atPath: tempURL.path))

    // Release stale responses after the newest prepare has already completed.
    await gateA1.release()
    await gateB.release()
    await taskA1.value
    await taskB?.value

    #expect(session.selectedServer.id == serverA.id)
    #expect(session.destinationText == "/srv/a-fresh")
    if case .preview(let preview) = session.coordinator.state {
      #expect(preview.destinationDir == "/srv/a-fresh")
      #expect(preview.safetyReport.engine == .transmission)
    } else {
      Issue.record("Expected fresh preview for A2 to remain active")
    }
    #expect(FileManager.default.fileExists(atPath: tempURL.path))

    session.dismiss()
    #expect(!FileManager.default.fileExists(atPath: tempURL.path))
  }

  @Test("Non-owning torrent URL survives switches and is preserved on dismissal")
  @MainActor
  func testNonOwningFilePreservedOnDismiss() async throws {
    let fixture = Self.makeTorrentData(name: "External-File")
    let externalURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-external")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([externalURL]) }

    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [
        serverA.id: StubBackend(profile: serverA.profile, isPTSafe: true, downloadDir: "/a"),
        serverB.id: StubBackend(profile: serverB.profile, isPTSafe: true, downloadDir: "/b"),
      ]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    await session.prepareInput(.torrentFile(externalURL, cleanupTemporaryFile: false))
    await session.switchDestination(to: serverB)?.value
    await session.switchDestination(to: serverA)?.value
    session.dismiss()
    #expect(FileManager.default.fileExists(atPath: externalURL.path))
  }

  @Test("Submit removes owned temp file, blocks later switches, and reset clears preferences")
  @MainActor
  func testSubmitAndResetLifecycle() async throws {
    let fixture = Self.makeTorrentData(name: "Submit-Release")
    let tempURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-submit")
    let resetURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-reset")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([tempURL, resetURL]) }

    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)
    let backendA = StubBackend(profile: serverA.profile, isPTSafe: true, downloadDir: "/a")
    let backendB = StubBackend(profile: serverB.profile, isPTSafe: true, downloadDir: "/b")
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    // Reset cleans up owned temp file and clears preserved user choices.
    await session.prepareInput(.torrentFile(resetURL, cleanupTemporaryFile: true))
    session.updateStartImmediately(false)
    session.setFileWanted(false, for: 2)
    session.reset()
    #expect(!FileManager.default.fileExists(atPath: resetURL.path))
    #expect(session.reusableInput == nil)
    #expect(session.userStartImmediately == nil)
    #expect(session.preferredFileSelection == nil)

    // Prepare, switch to B, submit on B, and confirm cleanup.
    await session.prepareInput(.torrentFile(tempURL, cleanupTemporaryFile: true))
    session.updateStartImmediately(false)
    session.setFileWanted(false, for: 2)
    session.setFilePriority(.low, for: 0)
    await session.switchDestination(to: serverB)?.value
    let submission = await session.submit()
    #expect(submission != nil)
    #expect(!FileManager.default.fileExists(atPath: tempURL.path))
    #expect(session.hasCompletedSubmission)
    #expect(await backendB.addCallCount == 1)
    #expect(await backendB.lastAddedPaused == true)
    #expect(await backendB.lastAddedUnwanted == [2, 3])
    #expect(session.switchDestination(to: serverA) == nil)
    #expect(session.selectedServer.id == serverB.id)
  }

  @Test("Dismissing while copying a picked file deletes the copied temporary file")
  @MainActor
  func testImportPickedFileDismissCleansTempFile() async throws {
    let fixture = Self.makeTorrentData(name: "Copy-Cancel")
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-picked")
    let copiedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-copied")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL, copiedURL]) }

    let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let releaseTimedOut = LockedFlag()
    defer {
      enteredContinuation.finish()
      release.signal()
    }

    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [
        serverA.id: StubBackend(profile: serverA.profile, isPTSafe: true, downloadDir: "/a")
      ]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    let copyTask = session.importPickedFile(.success([pickedURL])) { _ in
      enteredContinuation.yield()
      enteredContinuation.finish()
      if release.wait(timeout: .now() + 60) == .timedOut {
        releaseTimedOut.mark()
      }
      return copiedURL
    }
    try #require(copyTask != nil)
    var iterator = enteredStream.makeAsyncIterator()
    let didEnter = await iterator.next() != nil
    #expect(didEnter)
    #expect(session.isCopyingFile)
    session.dismiss()
    release.signal()
    await copyTask?.value

    #expect(!releaseTimedOut.value, "Timed out waiting for release signal during file copy test")
    #expect(!session.isCopyingFile)
    #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
    #expect(session.reusableInput == nil)
  }

  @Test("discardUnpreparedInput cleans owned temp files and preserves external files")
  @MainActor
  func testDiscardUnpreparedInputOwnership() throws {
    let fixture = Self.makeTorrentData(name: "Discard-Test")
    let ownedFileURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-owned-file")
    let ownedDataURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-owned-data")
    let externalURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue582-ext-keep")
    defer {
      MobileImportTempFileCleaner.removeTemporaryFiles([ownedFileURL, ownedDataURL, externalURL])
    }

    MobileManualImportSession.discardUnpreparedInput(
      .torrentFile(ownedFileURL, cleanupTemporaryFile: true)
    )
    MobileManualImportSession.discardUnpreparedInput(
      .torrentData(fixture.data, sourceName: "x.torrent", temporaryFileURL: ownedDataURL)
    )
    MobileManualImportSession.discardUnpreparedInput(
      .torrentFile(externalURL, cleanupTemporaryFile: false)
    )
    MobileManualImportSession.discardUnpreparedInput(
      .magnetURI("magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))")
    )

    #expect(!FileManager.default.fileExists(atPath: ownedFileURL.path))
    #expect(!FileManager.default.fileExists(atPath: ownedDataURL.path))
    #expect(FileManager.default.fileExists(atPath: externalURL.path))
  }

  private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flagged = false
    func mark() { lock.withLock { flagged = true } }
    var value: Bool { lock.withLock { flagged } }
  }

  private final class BackendSlot: @unchecked Sendable {
    var current: StubBackend
    init(initial: StubBackend) {
      self.current = initial
    }
  }
}
