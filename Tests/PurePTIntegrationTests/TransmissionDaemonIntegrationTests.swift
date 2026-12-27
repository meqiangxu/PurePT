import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class InMemoryIntegrationUserDefaults: UserDefaults, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Any] = [:]
  private let suiteName: String

  override init?(suiteName: String?) {
    self.suiteName = suiteName ?? ""
    super.init(suiteName: nil)
  }

  override func object(forKey defaultName: String) -> Any? {
    lock.withLock { storage[defaultName] }
  }

  override func set(_ value: Any?, forKey defaultName: String) {
    lock.withLock {
      if let value {
        storage[defaultName] = value
      } else {
        storage[defaultName] = nil
      }
    }
  }

  override func set(_ value: Bool, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Int, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Double, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Float, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func removeObject(forKey defaultName: String) {
    lock.withLock {
      storage[defaultName] = nil
    }
  }

  override func dictionaryRepresentation() -> [String: Any] {
    lock.withLock { storage }
  }

  override func persistentDomain(forName domainName: String) -> [String: Any]? {
    guard domainName == suiteName else { return nil }
    return lock.withLock { storage }
  }

  override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
    guard domainName == suiteName else { return }
    lock.withLock {
      storage = domain
    }
  }

  override func removePersistentDomain(forName domainName: String) {
    guard domainName == suiteName else { return }
    lock.withLock {
      storage.removeAll()
    }
  }

  override func synchronize() -> Bool {
    true
  }
}

@Suite(
  "Transmission Daemon Integration Tests",
  .serialized,
  .enabled(
    if: IntegrationTestEnvironment.shouldRunIntegrationSuite,
    "Skipping integration tests: transmission-daemon not found (use --require-integration)."
  )
)
struct TransmissionDaemonIntegrationTests {
  @MainActor
  private func makeIsolatedAppState(
    profile: ServerProfile,
    userDefaults: UserDefaults
  ) -> AppState {
    AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: userDefaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier()
    )
  }

  private func makeIsolatedUserDefaults() throws -> (UserDefaults, String) {
    let envPrefix = ProcessInfo.processInfo.environment["PUREPT_TEST_DEFAULTS_PREFIX"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix: String
    if let envPrefix, !envPrefix.isEmpty {
      prefix = envPrefix
    } else {
      prefix = "com.purept.tests.pid-\(ProcessInfo.processInfo.processIdentifier)"
    }
    let suiteName = "\(prefix).integration.\(UUID().uuidString)"
    let defaults = try #require(InMemoryIntegrationUserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
  }

  private func cleanupUserDefaults(defaults: UserDefaults, suiteName: String) {
    defaults.removePersistentDomain(forName: suiteName)
  }

  @Test("409 session-id handshake, Basic Auth rejection, and session-stats")
  func test409HandshakeBasicAuthAndSessionStats() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    var badProfile = harness.profile
    badProfile.password = "wrong-password-for-401"
    let badClient = TransmissionRPCClient(profile: badProfile)

    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await badClient.getSession()
    }

    let client = TransmissionRPCClient(profile: harness.profile)
    let initialSessionID = await client.currentSessionID
    #expect(initialSessionID == nil)

    let config = try await client.getSession()
    let cachedSessionID = await client.currentSessionID
    #expect(cachedSessionID != nil)
    #expect(config.rpcVersion >= 15)
    #expect(config.dhtEnabled)
    #expect(config.pexEnabled)
    #expect(config.lpdEnabled)
    #expect(!config.isPTSafe)
    #expect(config.unsafeProtocols == ["DHT", "PEX", "LPD"])

    let stats = try await client.getSessionStats()
    #expect(stats.torrentCount == 0)
  }

  @Test("AppState enforces PT Safe Mode and executes free-space & port-test preflight RPCs")
  @MainActor
  func testAppStatePTSafeModeEnforcementAndPreflightRPCs() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    #expect(appState.ptSafeModeEnabled)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)

    #expect(appState.connectionState == .connected)
    #expect(appState.sessionConfig?.isPTSafe == true)
    #expect(appState.sessionConfig?.dhtEnabled == false)
    #expect(appState.sessionConfig?.pexEnabled == false)
    #expect(appState.sessionConfig?.lpdEnabled == false)
    #expect(appState.unsafeProtocols.isEmpty)
    #expect(appState.actionNotice?.style == .success)

    let directClient = TransmissionRPCClient(profile: harness.profile)
    let verifiedConfig = try await directClient.getSession()
    #expect(!verifiedConfig.dhtEnabled)
    #expect(!verifiedConfig.pexEnabled)
    #expect(!verifiedConfig.lpdEnabled)
    #expect(verifiedConfig.isPTSafe)

    let freeSpace = try await appState.getFreeSpace(path: harness.downloadDir.path)
    #expect(freeSpace.hasKnownFreeSpace)
    #expect(freeSpace.sizeBytes > 0)
    #expect(freeSpace.hasSufficientSpace(for: 65_536))

    do {
      _ = try await directClient.portTest()
    } catch let error as TransmissionRPCError {
      switch error {
      case .decodingError, .unauthorized, .forbidden, .missingSessionID:
        Issue.record("Unexpected RPC/decoding failure in port-test: \(error)")
      case .rpcError, .networkError, .httpError:
        break
      case .invalidURL, .invalidArgument, .encodingError, .profileChanged,
        .addedTorrentFileSelectionFailed:
        Issue.record("Unexpected client argument or profile error in port-test: \(error)")
      }
    }

    await appState.testPortReachability()
    #expect(appState.portReachability != .unknown)
    #expect(appState.portReachability != .testing)
  }

  @Test(
    "Full torrent lifecycle: add, files/pieces/trackers, passkey redaction, move, turtle, delete")
  @MainActor
  func testTorrentLifecycleFilesLabelsMoveTurtleModeAndDelete() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.connectionState == .connected)
    #expect(appState.sessionConfig?.isPTSafe == true)

    let fixture = TorrentFixtureBuilder.makePrivateMultiFileFixture()
    let metadata = try TorrentFileParser.parse(data: fixture.torrentData)
    #expect(metadata.fileCount == 3)
    #expect(metadata.isPrivate)
    #expect(metadata.totalSize == 65_536)

    let writtenFiles = try fixture.writePayloadFiles(into: harness.downloadDir)
    #expect(writtenFiles.count == 3)
    let originalReadmeURL = harness.downloadDir
      .appendingPathComponent(fixture.name, isDirectory: true)
      .appendingPathComponent("README.nfo")
    #expect(FileManager.default.fileExists(atPath: originalReadmeURL.path))

    let addResult = try await appState.addTorrent(
      metainfoBase64: metadata.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true,
      labels: ["PT-Smoke"],
      filesUnwanted: [2]
    )
    #expect(!addResult.isDuplicate)
    #expect(addResult.transmissionID > 0)
    #expect(!addResult.id.rawValue.isEmpty)
    #expect(addResult.name == fixture.name)
    #expect(!addResult.hashString.isEmpty)

    let addedTorrent = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    #expect(addedTorrent.status == .stopped)
    #expect(addedTorrent.isPrivate)
    #expect(addedTorrent.totalSize == 65_536)
    #expect(addedTorrent.labels == ["PT-Smoke"])
    #expect(addedTorrent.primaryTrackerHost == "tracker.example.invalid")

    let firstTracker = try #require(addedTorrent.trackerStats.first)
    #expect(firstTracker.redactedAnnounceURL.contains("passkey=REDACTED"))
    #expect(!firstTracker.redactedAnnounceURL.contains(fixture.rawPasskey))
    #expect(
      !NotificationEventTracker.redactSensitiveText(firstTracker.announce)
        .contains(fixture.rawPasskey)
    )

    appState.isInspectorPresented = true
    appState.selectSingleTorrent(addResult.id)
    await appState.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: true)

    #expect(appState.selectedTorrentFiles.count == 3)
    #expect(appState.selectedTorrentFileStats.count == 3)
    if appState.selectedTorrentFileStats.count == 3 {
      #expect(appState.selectedTorrentFileStats[0].wanted)
      #expect(appState.selectedTorrentFileStats[1].wanted)
      #expect(!appState.selectedTorrentFileStats[2].wanted)
    }

    let pieceMap = try #require(appState.selectedTorrentPieceMap)
    #expect(pieceMap.pieceCount == 4)
    #expect(pieceMap.pieceSize == 16_384)

    let directClient = TransmissionRPCClient(profile: harness.profile)
    let directTorrents = try await directClient.getTorrents(
      ids: [addResult.id],
      includeFiles: true,
      includePeers: true,
      includePieces: true
    )
    let directTorrent = try #require(directTorrents.first)
    #expect(directTorrent.files.count == 3)
    #expect(directTorrent.fileStats.count == 3)
    #expect(directTorrent.trackerStats.count == 1)
    #expect(directTorrent.pieceCount == 4)
    #expect(directTorrent.pieceSize == 16_384)
    #expect(directTorrent.pieces != nil)

    await appState.setLabels(["4K", "Archive"], for: [addedTorrent])
    let labeledTorrent = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    #expect(Set(labeledTorrent.labels) == Set(["4K", "Archive"]))

    await appState.setBandwidthPriority(.high, for: [labeledTorrent])
    let prioritizedTorrent = try #require(
      appState.torrents.first(where: { $0.id == addResult.id })
    )
    #expect(prioritizedTorrent.bandwidthPriority == .high)

    try await appState.moveTorrents([prioritizedTorrent], to: harness.movedDir.path, move: true)
    let movedTorrent = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    let normalizedMovedDir = URL(fileURLWithPath: movedTorrent.downloadDir)
      .resolvingSymlinksInPath().path
    #expect(normalizedMovedDir == harness.movedDir.path)

    let movedReadmeURL = harness.movedDir
      .appendingPathComponent(fixture.name, isDirectory: true)
      .appendingPathComponent("README.nfo")
    #expect(FileManager.default.fileExists(atPath: movedReadmeURL.path))
    #expect(!FileManager.default.fileExists(atPath: originalReadmeURL.path))

    #expect(!appState.isTurtleModeEnabled)
    await appState.toggleTurtleMode()
    #expect(appState.isTurtleModeEnabled)
    let turtleConfig = try await directClient.getSession()
    #expect(turtleConfig.altSpeedEnabled)
    #expect(turtleConfig.isPTSafe)

    await appState.setTurtleModeEnabled(false)
    #expect(!appState.isTurtleModeEnabled)

    await appState.removeTorrent(movedTorrent, deleteLocalData: true)
    #expect(appState.torrents.isEmpty)
    let remainingTorrents = try await directClient.getTorrents()
    #expect(remainingTorrents.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: movedReadmeURL.path))
  }

  @Test("AppState.updateDaemonSettings persists daemon & network settings on live daemon")
  @MainActor
  func testAppStateUpdateDaemonSettingsLiveRoundTrip() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.connectionState == .connected)
    let initialConfig = try #require(appState.sessionConfig)
    #expect(initialConfig.isPTSafe)

    let targetIncompleteDir = harness.movedDir.path
    let update = SessionUpdate(
      downloadDir: harness.downloadDir.path,
      peerPort: initialConfig.peerPort,
      peerPortRandomOnStart: false,
      portForwardingEnabled: false,
      utpEnabled: false,
      encryption: .required,
      peerLimitGlobal: 180,
      peerLimitPerTorrent: 45,
      downloadQueueEnabled: true,
      downloadQueueSize: 7,
      seedQueueEnabled: true,
      seedQueueSize: 15,
      incompleteDirEnabled: true,
      incompleteDir: targetIncompleteDir,
      renamePartialFiles: false,
      cacheSizeMB: 16
    )

    let didUpdate = await appState.updateDaemonSettings(update)
    #expect(didUpdate)
    #expect(!appState.isUpdatingDaemonSettings)
    #expect(appState.actionNotice?.style == .success)

    let directClient = TransmissionRPCClient(profile: harness.profile)
    let persisted = try await directClient.getSession()
    #expect(persisted.isPTSafe)
    #expect(!persisted.dhtEnabled)
    #expect(!persisted.pexEnabled)
    #expect(!persisted.lpdEnabled)
    #expect(persisted.peerPort == initialConfig.peerPort)
    #expect(!persisted.peerPortRandomOnStart)
    #expect(!persisted.portForwardingEnabled)
    #expect(!persisted.utpEnabled)
    #expect(persisted.encryption == .required)
    #expect(persisted.peerLimitGlobal == 180)
    #expect(persisted.peerLimitPerTorrent == 45)
    #expect(persisted.downloadQueueEnabled)
    #expect(persisted.downloadQueueSize == 7)
    #expect(persisted.seedQueueEnabled)
    #expect(persisted.seedQueueSize == 15)
    #expect(persisted.incompleteDirEnabled)
    #expect(
      URL(fileURLWithPath: persisted.incompleteDir).resolvingSymlinksInPath().path
        == URL(fileURLWithPath: targetIncompleteDir).resolvingSymlinksInPath().path
    )
    #expect(!persisted.renamePartialFiles)
    #expect(persisted.cacheSizeMB == 16)
  }

  @Test(
    "Tracker add, replace, batch passkey migration, and remove against live transmission-daemon")
  @MainActor
  func testTrackerLifecycleAddReplaceBatchAndRemove() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.connectionState == .connected)

    let fixture = TorrentFixtureBuilder.makePrivateMultiFileFixture()
    let metadata = try TorrentFileParser.parse(data: fixture.torrentData)
    let addResult = try await appState.addTorrent(
      metainfoBase64: metadata.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true
    )

    let initialTorrent = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    #expect(initialTorrent.trackerStats.count == 1)

    let secondSecret = "secondtrackerkey999988887777"
    let secondAnnounce =
      "https://backup.tracker.invalid/announce.php?passkey=\(secondSecret)"
    try await appState.addTracker(announce: secondAnnounce, to: initialTorrent)

    let afterAdd = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    #expect(afterAdd.trackerStats.count == 2)
    #expect(afterAdd.trackerStats.contains(where: { $0.announce == secondAnnounce }))

    let directClient = TransmissionRPCClient(profile: harness.profile)

    let singleReplacedSecret = "singlereplacedkey777766665555"
    let singleReplacedAnnounce =
      "https://backup.tracker.invalid/announce.php?passkey=\(singleReplacedSecret)"
    let secondTracker = try #require(
      afterAdd.trackerStats.first(where: { $0.announce == secondAnnounce })
    )
    try await appState.replaceTracker(
      trackerID: secondTracker.id,
      newAnnounce: singleReplacedAnnounce,
      in: afterAdd
    )
    let replaceNotice = try #require(appState.actionNotice)
    #expect(!replaceNotice.message.contains(singleReplacedSecret))
    let liveAfterReplace = try #require(
      try await directClient.getTorrents(ids: [addResult.id]).first
    )
    #expect(
      liveAfterReplace.trackerStats.contains(where: { $0.announce == singleReplacedAnnounce }))

    let secondFixture = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.Integration.Pack.Two"
    )
    let secondMetadata = try TorrentFileParser.parse(data: secondFixture.torrentData)
    let secondAddResult = try await appState.addTorrent(
      metainfoBase64: secondMetadata.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true
    )
    let secondTorrent = try #require(
      appState.torrents.first(where: { $0.id == secondAddResult.id })
    )

    let migratedSecret = "migratedtrackerkey111122223333"
    let firstUpdatedTorrent = try #require(
      appState.torrents.first(where: { $0.id == addResult.id })
    )
    let preview = BatchTrackerReplacePlanner.preview(
      torrents: [firstUpdatedTorrent, secondTorrent],
      find: "passkey=\(fixture.rawPasskey)",
      replace: "passkey=\(migratedSecret)"
    )
    #expect(preview.canApply)
    #expect(preview.matchedTorrentCount == 2)
    #expect(preview.matchedTrackerCount == 2)

    let outcome = await appState.applyBatchTrackerReplacement(preview)
    #expect(outcome.updatedTorrentCount == 2)
    #expect(outcome.updatedTrackerCount == 2)
    #expect(outcome.failedTorrentCount == 0)

    let liveTorrents = try await directClient.getTorrents(ids: [addResult.id, secondAddResult.id])
    #expect(liveTorrents.count == 2)
    let expectedUpdatedAnnounce =
      "https://tracker.example.invalid/announce.php?passkey=\(migratedSecret)"
    for live in liveTorrents {
      let updatedTracker = try #require(
        live.trackerStats.first(where: { $0.announce == expectedUpdatedAnnounce })
      )
      #expect(!updatedTracker.redactedAnnounceURL.contains(fixture.rawPasskey))
      #expect(!updatedTracker.redactedAnnounceURL.contains(migratedSecret))
      #expect(updatedTracker.redactedAnnounceURL.contains("passkey=REDACTED"))
    }

    let firstLive = try #require(liveTorrents.first(where: { $0.id == addResult.id }))
    let removableTracker = try #require(
      firstLive.trackerStats.first(where: { $0.announce == singleReplacedAnnounce })
    )
    await appState.removeTracker(trackerID: removableTracker.id, from: firstLive)
    let afterRemove = try #require(appState.torrents.first(where: { $0.id == addResult.id }))
    #expect(afterRemove.trackerStats.count == 1)

    await appState.removeTorrent(afterRemove, deleteLocalData: false)
    await appState.removeTorrent(secondTorrent, deleteLocalData: false)
  }

  @Test("getTorrentFileLists RPC & AppState collision check against live transmission-daemon")
  @MainActor
  func testGetTorrentFileListsRPCAndCollisionCheck() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: false)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    let directClient = TransmissionRPCClient(profile: harness.profile)
    let emptyResult = try await directClient.getTorrentFileLists(ids: [])
    #expect(emptyResult.isEmpty)

    let fixture1 = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.Issue104.PackA",
      passkey: "issue104keyA"
    )
    let fixture2 = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.Issue104.PackB",
      passkey: "issue104keyB"
    )

    let add1 = try await directClient.addTorrent(
      metainfoBase64: fixture1.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true
    )
    let add2 = try await directClient.addTorrent(
      metainfoBase64: fixture2.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true
    )

    let singleMap = try await directClient.getTorrentFileLists(ids: [add1.id])
    #expect(singleMap.keys.sorted() == [add1.id])
    let files1 = try #require(singleMap[add1.id])
    #expect(files1.count == 3)
    #expect(
      Set(files1.map(\.name)) == [
        "PurePT.Issue104.PackA/README.nfo",
        "PurePT.Issue104.PackA/Season 01/Episode01.mkv",
        "PurePT.Issue104.PackA/Extras/Sample.mkv",
      ]
    )
    #expect(files1.first(where: { $0.name.hasSuffix("Episode01.mkv") })?.length == 32_768)

    let bothMap = try await directClient.getTorrentFileLists(ids: [add1.id, add2.id])
    #expect(Set(bothMap.keys) == [add1.id, add2.id])
    #expect(bothMap[add1.id]?.count == 3)
    #expect(bothMap[add2.id]?.count == 3)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    let target1 = try #require(appState.torrents.first(where: { $0.id == add1.id }))
    let fetchResult = await appState.fetchCandidateFilesForCollisionCheck(targets: [target1])
    #expect(fetchResult.status == .succeeded)
    #expect(!fetchResult.didFailClosed)
    #expect(fetchResult.filesByTorrentID[add1.id]?.count == 3)
    #expect(fetchResult.filesByTorrentID[add2.id]?.count == 3)

    try await directClient.removeTorrents(ids: [add1.id, add2.id], deleteLocalData: false)
  }

  @Test(
    "TorrentCreator generates private .torrent accepted and verified by live transmission-daemon")
  @MainActor
  func testTorrentCreatorRoundTripWithLiveDaemon() async throws {
    let harness = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: true)
    defer { harness.stop() }

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = makeIsolatedAppState(profile: harness.profile, userDefaults: defaults)
    defer { appState.stopPolling() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.connectionState.isConnected)
    await appState.enforcePTSafeModeIfNeeded(announceIfChanged: false)
    #expect(appState.isPTSafe == true)

    let releaseName = "PurePT.Issue51.Release"
    let releaseDir = harness.downloadDir.appendingPathComponent(releaseName, isDirectory: true)
    try FileManager.default.createDirectory(at: releaseDir, withIntermediateDirectories: true)
    try Data(repeating: 0x5A, count: 40_000).write(
      to: releaseDir.appendingPathComponent("video.mkv")
    )
    try Data("ignored".utf8).write(to: releaseDir.appendingPathComponent(".DS_Store"))

    let inventory = try await TorrentCreator.scanSource(at: releaseDir, excludeHiddenFiles: true)
    let created = try await TorrentCreator.createTorrent(
      options: TorrentCreationOptions(
        inventory: inventory,
        announceURL: "http://127.0.0.1:65535/announce?passkey=it51secretpasskey",
        pieceSizeOption: .kib16,
        isPrivate: true,
        sourceTag: "PUREPT-IT",
        comment: "Integration Test"
      )
    )

    let torrentFileURL = harness.downloadDir.appendingPathComponent("Issue51.torrent")
    try TorrentCreator.writeTorrent(created, to: torrentFileURL)

    let parsed = try TorrentFileParser.parse(url: torrentFileURL)
    #expect(parsed.isPrivate)
    #expect(parsed.source == "PUREPT-IT")
    #expect(parsed.comment == "Integration Test")
    #expect(parsed.infoHash == created.infoHash)
    #expect(!parsed.files.contains(where: { $0.fileName == ".DS_Store" }))

    let added = try await appState.addTorrent(
      metainfoBase64: created.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: false
    )

    var verified = false
    for _ in 0..<40 {
      await appState.refresh(forceSessionFetch: false, forceFullSync: true)
      if let live = appState.torrents.first(where: { $0.id == added.id }),
        live.leftUntilDone == 0,
        live.percentDone >= 0.9999
      {
        #expect(live.hashString.lowercased() == created.infoHash.lowercased())
        #expect(live.isPrivate)
        let trackersJoined = live.trackerStats.map { $0.redactedAnnounceURL }.joined(separator: ",")
        #expect(trackersJoined.contains("passkey=REDACTED"))
        #expect(!trackersJoined.contains("it51secretpasskey"))
        verified = true
        break
      }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    #expect(verified)
  }

  @Test("Dual-daemon fleet monitoring aggregates stats, searches, and jumps across servers")
  @MainActor
  func testDualDaemonFleetMonitoringAndCrossServerJump() async throws {
    let daemon1 = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: false)
    defer { daemon1.stop() }
    let daemon2 = try await TransmissionDaemonHarness.start(initialUnsafeProtocols: false)
    defer { daemon2.stop() }

    var profile1 = daemon1.profile
    profile1.name = "Primary Mac"
    profile1.fleetMonitoringEnabled = true
    var profile2 = daemon2.profile
    profile2.name = "Secondary NAS"
    profile2.fleetMonitoringEnabled = true

    let client2 = TransmissionRPCClient(profile: profile2)
    let fixture = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.Fleet.NAS.Pack"
    )
    let metadata = try TorrentFileParser.parse(data: fixture.torrentData)
    let added = try await client2.addTorrent(
      metainfoBase64: metadata.metainfoBase64,
      downloadDir: daemon2.downloadDir.path,
      paused: true
    )

    let (defaults, suiteName) = try makeIsolatedUserDefaults()
    defer { cleanupUserDefaults(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      profiles: [profile1, profile2],
      selectedProfileID: profile1.id,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      localFileOpener: NoopLocalFileOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore()
    )
    defer { appState.stopPolling() }

    await appState.refreshFleetNow()

    let aggregate = appState.fleetAggregate
    #expect(aggregate.connectedServerCount == 2)
    #expect(aggregate.totalServerCount == 2)
    #expect(aggregate.totalTorrentCount == 1)

    let hits = appState.searchFleet(query: "Fleet.NAS.Pack")
    #expect(hits.count == 1)
    #expect(hits.first?.profileID == profile2.id)
    #expect(hits.first?.torrent.id == added.id)

    appState.jumpToFleetTorrent(profileID: profile2.id, torrentID: added.id)
    #expect(appState.selectedProfileID == profile2.id)
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.pendingJumpTarget == nil)
    #expect(appState.selectedTorrentIDs == [added.id])
  }

  @Test("PurePTCLIRunner and PurePTMCPServer work end-to-end against real transmission-daemon")
  func testCLIAndMCPAgainstRealDaemon() async throws {
    let daemon = try await TransmissionDaemonHarness.start()
    defer { daemon.stop() }

    let suiteName = "com.purept.tests.integration.issue85.\(UUID().uuidString)"
    let defaults = try #require(InMemoryIntegrationUserDefaults(suiteName: suiteName))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = daemon.profile
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let service = PurePTAutomationService(store: store)
    let cli = PurePTCLIRunner(service: service)
    let mcp = PurePTMCPServer(service: service)

    let statusOut = await cli.run(arguments: ["status", "--json"])
    #expect(statusOut.exitCode == 0)
    let statusReport = try JSONDecoder().decode(
      RedactedStatusReport.self,
      from: Data(statusOut.stdout.utf8)
    )
    #expect(statusReport.serverID == profile.id)
    #expect(!statusReport.isPTSafe)

    let fixture = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "CLI.Integration.Pack",
      passkey: "cliptsecret987654321"
    )
    let torrentURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "purept-cli-it-\(UUID().uuidString).torrent"
    )
    defer { try? FileManager.default.removeItem(at: torrentURL) }
    try fixture.torrentData.write(to: torrentURL, options: .atomic)

    let addOut = await cli.run(arguments: ["add", torrentURL.path, "--json"])
    #expect(addOut.exitCode == 0)
    #expect(!addOut.stdout.contains(fixture.rawPasskey))
    let addReport = try JSONDecoder().decode(
      RedactedAddTorrentResult.self,
      from: Data(addOut.stdout.utf8)
    )
    #expect(addReport.ptSafeModeVerified)

    let statusAfterAdd = await cli.run(arguments: ["status", "--json"])
    #expect(statusAfterAdd.exitCode == 0)
    let safeStatus = try JSONDecoder().decode(
      RedactedStatusReport.self,
      from: Data(statusAfterAdd.stdout.utf8)
    )
    #expect(safeStatus.isPTSafe)
    #expect(safeStatus.totalTorrentCount == 1)

    let turtleOn = await cli.run(arguments: ["turtle", "on", "--json"])
    #expect(turtleOn.exitCode == 0)
    let turtleReport = try JSONDecoder().decode(
      RedactedTurtleModeResult.self,
      from: Data(turtleOn.stdout.utf8)
    )
    #expect(turtleReport.isEnabled)

    let mcpListRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{}}}"
      )
    )
    #expect(!mcpListRaw.contains(fixture.rawPasskey))
    let mcpListResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(mcpListRaw.utf8)
    )
    #expect(mcpListResp.error == nil)
    let contentText = try #require(
      mcpListResp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?
        .stringValue
    )
    let torrentReport = try JSONDecoder().decode(
      RedactedTorrentListReport.self,
      from: Data(contentText.utf8)
    )
    #expect(torrentReport.serverID == profile.id)
    #expect(torrentReport.returnedCount == 1)
    #expect(torrentReport.torrents[0].trackerHosts == ["tracker.example.invalid"])
  }
}

@Suite("Transmission Daemon Harness Unit Tests")
struct TransmissionDaemonHarnessUnitTests {
  @Test("isTransmissionReadinessResponse accepts only HTTP 409 with X-Transmission-Session-Id")
  func testReadinessResponseValidation() throws {
    let url = try #require(URL(string: "http://127.0.0.1:9091/transmission/rpc"))

    let valid409 = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 409,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "abc123session"]
      )
    )
    #expect(TransmissionDaemonHarness.isTransmissionReadinessResponse(valid409))

    let missingHeader409 = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 409,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    )
    #expect(!TransmissionDaemonHarness.isTransmissionReadinessResponse(missingHeader409))

    let blankHeader409 = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 409,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "   "]
      )
    )
    #expect(!TransmissionDaemonHarness.isTransmissionReadinessResponse(blankHeader409))

    let http200 = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "abc123session"]
      )
    )
    #expect(!TransmissionDaemonHarness.isTransmissionReadinessResponse(http200))

    let http401 = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 401,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "abc123session"]
      )
    )
    #expect(!TransmissionDaemonHarness.isTransmissionReadinessResponse(http401))
  }

  @Test("allocateDistinctEphemeralPortPair returns two distinct valid TCP ports")
  func testAllocateDistinctEphemeralPortPair() throws {
    let (rpcPort, peerPort) = try TransmissionDaemonHarness.allocateDistinctEphemeralPortPair()
    #expect((1...65_535).contains(rpcPort))
    #expect((1...65_535).contains(peerPort))
    #expect(rpcPort != peerPort)
  }
}
