import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #583 Share Extension Retry Edits")
struct Issue583ShareExtensionRetryTests {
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
    announce: String = "https://pt.example.org/announce.php?passkey=TOP_SECRET_PASSKEY_583"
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

  private static func makeSampleTransaction(id: UInt64 = 583) -> MobileProTransactionRecord {
    MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: id,
      originalTransactionID: id,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
    )
  }

  private struct StubProClient: MobileProStoreClient {
    let transaction = Issue583ShareExtensionRetryTests.makeSampleTransaction()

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
    var sessionSyncState = BackendSessionSyncState(sessionID: "retry-sess", rotationCount: 0)
    var sessionConfig: SessionConfig
    var sessionError: Error?
    var daemonFiles: [TorrentFile] = []
    var categories: [TorrentCategory] = []
    var categoriesError: Error?
    private(set) var addCallCount = 0
    private(set) var lastAddedDownloadDir: String?
    private(set) var lastAddedPaused: Bool?
    private(set) var lastAddedUnwanted: [Int] = []
    private(set) var lastAddedLabels: [String] = []
    private(set) var lastAddedCategory: String?
    private(set) var appliedPriorities: [TorrentFilePriority: [Int]] = [:]

    init(
      profile: ServerProfile,
      version: String? = nil,
      isPTSafe: Bool = true,
      downloadDir: String = "/srv/downloads",
      rpcVersion: Int = 17,
      sessionError: Error? = nil,
      categories: [TorrentCategory] = []
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionError = sessionError
      self.categories = categories
      self.sessionConfig = SessionConfig(
        version: version ?? (profile.engine == .transmission ? "4.0.6" : "5.0.0"),
        rpcVersion: rpcVersion,
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    func setSessionError(_ error: Error?) { sessionError = error }
    func setDaemonFiles(_ files: [TorrentFile]) { daemonFiles = files }
    func setCategories(_ items: [TorrentCategory]) { categories = items }
    func setCategoriesError(_ error: Error?) { categoriesError = error }
    func setSessionSafety(isPTSafe: Bool) {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        rpcVersion: sessionConfig.rpcVersion,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }
    func setSessionRPCVersion(_ version: Int) {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        rpcVersion: version,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: sessionConfig.dhtEnabled,
        pexEnabled: sessionConfig.pexEnabled,
        lpdEnabled: sessionConfig.lpdEnabled
      )
    }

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
    func getCategories() async throws -> [TorrentCategory] {
      if let categoriesError { throw categoriesError }
      return categories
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
    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
      guard let id = ids.first else { return [:] }
      return [id: daemonFiles]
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
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
      if !wanted { lastAddedUnwanted = fileIndices }
    }
    func setFilesPriority(
      torrentID: TorrentID,
      fileIndices: [Int],
      priority: TorrentFilePriority
    ) async throws {
      appliedPriorities[priority] = fileIndices
    }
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

  @Test("Two-file offline retry preserves file selection, priority, directory, and paused state")
  @MainActor
  func testTwoFileOfflineRetryPreservesEditsAndSubmitsOptions() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue583-two-file")
    defer { cleanup() }

    let torrentData = Self.makeTwoFileTorrentData()
    let parsedMetadata = try TorrentFileParser.parse(data: torrentData)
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
      rpcVersion: 17,
      sessionError: URLError(.notConnectedToInternet)
    )
    await backend.setDaemonFiles(
      parsedMetadata.files.map {
        TorrentFile(
          name: parsedMetadata.name + "/" + $0.relativePath,
          length: $0.length,
          bytesCompleted: 0
        )
      }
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
    let offlineImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let offlinePreview) = offlineImporter.state else {
      Issue.record("Expected offline preview")
      return
    }
    #expect(!offlinePreview.safetyReport.ptSafeAssessment.isVerified)
    #expect(!offlinePreview.startImmediately)

    var selection = offlinePreview.fileSelection
    selection.setWanted(false, for: 1)
    selection.setPriority(.high, for: 0)
    offlineImporter.updateFileSelection(selection)
    offlineImporter.updateDestinationDir("/custom")
    offlineImporter.updateStartImmediately(false)
    offlineImporter.updateLabels(["linux", "iso"])

    await backend.setSessionError(nil)
    await coordinator.retryPrepare()

    let onlineImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let onlinePreview) = onlineImporter.state else {
      Issue.record("Expected online preview after retry")
      return
    }
    #expect(onlinePreview.safetyReport.ptSafeAssessment.isVerified)
    #expect(onlinePreview.fileSelection.isWanted(0))
    #expect(!onlinePreview.fileSelection.isWanted(1))
    #expect(onlinePreview.fileSelection.priority(for: 0) == .high)
    #expect(onlinePreview.destinationDir == "/custom")
    #expect(onlinePreview.isDestinationOverridden)
    #expect(!onlinePreview.startImmediately)
    #expect(onlinePreview.selectedLabels == ["linux", "iso"])
    #expect(onlineImporter.lastError == nil)

    let outcome = await coordinator.submit()
    guard case .added = outcome else {
      Issue.record("Expected transfer to be added")
      return
    }
    #expect(await backend.addCallCount == 1)
    #expect(await backend.lastAddedDownloadDir == "/custom")
    #expect(await backend.lastAddedUnwanted == [1])
    #expect(await backend.lastAddedPaused == true)
    #expect(await backend.lastAddedLabels == ["linux", "iso"])
    #expect(await backend.appliedPriorities[.high] == [0])
  }

  @Test("Retry revalidates PT Safe Mode and clamps unsafe startImmediately to paused")
  @MainActor
  func testRetryClampsUnsafeStartImmediately() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue583-safety")
    defer { cleanup() }

    let server = ServerProfile(name: "TR", host: "tr.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: false
      )
    )
    let backend = RecordingRetryBackend(
      profile: server,
      isPTSafe: false,
      downloadDir: "/srv/downloads",
      sessionError: URLError(.notConnectedToInternet)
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
          .torrentData(Self.makeTwoFileTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    let offlineImporter = try #require(coordinator.importCoordinator)
    offlineImporter.updateDestinationDir("/custom")
    offlineImporter.updateStartImmediately(true)

    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: true
      )
    )
    await backend.setSessionError(nil)
    await coordinator.retryPrepare()

    guard case .preview(let onlinePreview) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview after retry")
      return
    }
    #expect(onlinePreview.destinationDir == "/custom")
    #expect(!onlinePreview.safetyReport.ptSafeAssessment.isVerified)
    #expect(!onlinePreview.startImmediately)
  }

  @Test("Retry drops unsupported priority on engine change and surfaces compatibility notice")
  @MainActor
  func testRetrySurfacesDroppedPriorityOnEngineChange() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue583-priority")
    defer { cleanup() }

    let serverID = UUID()
    let trServer = ServerProfile(
      id: serverID,
      name: "Box",
      host: "box.local",
      port: 9091,
      engine: .transmission
    )
    let qbServer = ServerProfile(
      id: serverID,
      name: "Box",
      host: "box.local",
      port: 8080,
      engine: .qbittorrent
    )
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: trServer)],
        selectedServerID: serverID,
        ptSafeModeEnabled: true
      )
    )
    let trBackend = RecordingRetryBackend(
      profile: trServer,
      sessionError: URLError(.notConnectedToInternet)
    )
    let qbBackend = RecordingRetryBackend(profile: qbServer, isPTSafe: true, downloadDir: "/srv/qb")

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in
        profile.engine == .transmission ? trBackend : qbBackend
      },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTwoFileTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )

    try await L10n.withLanguageMode(.english) {
      await coordinator.load()
      let offlineImporter = try #require(coordinator.importCoordinator)
      guard case .preview(let offlinePreview) = offlineImporter.state else {
        Issue.record("Expected offline preview")
        return
      }
      var selection = offlinePreview.fileSelection
      selection.setWanted(false, for: 1)
      selection.setPriority(.low, for: 0)
      offlineImporter.updateFileSelection(selection)
      offlineImporter.updateDestinationDir("/custom")
      offlineImporter.updateStartImmediately(false)

      stateMirror.saveState(
        MobileShareExtensionSharedState(
          servers: [MobileShareServerRecord(from: qbServer)],
          selectedServerID: serverID,
          ptSafeModeEnabled: true
        )
      )
      await coordinator.retryPrepare()

      let onlineImporter = try #require(coordinator.importCoordinator)
      guard case .preview(let onlinePreview) = onlineImporter.state else {
        Issue.record("Expected qBittorrent preview after retry")
        return
      }
      #expect(onlinePreview.fileSelection.isWanted(0))
      #expect(!onlinePreview.fileSelection.isWanted(1))
      #expect(onlinePreview.fileSelection.priority(for: 0) == .normal)
      #expect(onlinePreview.destinationDir == "/custom")
      #expect(!onlinePreview.startImmediately)
      let errorText = onlineImporter.lastError?.errorDescription ?? ""
      #expect(errorText.contains("qBittorrent"))
      #expect(errorText.contains("Low"))
    }
  }

  @Test("Retry surfaces unsupported labels, unavailable category, and invalid destination")
  @MainActor
  func testRetrySurfacesIncompatibleValuesWithRedaction() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue583-incompat")
    defer { cleanup() }

    // Unavailable category on qBittorrent (redacting password secret)
    let qbServer = ServerProfile(
      name: "QB",
      host: "qb.local",
      port: 8080,
      username: "admin",
      engine: .qbittorrent
    )
    let qbCreds = InMemoryCredentialStore(initialPasswords: [qbServer.id: "PW_SECRET_583"])
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: qbServer, hasStoredPassword: true)],
        selectedServerID: qbServer.id,
        ptSafeModeEnabled: true
      )
    )
    let qbBackend = RecordingRetryBackend(
      profile: qbServer,
      isPTSafe: true,
      downloadDir: "/srv/qb",
      sessionError: URLError(.notConnectedToInternet),
      categories: [TorrentCategory(name: "Linux", savePath: "/srv/linux")]
    )
    let qbCoordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: qbCreds,
      backendFactory: { _ in qbBackend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTwoFileTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )
    await qbCoordinator.load()
    let qbOffline = try #require(qbCoordinator.importCoordinator)
    qbOffline.updateCategory("removed-PW_SECRET_583")
    await qbBackend.setSessionError(nil)
    await qbCoordinator.retryPrepare()

    let qbOnline = try #require(qbCoordinator.importCoordinator)
    guard case .preview(let qbPreview) = qbOnline.state else {
      Issue.record("Expected editable preview after unavailable category retry")
      return
    }
    #expect(qbPreview.selectedCategory == "removed-PW_SECRET_583")
    guard case .unavailableCategory(let safeCat) = qbOnline.lastError else {
      Issue.record(
        "Expected unavailableCategory error, got \(String(describing: qbOnline.lastError))")
      return
    }
    #expect(!safeCat.contains("PW_SECRET_583"))

    // Unsupported labels on Transmission RPC v15
    let trServer = ServerProfile(name: "TR", host: "tr.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: trServer)],
        selectedServerID: trServer.id,
        ptSafeModeEnabled: true
      )
    )
    let trBackend = RecordingRetryBackend(
      profile: trServer,
      version: "2.94",
      isPTSafe: true,
      rpcVersion: 15,
      sessionError: URLError(.notConnectedToInternet)
    )
    let trCoordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in trBackend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTwoFileTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )
    await trCoordinator.load()
    let trOffline = try #require(trCoordinator.importCoordinator)
    trOffline.updateLabels(["hd"])
    await trBackend.setSessionError(nil)
    await trCoordinator.retryPrepare()

    let trOnline = try #require(trCoordinator.importCoordinator)
    guard case .preview(let trPreview) = trOnline.state else {
      Issue.record("Expected editable preview after unsupported labels retry")
      return
    }
    #expect(trPreview.selectedLabels == ["hd"])
    guard case .labelsUnavailable = trOnline.lastError else {
      Issue.record("Expected labelsUnavailable, got \(String(describing: trOnline.lastError))")
      return
    }

    // Invalid destination keeps preview editable for review alongside unsupported labels.
    try await L10n.withLanguageMode(.english) {
      trOnline.updateDestinationDir("/bad\npath")
      await trCoordinator.retryPrepare()
      let afterBadDir = try #require(trCoordinator.importCoordinator)
      guard case .preview(let badDirPreview) = afterBadDir.state else {
        Issue.record("Expected editable preview instead of failed state for invalid destination")
        return
      }
      #expect(badDirPreview.destinationDir == "/bad\npath")
      #expect(badDirPreview.isDestinationOverridden)
      #expect(badDirPreview.selectedLabels == ["hd"])
      let combined = afterBadDir.lastError?.errorDescription ?? ""
      #expect(combined.contains("invalid characters"))
      #expect(combined.contains("RPC v16+"))
    }
  }

  @Test("Retry preserves unsupported category on engine change and clears edits on server switch")
  @MainActor
  func testRetryUnsupportedCategoryAndResetToDefaultAndSwitch() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue583-cat-switch")
    defer { cleanup() }

    let serverID = UUID()
    let qbServer = ServerProfile(
      id: serverID,
      name: "Box",
      host: "box.local",
      port: 8080,
      downloadDirPresets: ["/preset/isos"],
      engine: .qbittorrent
    )
    let trServer = ServerProfile(
      id: serverID,
      name: "Box",
      host: "box.local",
      port: 9091,
      downloadDirPresets: ["/preset/isos"],
      engine: .transmission
    )
    let otherServer = ServerProfile(
      name: "Other",
      host: "other.local",
      port: 9091,
      engine: .transmission
    )
    let rule = MobileAutoCategoryRule(
      name: "Ubuntu",
      priority: 10,
      trackerHost: "pt.example.org",
      directoryPreset: "/preset/isos"
    )
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [
          MobileShareServerRecord(from: qbServer),
          MobileShareServerRecord(from: otherServer),
        ],
        selectedServerID: serverID,
        ptSafeModeEnabled: true,
        autoCategoryRules: [rule]
      )
    )
    let qbBackend = RecordingRetryBackend(
      profile: qbServer,
      sessionError: URLError(.notConnectedToInternet)
    )
    let trBackend = RecordingRetryBackend(
      profile: trServer,
      isPTSafe: true,
      downloadDir: "/srv/tr"
    )
    let otherBackend = RecordingRetryBackend(
      profile: otherServer,
      isPTSafe: true,
      downloadDir: "/srv/other"
    )

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in
        if profile.id == otherServer.id { return otherBackend }
        return profile.engine == .qbittorrent ? qbBackend : trBackend
      },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTwoFileTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    let offlineImporter = try #require(coordinator.importCoordinator)
    // Explicit reset to default beats auto-category rule preset on retry.
    offlineImporter.updateDestinationDir(nil)
    offlineImporter.updateCategory("Movies")

    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [
          MobileShareServerRecord(from: trServer),
          MobileShareServerRecord(from: otherServer),
        ],
        selectedServerID: serverID,
        ptSafeModeEnabled: true,
        autoCategoryRules: [rule]
      )
    )
    await coordinator.retryPrepare()

    let trImporter = try #require(coordinator.importCoordinator)
    guard case .preview(let trPreview) = trImporter.state else {
      Issue.record("Expected preview after retry")
      return
    }
    #expect(trPreview.isDestinationOverridden)
    #expect(trPreview.destinationDir == nil)
    #expect(trPreview.selectedCategory == "Movies")
    #expect(trImporter.lastError == .unsupportedCategory("Movies"))

    // Switching to another server does not carry over the previous server's edits.
    await coordinator.selectServer(id: otherServer.id)
    guard case .preview(let otherPreview) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview for other server")
      return
    }
    #expect(otherPreview.selectedCategory == nil)
    #expect(otherPreview.destinationDir == "/srv/other")
    #expect(otherPreview.startImmediately)
    #expect(coordinator.importCoordinator?.lastError == nil)
  }
}
