import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #581 Share Extension Parse Once")
struct Issue581ShareExtensionParseOnceTests {
  // MARK: - Fixtures

  private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var mainThreadFlags: [Bool] = []

    func record(isMainThread: Bool) {
      lock.withLock {
        count += 1
        mainThreadFlags.append(isMainThread)
      }
    }

    var value: Int {
      lock.withLock { count }
    }

    var allOffMainThread: Bool {
      lock.withLock { !mainThreadFlags.isEmpty && mainThreadFlags.allSatisfy { !$0 } }
    }
  }

  private final class ParseGate: @unchecked Sendable {
    private let enteredStream: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    init() {
      let (stream, continuation) = AsyncStream<Void>.makeStream()
      self.enteredStream = stream
      self.enteredContinuation = continuation
    }

    func enterAndWait(timeout: TimeInterval = 30) {
      enteredContinuation.yield()
      enteredContinuation.finish()
      _ = releaseSemaphore.wait(timeout: .now() + timeout)
    }

    func waitUntilEntered(timeout: TimeInterval = 30) async -> Bool {
      await withTaskGroup(of: Bool.self) { group in
        group.addTask { [enteredStream] in
          var iterator = enteredStream.makeAsyncIterator()
          return await iterator.next() != nil
        }
        group.addTask {
          try? await Task.sleep(for: .seconds(timeout))
          return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
      }
    }

    func release() {
      enteredContinuation.finish()
      releaseSemaphore.signal()
    }
  }

  private static func bencodeString(_ value: String) -> Data {
    let utf8 = Data(value.utf8)
    return Data("\(utf8.count):".utf8) + utf8
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func makeLargeMultiFileTorrentData(
    fileCount: Int = 20_000,
    name: String = "Large-MultiFile-Fixture",
    announce: String = "https://pt.example.org/announce.php?passkey=SECRET_581"
  ) -> Data {
    var data = Data()
    data.reserveCapacity(fileCount * 64 + 1024)
    data.append(Data("d8:announce".utf8))
    data.append(bencodeString(announce))
    data.append(Data("4:info".utf8))
    data.append(Data("d5:filesl".utf8))
    for index in 0..<fileCount {
      data.append(Data("d6:lengthi16384e4:pathl".utf8))
      data.append(bencodeString("f\(index).bin"))
      data.append(Data("ee".utf8))
    }
    data.append(Data("e4:name".utf8))
    data.append(bencodeString(name))
    data.append(Data("12:piece length".utf8))
    data.append(bencodeInt(16_384))
    data.append(Data("6:pieces".utf8))
    let piecesLength = fileCount * 20
    data.append(Data("\(piecesLength):".utf8))
    data.append(Data(repeating: 0x61, count: piecesLength))
    data.append(Data("7:privatei1eee".utf8))
    return data
  }

  private static func makeSampleTransaction(id: UInt64 = 581) -> MobileProTransactionRecord {
    MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: id,
      originalTransactionID: id,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
    )
  }

  private struct StubProClient: MobileProStoreClient {
    let transaction = Issue581ShareExtensionParseOnceTests.makeSampleTransaction()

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

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "stub-581", rotationCount: 0)
    private(set) var sessionCalls = 0
    private let sessionConfig: SessionConfig

    init(profile: ServerProfile) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        rpcVersion: 17,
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
    func getSession() async throws -> SessionConfig {
      sessionCalls += 1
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
    func getCategories() async throws -> [TorrentCategory] { [] }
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
      throw TransmissionRPCError.invalidArgument("unused")
    }
    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      throw TransmissionRPCError.invalidArgument("unused")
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

  private static func makeFixtureDefaults() throws -> (UserDefaults, String) {
    let suite = "com.purept.tests.issue581.\(UUID().uuidString)"
    return try CoreTestUserDefaults.makeIsolated(scope: suite)
  }

  private static func makeShareEnv(
    servers: [ServerProfile],
    selectedID: UUID
  ) throws -> (
    defaults: UserDefaults,
    suite: String,
    stateMirror: MobileShareExtensionSharedStateMirror,
    entitlementMirror: MobileProEntitlementMirror,
    credentials: InMemoryCredentialStore
  ) {
    let (defaults, suite) = try makeFixtureDefaults()
    let box = UserDefaultsBox(defaults, suiteName: suite)
    let stateMirror = MobileShareExtensionSharedStateMirror(defaultsBox: box)
    let entitlementMirror = MobileProEntitlementMirror(defaultsBox: box)
    let credentials = InMemoryCredentialStore()
    for server in servers where !server.password.isEmpty {
      try credentials.savePassword(server.password, for: server.id)
    }
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: servers.map {
          MobileShareServerRecord(from: $0, hasStoredPassword: !$0.password.isEmpty)
        },
        selectedServerID: selectedID,
        ptSafeModeEnabled: true
      )
    )
    entitlementMirror.saveSnapshot(
      MobileProEntitlementSnapshot(
        productID: MobileProProductCatalog.productID,
        status: .pro(
          MobileProUnlockRecord(
            productID: MobileProProductCatalog.productID,
            transactionID: 581,
            originalTransactionID: 581,
            purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
          )
        ),
        lastVerifiedAt: Date(timeIntervalSince1970: 1_760_000_000)
      )
    )
    return (defaults, suite, stateMirror, entitlementMirror, credentials)
  }

  private static func makeTempFile(data: Data, name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTIssue581Tests", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("\(UUID().uuidString)-\(name).torrent")
    try data.write(to: url)
    return url
  }

  // MARK: - Tests

  @Test("20,000-file fixture parses once across extraction, load, switch, and retry")
  @MainActor
  func testLargeMultiFileFixtureParsesOnce() async throws {
    let data = Self.makeLargeMultiFileTorrentData(fileCount: 20_000)
    let extractorCounter = LockedCounter()
    let extracted = MobileShareInputExtractor.extractPrepared(
      from: MobileShareLoadBatch(candidates: [.torrentData(data, suggestedName: "huge.torrent")]),
      parser: { input, maxBytes in
        extractorCounter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )
    guard case .resolved(let prepared, let ownedTempFiles) = extracted else {
      Issue.record("Expected resolved prepared torrent")
      return
    }
    #expect(extractorCounter.value == 1)
    #expect(ownedTempFiles.isEmpty)
    #expect(prepared.metadata?.fileCount == 20_000)

    // Re-extracting a preparedTorrent must not invoke the parser again.
    let reextractCounter = LockedCounter()
    let reextracted = MobileShareInputExtractor.extractPrepared(
      from: MobileShareLoadBatch(candidates: [.preparedTorrent(prepared)]),
      parser: { input, maxBytes in
        reextractCounter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )
    guard case .resolved(let reextractedPrepared, _) = reextracted else {
      Issue.record("Expected resolved prepared torrent on second pass")
      return
    }
    #expect(reextractCounter.value == 0)
    #expect(reextractedPrepared.infoHash == prepared.infoHash)

    // Coordinator receiving raw .torrentData parses exactly once off the main thread.
    let serverA = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, password: "AlphaPassword581",
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Beta", host: "beta.local", port: 9091, password: "BetaPassword581",
      engine: .transmission
    )
    let env = try Self.makeShareEnv(servers: [serverA, serverB], selectedID: serverA.id)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suite) }

    let coordinatorCounter = LockedCounter()
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: env.stateMirror,
      entitlementMirror: env.entitlementMirror,
      proStoreClient: StubProClient(),
      credentialStore: env.credentials,
      backendFactory: { StubBackend(profile: $0) },
      inputLoader: {
        MobileShareLoadBatch(candidates: [.torrentData(data, suggestedName: "huge.torrent")])
      },
      inputParser: { input, maxBytes in
        coordinatorCounter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )

    await coordinator.load()
    #expect(coordinator.phase == .ready)
    #expect(coordinatorCounter.value == 1)
    #expect(coordinatorCounter.allOffMainThread)

    await coordinator.selectServer(id: serverB.id)
    await coordinator.retryPrepare()
    #expect(coordinatorCounter.value == 1)
    guard case .preview(let preview) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview after server switch and retry")
      return
    }
    #expect(preview.prepared.metadata?.fileCount == 20_000)
  }

  @Test("Coordinator receiving pre-validated metadata performs zero parses")
  @MainActor
  func testPreparedTorrentBatchPerformsZeroParses() async throws {
    let data = Self.makeLargeMultiFileTorrentData(fileCount: 20_000)
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(data))
    let serverA = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, password: "AlphaPassword581",
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Beta", host: "beta.local", port: 9091, password: "BetaPassword581",
      engine: .transmission
    )
    let env = try Self.makeShareEnv(servers: [serverA, serverB], selectedID: serverA.id)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suite) }

    let counter = LockedCounter()
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: env.stateMirror,
      entitlementMirror: env.entitlementMirror,
      proStoreClient: StubProClient(),
      credentialStore: env.credentials,
      backendFactory: { StubBackend(profile: $0) },
      inputLoader: {
        MobileShareLoadBatch(candidates: [.preparedTorrent(prepared)])
      },
      inputParser: { input, maxBytes in
        counter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )

    await coordinator.load()
    await coordinator.selectServer(id: serverB.id)
    await coordinator.retryPrepare()
    #expect(counter.value == 0)
    guard case .preview(let preview) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview state")
      return
    }
    #expect(preview.prepared.infoHash == prepared.infoHash)
  }

  @Test("preparePreview(prepared:) never decodes or re-parses metainfoBase64")
  func testPreparePreviewDoesNotReparseMetainfo() async throws {
    let raw = Self.makeLargeMultiFileTorrentData(fileCount: 8, name: "Release AlphaSecret581")
    let parsed = try MobileTorrentImporter.parseInput(.torrentData(raw))
    let metadata = try #require(parsed.metadata)
    let metadataWithoutBase64 = TorrentFileMetadata(
      sourceURL: metadata.sourceURL,
      name: metadata.name,
      totalSize: metadata.totalSize,
      fileCount: metadata.fileCount,
      files: metadata.files,
      announceURL: metadata.announceURL,
      trackerHost: metadata.trackerHost,
      isPrivate: metadata.isPrivate,
      torrentFileBytes: metadata.torrentFileBytes,
      metainfoBase64: "",
      pieceLength: metadata.pieceLength,
      pieceCount: metadata.pieceCount,
      source: metadata.source,
      comment: metadata.comment,
      createdBy: metadata.createdBy,
      infoHash: metadata.infoHash,
      hybridInfoHashV2: metadata.hybridInfoHashV2,
      hasKnownFileLayout: metadata.hasKnownFileLayout,
      filePathsIncludeRoot: metadata.filePathsIncludeRoot,
      trackerHosts: metadata.trackerHosts
    )
    let prepared = MobileImportPreparedSource(
      source: .torrentFile(metadataWithoutBase64),
      metadata: metadataWithoutBase64,
      magnetURI: nil,
      infoHash: parsed.infoHash,
      displayName: metadataWithoutBase64.name,
      temporaryFileURLs: [],
      supportsFileSelection: true,
      supportsFilePriorities: true,
      magnetPendingMetadataNotice: nil,
      paddingExcludedCount: 0
    )
    let server = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, password: "AlphaSecret581",
      engine: .transmission
    )
    let preview = try await MobileTorrentImporter.preparePreview(
      prepared: prepared,
      using: StubBackend(profile: server),
      safetyGuard: MobileSafetyGuard(
        ptSafeModeEnabled: true,
        hitAndRunPolicy: HitAndRunPolicy(),
        purchaseState: .pro
      )
    )
    #expect(preview.prepared.metadata?.fileCount == 8)
    #expect(!preview.prepared.displayName.contains("AlphaSecret581"))
    #expect(preview.prepared.displayName.contains("REDACTED"))
  }

  @Test("Server-specific redaction updates across switches and credential rotation retries")
  @MainActor
  func testServerSpecificRedactionOnSwitchAndRetry() async throws {
    let raw = Self.makeLargeMultiFileTorrentData(fileCount: 4, name: "Movie AlphaSecret581 Cut")
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(raw))
    let serverA = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, password: "AlphaSecret581",
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Beta", host: "beta.local", port: 9091, password: "BetaSecret581",
      engine: .transmission
    )
    let env = try Self.makeShareEnv(servers: [serverA, serverB], selectedID: serverA.id)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suite) }

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: env.stateMirror,
      entitlementMirror: env.entitlementMirror,
      proStoreClient: StubProClient(),
      credentialStore: env.credentials,
      backendFactory: { StubBackend(profile: $0) },
      inputLoader: {
        MobileShareLoadBatch(candidates: [.preparedTorrent(prepared)])
      }
    )

    await coordinator.load()
    guard case .preview(let previewA) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview on Server A")
      return
    }
    #expect(!previewA.prepared.displayName.contains("AlphaSecret581"))
    #expect(previewA.prepared.displayName.contains("REDACTED"))

    await coordinator.selectServer(id: serverB.id)
    guard case .preview(let previewB) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview on Server B")
      return
    }
    #expect(previewB.prepared.displayName == "Movie AlphaSecret581 Cut")

    // Rotate Server B password to match a token in the torrent title and retry.
    try env.credentials.savePassword("Movie", for: serverB.id)
    await coordinator.retryPrepare()
    guard case .preview(let retriedB) = coordinator.importCoordinator?.state else {
      Issue.record("Expected preview after credential rotation retry")
      return
    }
    #expect(!retriedB.prepared.displayName.contains("Movie"))
    #expect(retriedB.prepared.displayName.contains("REDACTED"))
    #expect(retriedB.prepared.displayName.contains("AlphaSecret581"))
  }

  @Test("Magnet display name redaction updates when switching servers")
  @MainActor
  func testMagnetRedactionOnServerSwitch() async throws {
    let hash = String(repeating: "c", count: 40)
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Archive%20AlphaMagnetSecret"
    let prepared = try MobileTorrentImporter.parseInput(.magnetURI(magnet))
    let serverA = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, password: "AlphaMagnetSecret",
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Beta", host: "beta.local", port: 9091, password: "BetaMagnetSecret",
      engine: .transmission
    )
    let env = try Self.makeShareEnv(servers: [serverA, serverB], selectedID: serverA.id)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suite) }

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: env.stateMirror,
      entitlementMirror: env.entitlementMirror,
      proStoreClient: StubProClient(),
      credentialStore: env.credentials,
      backendFactory: { StubBackend(profile: $0) },
      inputLoader: {
        MobileShareLoadBatch(candidates: [.preparedTorrent(prepared)])
      }
    )

    await coordinator.load()
    guard case .preview(let previewA) = coordinator.importCoordinator?.state else {
      Issue.record("Expected magnet preview on Server A")
      return
    }
    #expect(!previewA.prepared.displayName.contains("AlphaMagnetSecret"))
    #expect(previewA.prepared.displayName.contains("REDACTED"))

    await coordinator.selectServer(id: serverB.id)
    guard case .preview(let previewB) = coordinator.importCoordinator?.state else {
      Issue.record("Expected magnet preview on Server B")
      return
    }
    #expect(previewB.prepared.displayName == "Archive AlphaMagnetSecret")
  }

  @Test("Prepared torrent enforces size limits, validation, priority, and temp cleanup")
  func testPreparedTorrentSizeLimitsAndTempCleanup() throws {
    let raw = Self.makeLargeMultiFileTorrentData(fileCount: 4)
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(raw))

    let oversized = MobileShareInputExtractor.extractPrepared(
      from: MobileShareLoadBatch(candidates: [.preparedTorrent(prepared)]),
      maxTorrentBytes: raw.count - 1
    )
    guard case .unsupported(.fileTooLarge(let limit)) = oversized else {
      Issue.record("Expected fileTooLarge for oversized preparedTorrent")
      return
    }
    #expect(limit == raw.count - 1)

    let primary = try Self.makeTempFile(data: raw, name: "primary")
    let extra = try Self.makeTempFile(data: raw, name: "extra")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([primary, extra]) }

    let preparedWithTemp = prepared.redacted(secrets: [], temporaryFileURLs: [primary])
    let resolved = MobileShareInputExtractor.extractPrepared(
      from: MobileShareLoadBatch(candidates: [
        .preparedTorrent(preparedWithTemp),
        .torrentFileURL(extra, cleanupTemporaryFile: true),
      ])
    )
    guard case .resolved(let stripped, let ownedTempFiles) = resolved else {
      Issue.record("Expected resolved preparedTorrent with split temp ownership")
      return
    }
    #expect(stripped.temporaryFileURLs.isEmpty)
    #expect(ownedTempFiles == [primary])
    #expect(FileManager.default.fileExists(atPath: primary.path))
    #expect(!FileManager.default.fileExists(atPath: extra.path))
  }

  @Test("Coordinator cancel remains responsive while large attachment parses off the main actor")
  func testCancelResponsivenessDuringOffMainActorParse() async throws {
    let data = Self.makeLargeMultiFileTorrentData(fileCount: 20_000)
    let server = ServerProfile(
      name: "Alpha", host: "alpha.local", port: 9091, engine: .transmission
    )
    let env = try Self.makeShareEnv(servers: [server], selectedID: server.id)
    let stateMirror = env.stateMirror
    let entitlementMirror = env.entitlementMirror
    let credentials = env.credentials
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suite) }

    let gate = ParseGate()
    defer { gate.release() }
    let counter = LockedCounter()
    let backend = StubBackend(profile: server)
    let coordinator = await MainActor.run {
      MobileShareExtensionCoordinator(
        appGroupAccessible: true,
        sharedStateMirror: stateMirror,
        entitlementMirror: entitlementMirror,
        proStoreClient: StubProClient(),
        credentialStore: credentials,
        backendFactory: { _ in backend },
        inputLoader: {
          MobileShareLoadBatch(candidates: [.torrentData(data, suggestedName: "huge.torrent")])
        },
        inputParser: { input, maxBytes in
          counter.record(isMainThread: Thread.isMainThread)
          gate.enterAndWait()
          return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
        }
      )
    }

    let loadTask = Task { @MainActor in
      await coordinator.load()
    }
    guard await gate.waitUntilEntered(timeout: 30) else {
      Issue.record("Timed out waiting for parser to enter barrier")
      loadTask.cancel()
      gate.release()
      await loadTask.value
      return
    }
    #expect(counter.allOffMainThread)

    // Main-actor cancel must return immediately while the detached parse is still blocked.
    await MainActor.run {
      coordinator.cancel()
      #expect(coordinator.phase == .loading)
      #expect(coordinator.importCoordinator == nil)
    }

    gate.release()
    await loadTask.value

    #expect(counter.value == 1)
    let finalPhase = await MainActor.run { coordinator.phase }
    let finalImport = await MainActor.run { coordinator.importCoordinator }
    #expect(finalPhase == .loading)
    #expect(finalImport == nil)
    #expect(await backend.sessionCalls == 0)
  }
}
