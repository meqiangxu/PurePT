import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #618 Share Extension Retry Edits After Failed Add")
struct Issue618ShareExtensionRetryEditsTests {
  // MARK: - Fixtures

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

  private static func makeTwoFileTorrentData(
    name: String = "Ubuntu-24.04-ISO",
    announce: String = "https://pt.example.org/announce.php?passkey=TOP_SECRET_PASSKEY_618"
  ) -> Data {
    let files = bencodeList([
      bencodeDict([
        ("length", bencodeInt(1024)),
        ("path", bencodeList([bencodeString("README.txt")])),
      ]),
      bencodeDict([
        ("length", bencodeInt(8192)),
        ("path", bencodeList([bencodeString("ubuntu.iso")])),
      ]),
    ])
    let info = bencodeDict([
      ("files", files),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(16384)),
      ("pieces", bencodeString(String(repeating: "x", count: 20))),
      ("private", bencodeInt(1)),
    ])
    return bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", info),
    ])
  }

  private static func makeSampleTransaction(id: UInt64 = 618) -> MobileProTransactionRecord {
    MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: id,
      originalTransactionID: id,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
    )
  }

  private struct StubProClient: MobileProStoreClient {
    let transaction = Issue618ShareExtensionRetryEditsTests.makeSampleTransaction()

    func loadProduct(productID: String) async throws -> MobileProStoreProduct {
      throw MobileProStoreError.productUnavailable
    }
    func purchase(
      productID: String,
      displayedProduct: MobileProStoreProduct?
    ) async throws -> MobileProPurchaseOutcome {
      .userCancelled
    }
    func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
      .entitled(transaction)
    }
    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      .entitled(transaction)
    }
    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { $0.finish() }
    }
  }

  private actor RecordingRetryBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "retry-618-sess", rotationCount: 0)
    var sessionConfig: SessionConfig
    var sessionError: Error?
    var torrentsError: Error?
    var categories: [TorrentCategory] = []
    private(set) var addCallCount = 0
    private(set) var lastAddedDownloadDir: String?
    private(set) var lastAddedPaused: Bool?
    private(set) var lastAddedUnwanted: [Int] = []
    private(set) var lastAddedLabels: [String] = []
    private(set) var lastAddedCategory: String?

    init(
      profile: ServerProfile,
      isPTSafe: Bool = true,
      downloadDir: String = "/srv/downloads",
      rpcVersion: Int = 17,
      categories: [TorrentCategory] = []
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.categories = categories
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        rpcVersion: rpcVersion,
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    func setTorrentsError(_ error: Error?) { torrentsError = error }
    func setSessionError(_ error: Error?) { sessionError = error }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}
    func getSession() async throws -> SessionConfig {
      if let sessionError { throw sessionError }
      return sessionConfig
    }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }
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
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
    }
    func getCategories() async throws -> [TorrentCategory] { categories }
    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if let torrentsError { throw torrentsError }
      return []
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
      if let canSubmit, !(await canSubmit()) { throw CancellationError() }
      addCallCount += 1
      lastAddedDownloadDir = downloadDir
      lastAddedPaused = paused
      lastAddedLabels = labels
      lastAddedUnwanted = filesUnwanted
      let data = Data(base64Encoded: metainfoBase64) ?? Data()
      let metadata = try? TorrentFileParser.parse(data: data)
      let hash = metadata?.infoHash ?? String(repeating: "a", count: 40)
      return AddTorrentResult(
        id: TorrentID(validating: hash) ?? .fallback(transmissionID: 1),
        transmissionID: 1,
        name: metadata?.name ?? "Torrent",
        hashString: hash,
        isDuplicate: false
      )
    }
    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      category: String?,
      autoManaged: Bool?,
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      lastAddedCategory = category
      return try await addTorrent(
        metainfoBase64: metainfoBase64,
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: filesUnwanted,
        canSubmit: canSubmit
      )
    }
    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      if let canSubmit, !(await canSubmit()) { throw CancellationError() }
      addCallCount += 1
      lastAddedDownloadDir = downloadDir
      lastAddedPaused = paused
      lastAddedLabels = labels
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
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
      lastAddedLabels = labels
    }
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

  private static func makeMirrors(scope: String) throws -> (
    MobileShareExtensionSharedStateMirror,
    MobileProEntitlementMirror,
    () -> Void
  ) {
    let (defaults, suite) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let box = UserDefaultsBox(defaults, suiteName: suite)
    return (
      MobileShareExtensionSharedStateMirror(defaultsBox: box),
      MobileProEntitlementMirror(defaultsBox: box),
      { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    )
  }

  // MARK: - Tests

  @Test("Failed Add preflight retains edits across Retry Connection and submits them")
  @MainActor
  func testFailedAddPreflightRetainsEditsAcrossRetryConnection() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue618-failed-add")
    defer { cleanup() }

    let torrentData = Self.makeTwoFileTorrentData()
    let server = ServerProfile(name: "TR", host: "tr.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: true
      )
    )
    let backend = RecordingRetryBackend(
      profile: server,
      isPTSafe: true,
      downloadDir: "/srv/downloads",
      rpcVersion: 17
    )
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(torrentData, suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    let initialImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let initialPreview) = initialImporter.state else {
      Issue.record("Expected initial online preview")
      return
    }
    #expect(initialPreview.safetyReport.ptSafeAssessment.isVerified)
    #expect(initialPreview.startImmediately)

    var selection = initialPreview.fileSelection
    selection.setWanted(false, for: 1)
    initialImporter.updateFileSelection(selection)
    initialImporter.updateStartImmediately(false)
    initialImporter.updateDestinationDir("/custom")
    initialImporter.updateLabels(["hd", "movie"])

    await backend.setTorrentsError(URLError(.notConnectedToInternet))
    let firstOutcome = await coordinator.submit()
    #expect(firstOutcome == nil)
    #expect(await backend.addCallCount == 0)
    guard case .failed = initialImporter.state else {
      Issue.record("Expected failed state after preflight inventory failure")
      return
    }

    // Reconnect and tap Retry Connection on the failed Add screen.
    await backend.setTorrentsError(nil)
    await coordinator.retryPrepare()
    let retriedImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let retriedPreview) = retriedImporter.state else {
      Issue.record("Expected preview after Retry Connection")
      return
    }
    #expect(!retriedPreview.fileSelection.isWanted(1))
    #expect(retriedPreview.fileSelection.isWanted(0))
    #expect(!retriedPreview.startImmediately)
    #expect(retriedPreview.destinationDir == "/custom")
    #expect(retriedPreview.selectedLabels == ["hd", "movie"])

    let secondOutcome = await coordinator.submit()
    if case .added = secondOutcome {
      // Expected terminal success.
    } else {
      Issue.record("Expected .added on second submit, got \(String(describing: secondOutcome))")
    }
    #expect(coordinator.isCompleted)
    #expect(await backend.addCallCount == 1)
    #expect(await backend.lastAddedDownloadDir == "/custom")
    #expect(await backend.lastAddedPaused == true)
    #expect(await backend.lastAddedUnwanted == [1])
    #expect(await backend.lastAddedLabels == ["hd", "movie"])
  }

  @Test("Failed Add preflight retains qBittorrent category, path, file selection, and paused")
  @MainActor
  func testFailedAddPreflightRetainsCategoryOnQBittorrent() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue618-qbt-category")
    defer { cleanup() }

    let torrentData = Self.makeTwoFileTorrentData()
    let server = ServerProfile(name: "QB", host: "qb.local", port: 8080, engine: .qbittorrent)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: true
      )
    )
    let backend = RecordingRetryBackend(
      profile: server,
      isPTSafe: true,
      downloadDir: "/srv/qbt",
      categories: [TorrentCategory(name: "movies", savePath: "/srv/movies")]
    )
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(torrentData, suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    let initialImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let initialPreview) = initialImporter.state else {
      Issue.record("Expected initial qBittorrent preview")
      return
    }
    var selection = initialPreview.fileSelection
    selection.setWanted(false, for: 1)
    initialImporter.updateFileSelection(selection)
    initialImporter.updateStartImmediately(false)
    initialImporter.updateDestinationDir("/custom/qbt")
    initialImporter.updateCategory("movies")
    initialImporter.updateLabels(["remux"])

    await backend.setTorrentsError(URLError(.notConnectedToInternet))
    #expect(await coordinator.submit() == nil)
    guard case .failed = initialImporter.state else {
      Issue.record("Expected failed state after preflight inventory failure")
      return
    }

    await backend.setTorrentsError(nil)
    await coordinator.retryPrepare()
    let retriedImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let retriedPreview) = retriedImporter.state else {
      Issue.record("Expected preview after Retry Connection")
      return
    }
    #expect(!retriedPreview.fileSelection.isWanted(1))
    #expect(!retriedPreview.startImmediately)
    #expect(retriedPreview.destinationDir == "/custom/qbt")
    #expect(retriedPreview.selectedCategory == "movies")
    #expect(retriedPreview.selectedLabels == ["remux"])

    let secondOutcome = await coordinator.submit()
    if case .added = secondOutcome {
      // Expected terminal success.
    } else {
      Issue.record("Expected .added on second submit, got \(String(describing: secondOutcome))")
    }
    #expect(await backend.lastAddedCategory == "movies")
    #expect(await backend.lastAddedDownloadDir == "/custom/qbt")
    #expect(await backend.lastAddedPaused == true)
    #expect(await backend.lastAddedUnwanted == [1])
    #expect(await backend.lastAddedLabels == ["remux"])
  }

  @Test("Switching server or canceling after failed Add clears retained edits")
  @MainActor
  func testSwitchServerAndCancelClearRetainedEditsAfterFailedAdd() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue618-clear-edits")
    defer { cleanup() }

    let torrentData = Self.makeTwoFileTorrentData()
    let serverA = ServerProfile(name: "A", host: "a.local", port: 9091, engine: .transmission)
    let serverB = ServerProfile(name: "B", host: "b.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: serverA), MobileShareServerRecord(from: serverB)],
        selectedServerID: serverA.id,
        ptSafeModeEnabled: true
      )
    )
    let backendA = RecordingRetryBackend(profile: serverA, downloadDir: "/srv/a")
    let backendB = RecordingRetryBackend(profile: serverB, downloadDir: "/srv/b")
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in profile.id == serverA.id ? backendA : backendB },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(torrentData, suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    let importerA = try #require(coordinator.importCoordinator)
    importerA.updateStartImmediately(false)
    importerA.updateDestinationDir("/custom/a")
    importerA.updateLabels(["keep-me"])

    await backendA.setTorrentsError(URLError(.notConnectedToInternet))
    #expect(await coordinator.submit() == nil)
    guard case .failed = importerA.state else {
      Issue.record("Expected failed state on server A")
      return
    }

    // Switching to server B must not carry server A's edits.
    await coordinator.selectServer(id: serverB.id)
    let importerB = try #require(coordinator.importCoordinator)
    guard case .preview(let previewB) = importerB.state else {
      Issue.record("Expected preview on server B")
      return
    }
    #expect(previewB.startImmediately)
    #expect(previewB.destinationDir == "/srv/b")
    #expect(previewB.selectedLabels.isEmpty)

    // Switching back to server A after reconnect must start clean as well.
    await backendA.setTorrentsError(nil)
    await coordinator.selectServer(id: serverA.id)
    let resetImporterA = try #require(coordinator.importCoordinator)
    guard case .preview(let resetPreviewA) = resetImporterA.state else {
      Issue.record("Expected clean preview on server A")
      return
    }
    #expect(resetPreviewA.startImmediately)
    #expect(resetPreviewA.destinationDir == "/srv/a")
    #expect(resetPreviewA.selectedLabels.isEmpty)

    // Canceling also clears any retained edits.
    resetImporterA.updateDestinationDir("/custom/canceled")
    await backendA.setTorrentsError(URLError(.notConnectedToInternet))
    #expect(await coordinator.submit() == nil)
    coordinator.cancel()
    #expect(coordinator.importCoordinator == nil)
  }
}
