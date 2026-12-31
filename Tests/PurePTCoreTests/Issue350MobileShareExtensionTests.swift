import Foundation
import Security
import Testing

@testable import PurePTCore

@Suite("Issue #350 Mobile Share Extension Core")
struct Issue350MobileShareExtensionTests {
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

  private static func makeTorrentData(
    name: String = "Ubuntu-24.04-ISO",
    announce: String = "https://pt.example.org/announce.php?passkey=TOP_SECRET_PASSKEY_987654",
    isPrivate: Bool = true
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
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ])
    return bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", info),
    ])
  }

  private static func makeTempTorrentFile(
    data: Data? = nil,
    name: String = "share-fixture"
  ) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTShareTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("\(name).torrent")
    try (data ?? makeTorrentData()).write(to: url, options: .atomic)
    return url
  }

  private static func makeSampleTransaction(
    id: UInt64 = 100,
    revocationDate: Date? = nil
  ) -> MobileProTransactionRecord {
    MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: id,
      originalTransactionID: id,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000),
      revocationDate: revocationDate,
      revocationReason: revocationDate == nil ? nil : .other
    )
  }

  private final class MutableProClient: MobileProStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    private var statusResult: Result<MobileProEntitlementCheckResult, Error>

    init(statusResult: Result<MobileProEntitlementCheckResult, Error>) {
      self.statusResult = statusResult
    }

    func setStatusResult(_ result: Result<MobileProEntitlementCheckResult, Error>) {
      lock.withLock { statusResult = result }
    }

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
      try lock.withLock { statusResult }.get()
    }
    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      try lock.withLock { statusResult }.get()
    }
    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { $0.finish() }
    }
  }

  private struct StubProClient: MobileProStoreClient {
    let statusResult: Result<MobileProEntitlementCheckResult, Error>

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
      try statusResult.get()
    }
    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      try statusResult.get()
    }
    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { $0.finish() }
    }
  }

  private actor RecordingShareBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "share-sess", rotationCount: 0)
    var sessionConfig: SessionConfig
    var addError: Error?
    var sessionError: Error?
    var addDelayNanoseconds: UInt64 = 0
    private(set) var addCallCount = 0
    private(set) var lastAddedDownloadDir: String?
    private(set) var lastAddedPaused: Bool?
    private(set) var lastAddedUnwanted: [Int] = []
    private(set) var lastAddedMagnet: String?
    private(set) var appliedPriorities: [TorrentFilePriority: [Int]] = [:]
    var daemonFiles: [TorrentFile] = []

    init(
      profile: ServerProfile,
      isPTSafe: Bool = true,
      downloadDir: String = "/srv/downloads",
      sessionError: Error? = nil
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionError = sessionError
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    func setSessionError(_ error: Error?) { sessionError = error }
    func setAddError(_ error: Error?) { addError = error }
    func setAddDelay(nanoseconds: UInt64) { addDelayNanoseconds = nanoseconds }
    func setDaemonFiles(_ files: [TorrentFile]) { daemonFiles = files }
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
    func setSession(_ updates: SessionUpdate) async throws {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: updates.dhtEnabled ?? sessionConfig.dhtEnabled,
        pexEnabled: updates.pexEnabled ?? sessionConfig.pexEnabled,
        lpdEnabled: updates.lpdEnabled ?? sessionConfig.lpdEnabled
      )
    }
    func enforcePTSafeMode() async throws {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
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
      if let canSubmit, !(await canSubmit()) {
        throw CancellationError()
      }
      addCallCount += 1
      lastAddedDownloadDir = downloadDir
      lastAddedPaused = paused
      lastAddedUnwanted = filesUnwanted
      if addDelayNanoseconds > 0 {
        try await Task.sleep(nanoseconds: addDelayNanoseconds)
      }
      if let addError { throw addError }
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
      lastAddedDownloadDir = downloadDir
      lastAddedPaused = paused
      lastAddedMagnet = filenameOrMagnet
      if addDelayNanoseconds > 0 {
        try await Task.sleep(nanoseconds: addDelayNanoseconds)
      }
      if let addError { throw addError }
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

  // MARK: - Input Extraction Tests

  @Test("Input extractor resolves .torrent file URL and cleans unused duplicate temp files")
  func testExtractTorrentFilePrioritizedAndCleansExtras() throws {
    let primary = try Self.makeTempTorrentFile(name: "primary")
    let extra = try Self.makeTempTorrentFile(name: "extra")
    defer {
      MobileImportTempFileCleaner.removeTemporaryFiles([primary, extra])
    }

    let batch = MobileShareLoadBatch(candidates: [
      .text("https://tracker.example.org/details.php?id=1&passkey=LEAKME"),
      .torrentFileURL(primary, cleanupTemporaryFile: true),
      .torrentFileURL(extra, cleanupTemporaryFile: true),
    ])

    let result = MobileShareInputExtractor.extract(from: batch)
    guard case .resolved(let input, let ownedTempFiles) = result else {
      Issue.record("Expected resolved torrent file input")
      return
    }
    #expect(input == .torrentFile(primary, cleanupTemporaryFile: false))
    #expect(ownedTempFiles == [primary])
    #expect(FileManager.default.fileExists(atPath: primary.path))
    #expect(!FileManager.default.fileExists(atPath: extra.path))
  }

  @Test("Input extractor parses magnet URL and embedded magnet text")
  func testExtractMagnetURLAndText() throws {
    let hash = String(repeating: "a", count: 40)
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Fedora%20ISO"
    let url = try #require(URL(string: magnet))

    if case .resolved(let input, let tempFiles) = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [.url(url)])
    ) {
      #expect(input == .magnetURI(magnet))
      #expect(tempFiles.isEmpty)
    } else {
      Issue.record("Expected magnet URL extraction")
    }

    let textBatch = MobileShareLoadBatch(candidates: [
      .text("Check out this release: \(magnet) (freeleech)")
    ])
    if case .resolved(let input, _) = MobileShareInputExtractor.extract(from: textBatch) {
      #expect(input == .magnetURI(magnet))
    } else {
      Issue.record("Expected embedded magnet extraction from text")
    }

    let leadingWithNewline = MobileShareLoadBatch(candidates: [
      .text("\(magnet)\nFreeleech release note!")
    ])
    if case .resolved(let input, _) = MobileShareInputExtractor.extract(from: leadingWithNewline) {
      #expect(input == .magnetURI(magnet))
    } else {
      Issue.record("Expected leading magnet extraction stopping at newline")
    }
  }

  @Test("Input extractor rejects web URLs without leaking passkey, query, or path")
  func testRejectWebURLRedactsPasskey() throws {
    let url = try #require(
      URL(string: "https://tracker.example.org/download.php?id=42&passkey=SECRET_XYZ_123")
    )
    let result = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [.url(url)])
    )
    guard case .unsupported(let failure) = result else {
      Issue.record("Expected unsupported web URL failure")
      return
    }
    #expect(failure == .unsupportedWebURL(host: "tracker.example.org"))
    let message = failure.errorDescription ?? ""
    #expect(message.contains("tracker.example.org"))
    #expect(!message.contains("SECRET_XYZ_123"))
    #expect(!message.contains("download.php"))
    #expect(!message.contains("passkey"))
  }

  @Test("Input extractor rejects corrupt, oversized, invalid magnet, and empty inputs")
  func testInvalidInputsAndTempCleanup() throws {
    let corruptURL = try Self.makeTempTorrentFile(data: Data("not-bencode".utf8), name: "corrupt")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([corruptURL]) }

    let corruptResult = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [
        .torrentFileURL(corruptURL, cleanupTemporaryFile: true)
      ])
    )
    if case .unsupported(.invalidTorrentFile) = corruptResult {
      #expect(!FileManager.default.fileExists(atPath: corruptURL.path))
    } else {
      Issue.record("Expected invalidTorrentFile failure and temp cleanup")
    }

    let oversizedData = Data(repeating: 0x41, count: 128)
    let oversizedResult = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [
        .torrentData(oversizedData, suggestedName: "huge.torrent")
      ]),
      maxTorrentBytes: 64
    )
    if case .unsupported(.fileTooLarge(let maxBytes)) = oversizedResult {
      #expect(maxBytes == 64)
    } else {
      Issue.record("Expected fileTooLarge failure")
    }

    let badMagnetResult = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [.text("magnet:?xt=urn:btih:NOTHEX")])
    )
    if case .unsupported(.invalidMagnetURI) = badMagnetResult {
      // Expected.
    } else {
      Issue.record("Expected invalidMagnetURI failure")
    }

    let emptyResult = MobileShareInputExtractor.extract(
      from: MobileShareLoadBatch(candidates: [])
    )
    #expect(emptyResult == .unsupported(.empty))
  }

  // MARK: - Shared State & Fail-Closed Decoding

  @Test("Shared state excludes passwords and defaults missing ptSafeModeEnabled to true")
  func testSharedStateAllowlistAndFailClosedDefault() throws {
    let serverID = UUID()
    let profile = ServerProfile(
      id: serverID,
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "user",
      password: "SUPER_SECRET_PASSWORD_456",
      downloadDirPresets: ["/data/movies"],
      engine: .transmission
    )
    let state = MobileShareExtensionSharedState(
      updatedAt: Date(timeIntervalSince1970: 1_760_000_000),
      servers: [MobileShareServerRecord(from: profile)],
      selectedServerID: serverID,
      ptSafeModeEnabled: true
    )
    let encoded = try JSONEncoder().encode(state)
    let jsonText = String(decoding: encoded, as: UTF8.self)
    #expect(!jsonText.contains("SUPER_SECRET_PASSWORD_456"))
    #expect(!jsonText.contains("\"password\""))

    let partialJSON = Data(#"{"servers":[]}"#.utf8)
    let decoded = try JSONDecoder().decode(MobileShareExtensionSharedState.self, from: partialJSON)
    #expect(decoded.ptSafeModeEnabled == true)
    #expect(decoded.isHostStoreUnavailable == false)
  }

  // MARK: - Keychain Migration Tests

  @Test("Keychain migration moves legacy item to shared group and deletes old entry")
  func testKeychainMigrationMovesAndDeletesLegacy() throws {
    let profileID = UUID()
    let secretData = Data("rpc-secret-pw".utf8)
    final class FakeKeychainState: @unchecked Sendable {
      let lock = NSLock()
      var items: [String: Data] = [:]
      var deleteCalls: [String] = []
    }
    let fake = FakeKeychainState()
    fake.items["TEAM123.com.purept.ios"] = secretData

    let ops = KeychainOperations(
      copyMatching: { query, result in
        let dict = query as NSDictionary
        fake.lock.lock()
        defer { fake.lock.unlock() }
        if let group = dict[kSecAttrAccessGroup] as? String {
          guard let data = fake.items[group] else { return errSecItemNotFound }
          result?.pointee = data as CFData
          return errSecSuccess
        }
        if let limit = dict[kSecMatchLimit] as? String,
          limit == (kSecMatchLimitAll as String)
        {
          guard !fake.items.isEmpty else { return errSecItemNotFound }
          let entries: [[String: Any]] = fake.items.keys.sorted().map { group in
            [kSecAttrAccessGroup as String: group]
          }
          result?.pointee = entries as CFArray
          return errSecSuccess
        }
        guard let (group, data) = fake.items.first else { return errSecItemNotFound }
        let found: [String: Any] = [
          kSecAttrAccessGroup as String: group,
          kSecValueData as String: data,
        ]
        result?.pointee = found as CFDictionary
        return errSecSuccess
      },
      update: { query, attrs in
        let dict = query as NSDictionary
        let attrDict = attrs as NSDictionary
        guard let group = dict[kSecAttrAccessGroup] as? String,
          let data = attrDict[kSecValueData] as? Data
        else { return errSecItemNotFound }
        fake.lock.lock()
        defer { fake.lock.unlock() }
        guard fake.items[group] != nil else { return errSecItemNotFound }
        fake.items[group] = data
        return errSecSuccess
      },
      add: { attrs, _ in
        let dict = attrs as NSDictionary
        guard let group = dict[kSecAttrAccessGroup] as? String,
          let data = dict[kSecValueData] as? Data
        else { return errSecParam }
        fake.lock.lock()
        defer { fake.lock.unlock() }
        fake.items[group] = data
        return errSecSuccess
      },
      delete: { query in
        let dict = query as NSDictionary
        guard let group = dict[kSecAttrAccessGroup] as? String else { return errSecItemNotFound }
        fake.lock.lock()
        defer { fake.lock.unlock() }
        fake.deleteCalls.append(group)
        fake.items.removeValue(forKey: group)
        return errSecSuccess
      }
    )

    let store = KeychainCredentialStore(operations: ops)
    #expect(store.migratePasswordToSharedAccessGroupIfNeeded(for: profileID))
    #expect(fake.items["TEAM123.com.purept.shared"] == secretData)
    #expect(fake.items["TEAM123.com.purept.ios"] == nil)
    #expect(fake.deleteCalls == ["TEAM123.com.purept.ios"])

    // Re-running on an already-migrated item is a no-op.
    #expect(!store.migratePasswordToSharedAccessGroupIfNeeded(for: profileID))

    // Newer shared entry is never overwritten by a stale legacy copy, and legacy dup is cleaned.
    let newerData = Data("newer-shared-pw".utf8)
    fake.items["TEAM123.com.purept.shared"] = newerData
    fake.items["TEAM123.com.purept.ios"] = Data("stale-legacy-pw".utf8)
    #expect(!store.migratePasswordToSharedAccessGroupIfNeeded(for: profileID))
    #expect(fake.items["TEAM123.com.purept.shared"] == newerData)
    #expect(fake.items["TEAM123.com.purept.ios"] == nil)

    // Custom suffix is honored instead of hardcoded com.purept.shared.
    fake.items.removeAll()
    fake.items["TEAM123.com.custom.ios"] = secretData
    #expect(
      store.migratePasswordToSharedAccessGroupIfNeeded(
        for: profileID,
        targetSuffix: "com.custom.shared"
      )
    )
    #expect(fake.items["TEAM123.com.custom.shared"] == secretData)
    #expect(fake.items["TEAM123.com.custom.ios"] == nil)

    // Legacy cleanup with requireTargetPresent=true preserves sole private item (Personal Team).
    fake.items.removeAll()
    fake.items["TEAM123.com.yourname.purept.ios"] = Data("personal-team-pw".utf8)
    store.cleanupLegacyItems(
      forKey: profileID.uuidString,
      targetSuffix: "com.purept.shared",
      requireTargetPresent: true
    )
    #expect(fake.items["TEAM123.com.yourname.purept.ios"] == Data("personal-team-pw".utf8))

    // When target shared entry is also present, requireTargetPresent=true removes only legacy.
    fake.items["TEAM123.com.purept.shared"] = newerData
    store.cleanupLegacyItems(
      forKey: profileID.uuidString,
      targetSuffix: "com.purept.shared",
      requireTargetPresent: true
    )
    #expect(fake.items["TEAM123.com.purept.shared"] == newerData)
    #expect(fake.items["TEAM123.com.yourname.purept.ios"] == nil)

    // Delete mode (requireTargetPresent=false) removes all legacy entries to prevent resurrection.
    fake.items.removeAll()
    fake.items["TEAM123.com.purept.ios"] = Data("deleted-pw".utf8)
    store.cleanupLegacyItems(
      forKey: profileID.uuidString,
      targetSuffix: "com.purept.shared",
      requireTargetPresent: false
    )
    #expect(fake.items.isEmpty)
  }

  @Test("Keychain migration preserves legacy item when shared entitlement is missing")
  func testKeychainMigrationMissingEntitlementPreservesLegacy() {
    let profileID = UUID()
    let secretData = Data("keep-me".utf8)
    final class State: @unchecked Sendable {
      var legacyExists = true
    }
    let state = State()

    let ops = KeychainOperations(
      copyMatching: { query, result in
        let dict = query as NSDictionary
        if dict[kSecAttrAccessGroup] != nil {
          return errSecMissingEntitlement
        }
        guard state.legacyExists else { return errSecItemNotFound }
        let found: [String: Any] = [
          kSecAttrAccessGroup as String: "TEAM123.com.purept.ios",
          kSecValueData as String: secretData,
        ]
        result?.pointee = found as CFDictionary
        return errSecSuccess
      },
      update: { _, _ in errSecMissingEntitlement },
      add: { _, _ in errSecMissingEntitlement },
      delete: { _ in
        state.legacyExists = false
        return errSecSuccess
      }
    )

    let store = KeychainCredentialStore(operations: ops)
    #expect(!store.migratePasswordToSharedAccessGroupIfNeeded(for: profileID))
    #expect(state.legacyExists)
  }

  // MARK: - Entitlement Gate Tests

  @Test("Entitlement gate handles live, revoked cold host, pending, unverified, and offline")
  func testEntitlementGateMatrix() {
    let unlock = Self.makeSampleTransaction(id: 1).unlockRecord
    let proMirror = MobileProEntitlementSnapshot(status: .pro(unlock), lastVerifiedAt: Date())
    let pendingMirror = MobileProEntitlementSnapshot(
      status: .pendingApproval,
      lastVerifiedAt: Date()
    )
    let revokedRecord = Self.makeSampleTransaction(id: 1, revocationDate: Date())
      .revocationRecord()

    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: .entitled(Self.makeSampleTransaction(id: 1)),
        mirroredSnapshot: nil
      ) == .allowed(unlock)
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: .notEntitled,
        mirroredSnapshot: proMirror
      ) == .blocked(.freeTier)
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: .revoked(revokedRecord),
        mirroredSnapshot: proMirror
      ) == .blocked(.revoked(revokedRecord))
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: .notEntitled,
        mirroredSnapshot: pendingMirror
      ) == .blocked(.pendingApproval)
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: .verificationFailed("bad sig"),
        mirroredSnapshot: proMirror
      ) == .blocked(.verificationFailed("bad sig"))
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: nil,
        mirroredSnapshot: proMirror
      ) == .allowed(unlock)
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: nil,
        mirroredSnapshot: .defaultFree
      ) == .blocked(.freeTier)
    )
    #expect(
      MobileShareExtensionEntitlementGate.evaluate(
        liveResult: nil,
        mirroredSnapshot: nil
      ) == .blocked(.freeTier)
    )

    let freeReason = MobileShareProGateReason.freeTier
    #expect(freeReason.manualImportGuidance.contains("PurePT"))
  }

  // MARK: - Coordinator Integration Tests

  @Test("Free and revoked users are blocked with zero RPC calls")
  @MainActor
  func testFreeAndRevokedBlockRPC() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-free")
    defer { cleanup() }

    let server = ServerProfile(name: "NAS", host: "nas.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id
      )
    )
    let backend = RecordingShareBackend(profile: server)

    let freeCoordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(statusResult: .success(.notEntitled)),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )
    await freeCoordinator.load()
    #expect(freeCoordinator.phase == .proRequired(.freeTier))
    #expect(await backend.addCallCount == 0)

    let revoked = Self.makeSampleTransaction(id: 5, revocationDate: Date()).revocationRecord()
    entMirror.saveSnapshot(
      MobileProEntitlementSnapshot(
        status: .pro(Self.makeSampleTransaction(id: 5).unlockRecord),
        lastVerifiedAt: Date()
      )
    )
    let revokedCoordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(statusResult: .success(.revoked(revoked))),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )
    await revokedCoordinator.load()
    #expect(revokedCoordinator.phase == .proRequired(.revoked(revoked)))
    #expect(entMirror.loadSnapshot()?.isVerifiedRevocation == true)
    #expect(await backend.addCallCount == 0)
  }

  @Test("Torrent preview redacts passkeys, supports file selection, and submits once")
  @MainActor
  func testTorrentSubmitRedactedAndDuplicateTapSuppressed() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-submit")
    defer { cleanup() }

    let server = ServerProfile(
      name: "Primary TR",
      host: "tr.example.com",
      port: 9091,
      useHTTPS: true,
      username: "admin",
      downloadDirPresets: ["/data/isos"],
      engine: .transmission
    )
    let credentials = InMemoryCredentialStore(initialPasswords: [server.id: "SECRET_PW"])
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: true
      )
    )

    let torrentURL = try Self.makeTempTorrentFile(name: "share-submit")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([torrentURL]) }
    let parsedMetadata = try TorrentFileParser.parse(url: torrentURL)

    let backend = RecordingShareBackend(profile: server, isPTSafe: true, downloadDir: "/srv/def")
    await backend.setAddDelay(nanoseconds: 50_000_000)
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
      proStoreClient: StubProClient(
        statusResult: .success(.entitled(Self.makeSampleTransaction()))),
      credentialStore: credentials,
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentFileURL(torrentURL, cleanupTemporaryFile: true)
        ])
      }
    )

    await coordinator.load()
    #expect(coordinator.phase == .ready)
    let importCoord = try #require(coordinator.importCoordinator)
    guard case .preview(let preview) = importCoord.state else {
      Issue.record("Expected preview state")
      return
    }
    #expect(preview.safetyReport.entryPoint == .shareImport)
    #expect(preview.safetyReport.preview.trackerHosts == ["pt.example.org"])
    #expect(
      preview.safetyReport.preview.redactedAnnounceURLs.allSatisfy {
        !$0.contains("TOP_SECRET_PASSKEY_987654")
      }
    )

    var selection = preview.fileSelection
    selection.setWanted(false, for: 0)
    selection.setPriority(.high, for: 1)
    importCoord.updateFileSelection(selection)
    importCoord.updateDestinationDir("/data/isos")

    async let first = coordinator.submit()
    async let second = coordinator.submit()
    let (r1, r2) = await (first, second)
    let outcomes = [r1, r2].compactMap { $0 }
    #expect(outcomes.count == 1)
    #expect(await backend.addCallCount == 1)
    #expect(await backend.lastAddedDownloadDir == "/data/isos")
    #expect(await backend.lastAddedUnwanted == [0])
    #expect(await backend.appliedPriorities[.high] == [1])
    #expect(coordinator.isCompleted)
    #expect(!FileManager.default.fileExists(atPath: torrentURL.path))
  }

  @Test("Switching servers preserves shared .torrent temp file and cancellation removes it")
  @MainActor
  func testServerSwitchPreservesTempFileUntilCancel() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-switch")
    defer { cleanup() }

    let serverTR = ServerProfile(name: "TR", host: "tr.local", port: 9091, engine: .transmission)
    let serverQB = ServerProfile(name: "QB", host: "qb.local", port: 8080, engine: .qbittorrent)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [
          MobileShareServerRecord(from: serverTR),
          MobileShareServerRecord(from: serverQB),
        ],
        selectedServerID: serverTR.id
      )
    )
    let trBackend = RecordingShareBackend(profile: serverTR, isPTSafe: true)
    let qbBackend = RecordingShareBackend(profile: serverQB, isPTSafe: true)

    let torrentURL = try Self.makeTempTorrentFile(name: "switch-keep")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([torrentURL]) }

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(
        statusResult: .success(.entitled(Self.makeSampleTransaction()))),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in
        profile.id == serverTR.id ? trBackend : qbBackend
      },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentFileURL(torrentURL, cleanupTemporaryFile: true)
        ])
      }
    )

    await coordinator.load()
    #expect(coordinator.selectedServer?.id == serverTR.id)
    #expect(FileManager.default.fileExists(atPath: torrentURL.path))

    await coordinator.selectServer(id: serverQB.id)
    #expect(coordinator.selectedServer?.id == serverQB.id)
    #expect(FileManager.default.fileExists(atPath: torrentURL.path))

    if case .preview(let preview) = coordinator.importCoordinator?.state {
      #expect(preview.safetyReport.engine == .qbittorrent)
    } else {
      Issue.record("Expected preview for switched qBittorrent server")
    }

    coordinator.cancel()
    #expect(!FileManager.default.fileExists(atPath: torrentURL.path))
    #expect(await trBackend.addCallCount == 0)
    #expect(await qbBackend.addCallCount == 0)
  }

  @Test("Magnet share handles unavailable metadata and offline retry cleanly")
  @MainActor
  func testMagnetOfflineAndRetry() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-offline")
    defer { cleanup() }

    let server = ServerProfile(name: "Box", host: "box.local", port: 8080, engine: .qbittorrent)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id,
        ptSafeModeEnabled: true
      )
    )
    let backend = RecordingShareBackend(
      profile: server,
      isPTSafe: true,
      downloadDir: "/srv/qb",
      sessionError: URLError(.notConnectedToInternet)
    )
    let hash = String(repeating: "c", count: 40)
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Debian%20Netinst"

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(
        statusResult: .success(.entitled(Self.makeSampleTransaction()))),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [.text(magnet)])
      }
    )

    await coordinator.load()
    if case .preview(let offlinePreview) = coordinator.importCoordinator?.state {
      #expect(!offlinePreview.safetyReport.ptSafeAssessment.isVerified)
      #expect(!offlinePreview.startImmediately)
      #expect(offlinePreview.prepared.magnetPendingMetadataNotice != nil)
    } else {
      Issue.record("Expected offline magnet preview")
    }

    await backend.setSessionError(nil)
    await coordinator.retryPrepare()
    if case .preview(let onlinePreview) = coordinator.importCoordinator?.state {
      #expect(onlinePreview.safetyReport.ptSafeAssessment.isVerified)
      #expect(onlinePreview.destinationDir == "/srv/qb")
    } else {
      Issue.record("Expected online magnet preview after retry")
    }

    let outcome = await coordinator.submit()
    if case .added = outcome {
      #expect(await backend.lastAddedMagnet == magnet)
    } else {
      Issue.record("Expected magnet add success")
    }
  }

  @Test("Deinit cleans up owned temporary file on abrupt termination")
  @MainActor
  func testDeinitCleansUpTempFile() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-deinit")
    defer { cleanup() }

    let server = ServerProfile(name: "Box", host: "box.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id
      )
    )
    let backend = RecordingShareBackend(profile: server)
    let torrentURL = try Self.makeTempTorrentFile(name: "abrupt-exit")

    do {
      let coordinator = MobileShareExtensionCoordinator(
        appGroupAccessible: true,
        sharedStateMirror: stateMirror,
        entitlementMirror: entMirror,
        proStoreClient: StubProClient(
          statusResult: .success(.entitled(Self.makeSampleTransaction()))
        ),
        credentialStore: InMemoryCredentialStore(),
        backendFactory: { _ in backend },
        inputLoader: {
          MobileShareLoadBatch(candidates: [
            .torrentFileURL(torrentURL, cleanupTemporaryFile: true)
          ])
        }
      )
      await coordinator.load()
      #expect(FileManager.default.fileExists(atPath: torrentURL.path))
    }

    #expect(!FileManager.default.fileExists(atPath: torrentURL.path))
  }

  @Test("Missing expected Keychain credential fails closed instead of sending empty password")
  @MainActor
  func testMissingStoredPasswordFailsClosed() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-missing-pw")
    defer { cleanup() }

    let server = ServerProfile(name: "Auth TR", host: "tr.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server, hasStoredPassword: true)],
        selectedServerID: server.id
      )
    )
    let backend = RecordingShareBackend(profile: server)
    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(
        statusResult: .success(.entitled(Self.makeSampleTransaction()))),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentData(Self.makeTorrentData(), suggestedName: "ubuntu.torrent")
        ])
      }
    )

    await coordinator.load()
    if case .configurationUnavailable(.credentialsUnavailable) = coordinator.phase {
      #expect(coordinator.availableServers.isEmpty)
      #expect(coordinator.credentialFailedServers.count == 1)
    } else {
      Issue.record("Expected credentialsUnavailable, got \(coordinator.phase)")
    }
    #expect(await backend.addCallCount == 0)
  }

  @Test("Corrupt shared state reports hostStoreUnavailable instead of noServersConfigured")
  @MainActor
  func testCorruptSharedStateReportsHostStoreUnavailable() async throws {
    let (defaults, suite) = try CoreTestUserDefaults.makeIsolated(scope: "issue350-corrupt-state")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    defaults.set(Data("{not-json".utf8), forKey: AppPersistenceKeys.mobileShareExtensionState)
    let box = UserDefaultsBox(defaults, suiteName: suite)
    let stateMirror = MobileShareExtensionSharedStateMirror(defaultsBox: box)
    let entMirror = MobileProEntitlementMirror(defaultsBox: box)
    let dummyServer = ServerProfile(name: "Dummy", host: "127.0.0.1", port: 9091)

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: StubProClient(
        statusResult: .success(.entitled(Self.makeSampleTransaction()))),
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in RecordingShareBackend(profile: dummyServer) },
      inputLoader: { MobileShareLoadBatch(candidates: []) }
    )

    await coordinator.load()
    #expect(coordinator.phase == .configurationUnavailable(.hostStoreUnavailable))
  }

  @Test("Revocation between load and submit blocks RPC dispatch and transitions to proRequired")
  @MainActor
  func testRevocationBeforeSubmitBlocksRPC() async throws {
    let (stateMirror, entMirror, cleanup) = try Self.makeMirrors(scope: "issue350-mid-revoke")
    defer { cleanup() }

    let server = ServerProfile(name: "Box", host: "box.local", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id
      )
    )
    let backend = RecordingShareBackend(profile: server)
    let proClient = MutableProClient(
      statusResult: .success(.entitled(Self.makeSampleTransaction(id: 42)))
    )
    let torrentURL = try Self.makeTempTorrentFile(name: "mid-revoke")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([torrentURL]) }

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: proClient,
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { _ in backend },
      inputLoader: {
        MobileShareLoadBatch(candidates: [
          .torrentFileURL(torrentURL, cleanupTemporaryFile: true)
        ])
      }
    )

    await coordinator.load()
    #expect(coordinator.phase == .ready)

    let revoked = Self.makeSampleTransaction(id: 42, revocationDate: Date()).revocationRecord()
    proClient.setStatusResult(.success(.revoked(revoked)))

    let outcome = await coordinator.submit()
    #expect(outcome == nil)
    #expect(coordinator.phase == .proRequired(.revoked(revoked)))
    #expect(entMirror.loadSnapshot()?.isVerifiedRevocation == true)
    #expect(await backend.addCallCount == 0)
    #expect(!FileManager.default.fileExists(atPath: torrentURL.path))
  }
}
