import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue414RPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  var addCount: Int {
    recordedCalls.filter { $0.method == "torrent-add" }.count
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let fallbackURL = URL(fileURLWithPath: "/transmission/rpc")
    let url = request.url ?? fallbackURL
    let host = url.host ?? ""
    var method = ""
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let m = json["method"] as? String
    {
      method = m
    }
    lock.withLock { calls.append(RecordedCall(host: host, method: method)) }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "download-dir": "/Volumes/PT/Downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "encryption": "required",
            "utp-enabled": true,
            "peer-port": 51413
          }
        }
        """
    case "torrent-get":
      responseJSON = """
        { "result": "success", "arguments": { "torrents": [] } }
        """
    case "torrent-add":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 1,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
              "name": "Sample"
            }
          }
        }
        """
    default:
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    }

    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "sid-test"]
      ) ?? HTTPURLResponse()
    return (Data(responseJSON.utf8), response)
  }
}

private final class Issue414HTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []
  private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  var requestedURLs: [URL] {
    lock.withLock { urls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let url = request.url {
      lock.withLock { urls.append(url) }
    }
    return try handler(request)
  }

  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

private final class Issue414TrashBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  func record(_ url: URL) {
    lock.withLock { items.append(url) }
  }

  var urls: [URL] {
    lock.withLock { items }
  }
}

private final class Issue455RollbackDefaults: UserDefaults, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Any] = [:]
  private var failNextSync = false

  override init?(suiteName: String?) {
    super.init(suiteName: nil)
  }

  func setFailNextSynchronize(_ shouldFail: Bool) {
    lock.withLock { failNextSync = shouldFail }
  }

  override func object(forKey defaultName: String) -> Any? {
    lock.withLock { storage[defaultName] }
  }

  override func set(_ value: Any?, forKey defaultName: String) {
    lock.withLock { storage[defaultName] = value }
  }

  override func removeObject(forKey defaultName: String) {
    lock.withLock { storage[defaultName] = nil }
  }

  override func dictionaryRepresentation() -> [String: Any] {
    lock.withLock { storage }
  }

  override func synchronize() -> Bool {
    lock.withLock {
      if failNextSync {
        failNextSync = false
        return false
      }
      return true
    }
  }
}

@MainActor
@Suite("Issue #414 — Hold unattended imports when tracker profiles are unreadable")
struct Issue414UnreadableTrackerProfilesTests {
  private nonisolated static func makeMinimalTorrentData(
    name: String = "Ubuntu.24.04",
    announce: String = "https://tracker-b.example.org/announce"
  ) -> Data {
    let info =
      "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
      + "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeTempTorrentFile(
    name: String,
    announce: String = "https://tracker-b.example.org/announce"
  ) throws -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue414-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(name).torrent")
    try makeMinimalTorrentData(name: name, announce: announce).write(to: file)
    return (dir, file)
  }

  @Test(
    "RSS auto-add holds magnet and HTTP items when stored tracker profiles are malformed",
    arguments: [true, false]
  )
  func rssAutoAddHoldsWhenTrackerProfilesMalformed(useMagnet: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-rss-bad")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let corrupt = Data("not-valid-tracker-profiles-json".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)

    let link =
      useMagnet
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        + "&amp;tr=https%3A%2F%2Ftracker-b.example.org%2Fannounce"
      : "https://example.org/release.torrent"
    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title><link>\(link)</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      let data = url.path == "/feed" ? Data(xml.utf8) : Self.makeMinimalTorrentData()
      return (data, response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let rpc = Issue414RPCTransport()
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Site B",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.addCount == 0)
    #expect(http.requestedURLs.map(\.path) == ["/feed"])
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)

    let expectedReason = ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription
    #expect(state.rssFeeds[0].lastErrorMessage?.contains(expectedReason) == true)
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message == expectedReason)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
  }

  @Test("RSS auto-add holds when stored tracker profiles have wrong value type")
  func rssAutoAddHoldsWhenTrackerProfilesWrongType() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-rss-type")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    defaults.set("not-data", forKey: AppPersistenceKeys.trackerProfiles)
    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title>
      <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      return (Data(xml.utf8), response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let rpc = Issue414RPCTransport()
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.addCount == 0)
    #expect(defaults.string(forKey: AppPersistenceKeys.trackerProfiles) == "not-data")
  }

  @Test("Watch Folder auto-add holds when stored tracker profiles are malformed")
  func watchFolderHoldsWhenTrackerProfilesMalformed() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-wf-bad")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let corrupt = Data("{bad json".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)

    let (dir, file) = try Self.makeTempTorrentFile(name: "SiteBRelease")
    defer { try? FileManager.default.removeItem(at: dir) }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in trashed.record(url) }
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])

    #expect(rpc.addCount == 0)
    #expect(trashed.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(state.pendingWatchImports.isEmpty)

    let expectedReason = ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message.contains(expectedReason) == true)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
  }

  @Test(
    "Genuinely empty tracker profiles still fall back normally for RSS and Watch Folder",
    arguments: [false, true]
  )
  func emptyTrackerProfilesFallbackNormally(storeEmptyArray: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue414-empty-\(storeEmptyArray)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    if storeEmptyArray {
      defaults.set(Data("[]".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    }

    let (dir, file) = try Self.makeTempTorrentFile(name: "NormalFallback")
    defer { try? FileManager.default.removeItem(at: dir) }

    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title>
      <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      return (Data(xml.utf8), response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http,
      trashFileHandler: { url in trashed.record(url) }
    )
    #expect(!state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let rssResult = await state.pollRSSFeed(id: feed.id)
    #expect(rssResult?.addedCount == 1)
    #expect(rpc.addCount == 1)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )
    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.addCount == 2)
    #expect(trashed.urls == [file.standardizedFileURL])
  }

  private static func makeTempDirectory(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "\(prefix)-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func makeSampleTrackerProfile(serverID: UUID) -> TrackerProfile {
    TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker-b.example.org", matchKind: .exact)],
      serverID: serverID,
      labels: ["pt"]
    )
  }

  private static func makeVerifiedBackupArchive(
    dir: URL,
    trackerProfiles: [TrackerProfile]?,
    password: String = "Recovery-Pass-123!"
  ) throws -> (archiveURL: URL, backupStorage: SettingsBackupStorage) {
    let (backupDefaults, backupSuite) = try TestUserDefaults.makeIsolated(
      scope: "issue455-backup-src"
    )
    defer { TestUserDefaults.cleanup(defaults: backupDefaults, suiteName: backupSuite) }

    let store = PurePTStore(
      userDefaults: backupDefaults,
      credentialStore: InMemoryCredentialStore()
    )
    let server = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    try store.saveProfiles([server])
    store.setSelectedProfileID(server.id)
    if let trackerProfiles {
      try store.saveTrackerProfiles(trackerProfiles)
    }

    let rssFileURL = dir.appendingPathComponent("src-rss.json")
    let rssStore = RSSFeedStore(
      userDefaults: backupDefaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: InMemoryCredentialStore(),
      fileURL: rssFileURL
    )
    let (_, payload) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: store,
      rssFeedStore: rssStore,
      userDefaults: backupDefaults,
      pushSecretStore: nil,
      appVersion: "2.5.0"
    )
    let storage = SettingsBackupStorage(
      directoryURL: dir.appendingPathComponent("backups", isDirectory: true)
    )
    let record = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: password,
      iterations: EncryptedArchiveContainer.minimumPBKDF2Iterations,
      verifyRehearsal: true
    )
    let archiveURL = storage.directoryURL.appendingPathComponent(record.activeFilename)
    return (archiveURL, storage)
  }

  @Test(
    "Malformed tracker profiles stay strict for ordinary saves/captures and recover cleanly"
  )
  func recoverFromMalformedDataPreservesBytesAndClearsHold() async throws {
    let tempDir = try Self.makeTempDirectory(prefix: "PurePT-Issue455-Malformed")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue455-malformed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let sampleTracker = Self.makeSampleTrackerProfile(serverID: serverA.id)
    let password = "Recovery-Pass-123!"
    let (archiveURL, backupStorage) = try Self.makeVerifiedBackupArchive(
      dir: tempDir,
      trackerProfiles: [sampleTracker],
      password: password
    )

    let corrupt = Data("{not-valid-tracker-profiles".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)

    let (watchDir, file) = try Self.makeTempTorrentFile(name: "AfterMalformedRecovery")
    defer { try? FileManager.default.removeItem(at: watchDir) }

    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let rssFileURL = tempDir.appendingPathComponent("live-rss.json")
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: InMemoryCredentialStore(),
      fileURL: rssFileURL
    )
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssFileURL: rssFileURL,
      trashFileHandler: { url in trashed.record(url) },
      backupStorage: backupStorage
    )
    #expect(state.trackerProfilesUnreadable)

    // Strict ordinary save, capture, and default restore preview still fail closed.
    #expect(throws: PurePTStoreError.self) {
      try state.profileStore.saveTrackerProfiles([sampleTracker])
    }
    #expect(state.persistTrackerProfiles([sampleTracker]) != nil)
    #expect(state.trackerProfilesUnreadable)
    #expect(throws: PurePTStoreError.self) {
      _ = try SettingsBackupCaptureService.captureLiveSnapshot(
        profileStore: state.profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        pushSecretStore: nil,
        appVersion: "2.5.0"
      )
    }
    if case .success = await state.previewSettingsRestore(at: archiveURL, password: password) {
      Issue.record("Ordinary previewSettingsRestore must stay strict when data is unreadable.")
    }

    // Invalid replacement fails without touching original bytes or setting a backup copy.
    let invalidReplacement = [
      TrackerProfile(displayName: "", hostRules: [])
    ]
    #expect(state.recoverUnreadableTrackerProfiles(replacingWith: invalidReplacement) != nil)
    #expect(state.trackerProfilesUnreadable)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
    #expect(defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == nil)

    // Unconfirmed/canceled recovery preserves original unreadable data and hold.
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: watchDir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )
    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.addCount == 0)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
    let heldID = try #require(state.heldWatchImports.first?.id)

    // Confirmed recovery preserves exact original bytes, installs replacement, and clears hold.
    #expect(state.recoverUnreadableTrackerProfiles(replacingWith: []) == nil)
    #expect(!state.trackerProfilesUnreadable)
    #expect(state.trackerProfiles.isEmpty)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == corrupt)
    #expect(try state.profileStore.loadTrackerProfilesStrict() == [])

    // Recovery API refuses to run once the store is readable again.
    #expect(throws: PurePTStoreError.self) {
      try state.profileStore.replaceUnreadableTrackerProfiles(with: [sampleTracker])
    }

    _ = await state.retryHeldWatchImport(id: heldID)
    #expect(state.heldWatchImports.isEmpty)
    #expect(rpc.addCount == 1)
    #expect(trashed.urls == [file.standardizedFileURL])
  }

  @Test(
    "Wrong-type tracker profiles recover via settings backup with cancel and rollback safety",
    arguments: [false, true]
  )
  func recoverFromWrongTypePreferenceViaBackupRestore(useDictionary: Bool) async throws {
    let tempDir = try Self.makeTempDirectory(prefix: "PurePT-Issue455-WrongType")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue455-wrongtype-\(useDictionary)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let sampleTracker = Self.makeSampleTrackerProfile(serverID: serverA.id)
    let password = "Recovery-Pass-123!"
    let (archiveURL, backupStorage) = try Self.makeVerifiedBackupArchive(
      dir: tempDir,
      trackerProfiles: [sampleTracker],
      password: password
    )
    let (legacyURL, _) = try Self.makeVerifiedBackupArchive(
      dir: tempDir.appendingPathComponent("legacy", isDirectory: true),
      trackerProfiles: nil,
      password: password
    )

    let wrongValue: Any = useDictionary ? ["unexpected": 42, "mode": "corrupt"] : "not-data"
    defaults.set(wrongValue, forKey: AppPersistenceKeys.trackerProfiles)

    let (watchDir, file) = try Self.makeTempTorrentFile(
      name: "AfterWrongTypeRecovery",
      announce: "https://other.example.org/announce"
    )
    defer { try? FileManager.default.removeItem(at: watchDir) }

    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let rssFileURL = tempDir.appendingPathComponent("live-rss.json")
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssFileURL: rssFileURL,
      trashFileHandler: { url in trashed.record(url) },
      backupStorage: backupStorage
    )
    #expect(state.trackerProfilesUnreadable)

    // Strict preview still fails; recovery preview rejects legacy archive without trackers.
    if case .success = await state.previewSettingsRestore(at: archiveURL, password: password) {
      Issue.record("Ordinary previewSettingsRestore must fail on wrong-type tracker profiles.")
    }
    if case .success = await state.previewSettingsRestore(
      at: legacyURL,
      password: password,
      allowUnreadableTrackerProfilesRecovery: true
    ) {
      Issue.record("Recovery preview must reject backups that omit tracker profiles.")
    }
    #expect(defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == nil)

    // Recovery preview succeeds and requires explicit backup replacement.
    let previewResult = await state.previewSettingsRestore(
      at: archiveURL,
      password: password,
      allowUnreadableTrackerProfilesRecovery: true
    )
    let preview = try previewResult.get()
    #expect(preview.liveSnapshot.hasUnreadableTrackerProfiles)
    let ruleDiff = try #require(preview.diffItems.first { $0.id == "policy:hitAndRun" })
    #expect(ruleDiff.status == .conflicting)
    #expect(ruleDiff.availableChoices == [.useBackup])

    // Keeping unreadable local tracker profiles is rejected.
    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview,
        conflictChoices: ["policy:hitAndRun": .keepLocal],
        acknowledgedWeakeningIDs: []
      )
    }

    // Canceling (abandoning the preview) leaves the original wrong-type value and hold intact.
    if useDictionary {
      #expect(
        defaults.object(forKey: AppPersistenceKeys.trackerProfiles) as? [String: AnyHashable]
          == ["unexpected": 42, "mode": "corrupt"]
      )
    } else {
      #expect(defaults.string(forKey: AppPersistenceKeys.trackerProfiles) == "not-data")
    }
    #expect(defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == nil)
    #expect(state.trackerProfilesUnreadable)

    // Prepare conflict choices for all conflicting items in the preview.
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      choices[item.id] = item.availableChoices.contains(.useBackup) ? .useBackup : .keepLocal
    }
    let acks = Set(preview.applicableWarnings(for: choices).map(\.id))

    // A commit failure rolls back the exact original wrong-type preference and backup key.
    struct InjectedRollbackFailure: Error {}
    let failingCommit = await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: acks,
      beforeUserDefaultsWriteHook: { throw InjectedRollbackFailure() }
    )
    if case .success = failingCommit {
      Issue.record("Expected rollback failure when hook throws.")
    }
    #expect(state.trackerProfilesUnreadable)
    #expect(defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == nil)
    if useDictionary {
      #expect(
        defaults.object(forKey: AppPersistenceKeys.trackerProfiles) as? [String: AnyHashable]
          == ["unexpected": 42, "mode": "corrupt"]
      )
    } else {
      #expect(defaults.string(forKey: AppPersistenceKeys.trackerProfiles) == "not-data")
    }

    // Confirmed recovery restore preserves the exact wrong-type value and clears the hold.
    let commitResult = await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: acks
    )
    _ = try commitResult.get()
    #expect(!state.trackerProfilesUnreadable)
    #expect(state.trackerProfiles.count == 1)
    #expect(state.trackerProfiles.first?.displayName == "Site B")
    if useDictionary {
      #expect(
        defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup)
          as? [String: AnyHashable] == ["unexpected": 42, "mode": "corrupt"]
      )
    } else {
      #expect(
        defaults.string(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == "not-data"
      )
    }
    #expect(try state.profileStore.loadTrackerProfilesStrict()?.count == 1)

    state.releaseRestoredConnectionsHold()
    state.releaseRestoredWatchFolderHold()
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: watchDir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )
    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.addCount == 1)
    #expect(trashed.urls == [file.standardizedFileURL])
  }

  enum WrongNumericPreference: String, CaseIterable, Sendable {
    case int64Max
    case doubleNaN
    case doubleInfinity
  }

  @Test(
    "Wrong-type numeric tracker profiles recover with exact post-write rollback fidelity",
    arguments: WrongNumericPreference.allCases
  )
  func recoverFromWrongTypeNumericPreferenceWithPostWriteRollback(
    kind: WrongNumericPreference
  ) async throws {
    let tempDir = try Self.makeTempDirectory(prefix: "PurePT-Issue455-Numeric")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let defaults = try #require(Issue455RollbackDefaults(suiteName: nil))
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let sampleTracker = Self.makeSampleTrackerProfile(serverID: serverA.id)
    let password = "Recovery-Pass-123!"
    let (archiveURL, backupStorage) = try Self.makeVerifiedBackupArchive(
      dir: tempDir,
      trackerProfiles: [sampleTracker],
      password: password
    )

    let rawNumeric: NSNumber
    switch kind {
    case .int64Max:
      rawNumeric = NSNumber(value: Int64.max)
    case .doubleNaN:
      rawNumeric = NSNumber(value: Double.nan)
    case .doubleInfinity:
      rawNumeric = NSNumber(value: Double.infinity)
    }
    defaults.set(rawNumeric, forKey: AppPersistenceKeys.trackerProfiles)

    let rpc = Issue414RPCTransport()
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssFileURL: tempDir.appendingPathComponent("live-rss.json"),
      backupStorage: backupStorage
    )
    #expect(state.trackerProfilesUnreadable)

    let preview = try await state.previewSettingsRestore(
      at: archiveURL,
      password: password,
      allowUnreadableTrackerProfilesRecovery: true
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      choices[item.id] = item.availableChoices.contains(.useBackup) ? .useBackup : .keepLocal
    }
    let acks = Set(preview.applicableWarnings(for: choices).map(\.id))

    // Fail synchronize() AFTER replaceUnreadableTrackerProfiles has written both keys.
    defaults.setFailNextSynchronize(true)
    let failedCommit = await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: acks
    )
    if case .success = failedCommit {
      Issue.record("Expected commitSettingsRestore to fail and roll back on synchronize failure.")
    }
    #expect(state.trackerProfilesUnreadable)
    #expect(defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) == nil)
    let rolledBack = try #require(
      defaults.object(forKey: AppPersistenceKeys.trackerProfiles) as? NSNumber
    )
    switch kind {
    case .int64Max:
      #expect(rolledBack.int64Value == Int64.max)
      #expect(CFNumberIsFloatType(rolledBack) == false)
    case .doubleNaN:
      #expect(rolledBack.doubleValue.isNaN)
    case .doubleInfinity:
      #expect(rolledBack.doubleValue == .infinity)
    }

    // Subsequent confirmed commit succeeds, preserves exact numeric value, and clears hold.
    _ = try await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: acks
    ).get()
    #expect(!state.trackerProfilesUnreadable)
    #expect(state.trackerProfiles.count == 1)
    let preserved = try #require(
      defaults.object(forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup) as? NSNumber
    )
    switch kind {
    case .int64Max:
      #expect(preserved.int64Value == Int64.max)
      #expect(CFNumberIsFloatType(preserved) == false)
    case .doubleNaN:
      #expect(preserved.doubleValue.isNaN)
    case .doubleInfinity:
      #expect(preserved.doubleValue == .infinity)
    }
  }
}
