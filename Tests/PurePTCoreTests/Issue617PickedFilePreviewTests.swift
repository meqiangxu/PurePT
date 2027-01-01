import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #617 Picked File Preview")
struct Issue617PickedFilePreviewTests {
  // MARK: - Helpers

  private static func bencodeString(_ value: String) -> Data {
    let utf8 = Data(value.utf8)
    return Data("\(utf8.count):".utf8) + utf8
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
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

  private static func makeSingleFileTorrentData(
    name: String = "Single-Release.mkv",
    length: Int64 = 4096
  ) -> (data: Data, infoHash: String) {
    let info = bencodeDict([
      ("length", bencodeInt(length)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(16384)),
      ("pieces", bencodeString(String(repeating: "p", count: 20))),
      ("private", bencodeInt(1)),
    ])
    let data = bencodeDict([
      ("announce", bencodeString("https://pt.example.org/announce.php?passkey=SECRET_617")),
      ("info", info),
    ])
    let parsed = try? TorrentFileParser.parse(data: data, requirePayload: true)
    return (data, parsed?.infoHash ?? "")
  }

  private static func makeTempTorrentFile(data: Data, name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTIssue617-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("\(name).torrent")
    try data.write(to: url, options: .atomic)
    return url
  }

  private static func makeServer(
    name: String,
    host: String,
    engine: EngineKind,
    password: String = "pw-secret-617"
  ) -> SavedServerState {
    let profile = ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: engine == .transmission ? 9091 : 8080,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      password: password,
      engine: engine
    )
    return SavedServerState(
      profile: profile,
      hasStoredPassword: true,
      redactedEndpoint: "https://\(host)"
    )
  }

  private final class CopyFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var called = false
    func mark() { lock.withLock { called = true } }
    var value: Bool { lock.withLock { called } }
  }

  private struct StubCopyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "sess-617", rotationCount: 0)
    var sessionConfig: SessionConfig
    private(set) var sessionCallCount = 0
    private(set) var addCallCount = 0

    init(profile: ServerProfile, downloadDir: String) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        rpcVersion: profile.engine == .transmission ? 17 : 0,
        downloadDir: downloadDir,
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
      sessionCallCount += 1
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
    ) async throws -> [Torrent] { [] }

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
      if let canSubmit, !(await canSubmit()) {
        throw CancellationError()
      }
      addCallCount += 1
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

  private static func makeCoordinatorFactory(
    backends: [UUID: StubBackend]
  ) -> @MainActor (ServerProfile) -> MobileTorrentImportCoordinator {
    { target in
      MobileTorrentImportCoordinator(
        backendFactory: { profile in
          backends[profile.id] ?? StubBackend(profile: target, downloadDir: "/tmp")
        },
        safetyGuardProvider: {
          MobileSafetyGuard(
            ptSafeModeEnabled: true,
            hitAndRunPolicy: HitAndRunPolicy(),
            purchaseState: .pro
          )
        }
      )
    }
  }

  private static func waitForCopyEntry(
    _ enteredStream: AsyncStream<Void>
  ) async -> Bool {
    var iterator = enteredStream.makeAsyncIterator()
    return await iterator.next() != nil
  }

  // MARK: - Tests

  @Test("Picked file with default copier produces live preview and submits cleanly")
  @MainActor
  func testImportPickedFileDefaultCopierPreviewsAndSubmits() async throws {
    let fixture = Self.makeSingleFileTorrentData(name: "Issue617-Single.mkv", length: 8192)
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-picked")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL]) }

    let server = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let backend = StubBackend(profile: server.profile, downloadDir: "/downloads")
    let makeCoordinator = Self.makeCoordinatorFactory(backends: [server.id: backend])
    let session = MobileManualImportSession(
      initialServer: server,
      coordinator: makeCoordinator(server.profile),
      makeCoordinator: makeCoordinator
    )

    let task = session.importPickedFile(.success([pickedURL]))
    let unwrappedTask = try #require(task)
    await unwrappedTask.value

    #expect(!unwrappedTask.isCancelled)
    #expect(!session.isCopyingFile)
    #expect(!session.isAwaitingPrepare)
    #expect(session.localValidationError == nil)
    #expect(await backend.sessionCallCount >= 1)

    guard case .preview(let preview) = session.coordinator.state else {
      Issue.record("Expected live .preview state, got \(session.coordinator.state)")
      return
    }
    #expect(preview.prepared.metadata?.files.count == 1)
    #expect(preview.prepared.metadata?.files.first?.relativePath == "Issue617-Single.mkv")
    #expect(preview.prepared.infoHash == fixture.infoHash)

    guard case .torrentFile(let copiedURL, cleanupTemporaryFile: false) = session.reusableInput
    else {
      Issue.record("Expected non-owning reusable .torrentFile input")
      return
    }
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([copiedURL]) }
    #expect(copiedURL != pickedURL)
    #expect(FileManager.default.fileExists(atPath: copiedURL.path))

    let submission = await session.submit()
    #expect(submission != nil)
    #expect(session.hasCompletedSubmission)
    guard case .completed = session.coordinator.state else {
      Issue.record("Expected .completed state after submit, got \(session.coordinator.state)")
      return
    }
    #expect(await backend.addCallCount == 1)
    #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
    #expect(FileManager.default.fileExists(atPath: pickedURL.path))
  }

  @Test("Picked file preview switches destination and submits to target server")
  @MainActor
  func testImportPickedFileSwitchDestinationAndSubmit() async throws {
    let fixture = Self.makeSingleFileTorrentData(name: "Issue617-Switch.mkv", length: 4096)
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-switch")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL]) }

    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)
    let backendA = StubBackend(profile: serverA.profile, downloadDir: "/a")
    let backendB = StubBackend(profile: serverB.profile, downloadDir: "/b")
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    let task = try #require(session.importPickedFile(.success([pickedURL])))
    await task.value
    #expect(!task.isCancelled)
    guard case .preview = session.coordinator.state else {
      Issue.record("Expected .preview on server A, got \(session.coordinator.state)")
      return
    }
    guard case .torrentFile(let copiedURL, cleanupTemporaryFile: false) = session.reusableInput
    else {
      Issue.record("Expected reusable copied temp file input")
      return
    }
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([copiedURL]) }

    await session.switchDestination(to: serverB)?.value
    guard case .preview(let previewB) = session.coordinator.state else {
      Issue.record("Expected .preview on server B, got \(session.coordinator.state)")
      return
    }
    #expect(previewB.destinationDir == "/b")

    let submission = await session.submit()
    #expect(submission?.0.id == serverB.id)
    #expect(await backendA.addCallCount == 0)
    #expect(await backendB.addCallCount == 1)
    #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
    #expect(FileManager.default.fileExists(atPath: pickedURL.path))
  }

  @Test("Externally cancelling copy task clears copying flag and deletes temp file")
  @MainActor
  func testImportPickedFileExternalCancelCleansUp() async throws {
    let fixture = Self.makeSingleFileTorrentData(name: "Issue617-ExtCancel.mkv")
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-ext-picked")
    let copiedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-ext-copied")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL, copiedURL]) }

    let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let releaseTimedOut = CopyFlagBox()
    defer {
      enteredContinuation.finish()
      release.signal()
    }

    let server = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let backend = StubBackend(profile: server.profile, downloadDir: "/a")
    let makeCoordinator = Self.makeCoordinatorFactory(backends: [server.id: backend])
    let session = MobileManualImportSession(
      initialServer: server,
      coordinator: makeCoordinator(server.profile),
      makeCoordinator: makeCoordinator
    )

    let copyTask = try #require(
      session.importPickedFile(.success([pickedURL])) { _ in
        enteredContinuation.yield()
        enteredContinuation.finish()
        if release.wait(timeout: .now() + 60) == .timedOut {
          releaseTimedOut.mark()
        }
        return copiedURL
      }
    )
    let didEnter = await Self.waitForCopyEntry(enteredStream)
    #expect(didEnter)
    #expect(session.isCopyingFile)

    copyTask.cancel()
    release.signal()
    await copyTask.value

    #expect(
      !releaseTimedOut.value,
      "Timed out waiting for release signal during external cancel test"
    )
    #expect(!session.isCopyingFile)
    #expect(session.reusableInput == nil)
    guard case .idle = session.coordinator.state else {
      Issue.record("Expected .idle after external copy cancel, got \(session.coordinator.state)")
      return
    }
    #expect(await backend.sessionCallCount == 0)
    #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
    #expect(FileManager.default.fileExists(atPath: pickedURL.path))
  }

  @Test("Cancelling session during copy clears copying flag and deletes temp file")
  @MainActor
  func testImportPickedFileSessionCancelCleansUp() async throws {
    let fixture = Self.makeSingleFileTorrentData(name: "Issue617-SessCancel.mkv")
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-sess-picked")
    let copiedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-sess-copied")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL, copiedURL]) }

    let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let releaseTimedOut = CopyFlagBox()
    defer {
      enteredContinuation.finish()
      release.signal()
    }

    let server = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let backend = StubBackend(profile: server.profile, downloadDir: "/a")
    let makeCoordinator = Self.makeCoordinatorFactory(backends: [server.id: backend])
    let session = MobileManualImportSession(
      initialServer: server,
      coordinator: makeCoordinator(server.profile),
      makeCoordinator: makeCoordinator
    )

    let copyTask = try #require(
      session.importPickedFile(.success([pickedURL])) { _ in
        enteredContinuation.yield()
        enteredContinuation.finish()
        if release.wait(timeout: .now() + 60) == .timedOut {
          releaseTimedOut.mark()
        }
        return copiedURL
      }
    )
    let didEnter = await Self.waitForCopyEntry(enteredStream)
    #expect(didEnter)
    #expect(session.isCopyingFile)

    session.cancel()
    release.signal()
    await copyTask.value

    #expect(
      !releaseTimedOut.value,
      "Timed out waiting for release signal during session cancel test"
    )
    #expect(!session.isCopyingFile)
    #expect(session.reusableInput == nil)
    guard case .idle = session.coordinator.state else {
      Issue.record("Expected .idle after session cancel, got \(session.coordinator.state)")
      return
    }
    #expect(await backend.sessionCallCount == 0)
    #expect(!FileManager.default.fileExists(atPath: copiedURL.path))
  }

  @Test("Copy failure redacts secrets, clears copying flag, and remains idle")
  @MainActor
  func testImportPickedFileCopyFailureRedactsAndResets() async throws {
    let fixture = Self.makeSingleFileTorrentData(name: "Issue617-Fail.mkv")
    let pickedURL = try Self.makeTempTorrentFile(data: fixture.data, name: "issue617-fail-picked")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([pickedURL]) }

    let secret = "SUPER_SECRET_617_PW"
    let server = Self.makeServer(
      name: "NAS-A",
      host: "a.example",
      engine: .transmission,
      password: secret
    )
    let backend = StubBackend(profile: server.profile, downloadDir: "/a")
    let makeCoordinator = Self.makeCoordinatorFactory(backends: [server.id: backend])
    let session = MobileManualImportSession(
      initialServer: server,
      coordinator: makeCoordinator(server.profile),
      makeCoordinator: makeCoordinator
    )

    let copyTask = try #require(
      session.importPickedFile(.success([pickedURL])) { _ in
        throw StubCopyError(message: "Read failed with token \(secret)")
      }
    )
    await copyTask.value

    #expect(!session.isCopyingFile)
    #expect(!session.isAwaitingPrepare)
    #expect(session.reusableInput == nil)
    guard case .idle = session.coordinator.state else {
      Issue.record("Expected .idle after copy failure, got \(session.coordinator.state)")
      return
    }
    let validationError = try #require(session.localValidationError)
    #expect(!validationError.contains(secret))
    #expect(await backend.sessionCallCount == 0)
  }

  @Test("Picked file is ignored while a destination switch prepare is pending")
  @MainActor
  func testImportPickedFileIgnoredWhileAwaitingPrepare() async throws {
    let original = Self.makeSingleFileTorrentData(name: "Issue617-Original.mkv", length: 4096)
    let other = Self.makeSingleFileTorrentData(name: "Issue617-Other.mkv", length: 2048)
    let originalURL = try Self.makeTempTorrentFile(data: original.data, name: "issue617-orig")
    let otherURL = try Self.makeTempTorrentFile(data: other.data, name: "issue617-other")
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([originalURL, otherURL]) }

    let serverA = Self.makeServer(name: "NAS-A", host: "a.example", engine: .transmission)
    let serverB = Self.makeServer(name: "Box-B", host: "b.example", engine: .qbittorrent)
    let backendA = StubBackend(profile: serverA.profile, downloadDir: "/a")
    let backendB = StubBackend(profile: serverB.profile, downloadDir: "/b")
    let makeCoordinator = Self.makeCoordinatorFactory(
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    let session = MobileManualImportSession(
      initialServer: serverA,
      coordinator: makeCoordinator(serverA.profile),
      makeCoordinator: makeCoordinator
    )

    await session.prepareInput(.torrentFile(originalURL, cleanupTemporaryFile: true))
    guard case .preview = session.coordinator.state else {
      Issue.record("Expected initial .preview on server A")
      return
    }

    let switchTask = try #require(session.switchDestination(to: serverB))
    #expect(session.isAwaitingPrepare)

    let copyCalled = CopyFlagBox()
    let ignoredTask = session.importPickedFile(.success([otherURL])) { url in
      copyCalled.mark()
      return url
    }
    #expect(ignoredTask == nil)
    #expect(!session.isCopyingFile)
    #expect(session.isAwaitingPrepare)
    #expect(!copyCalled.value)

    await switchTask.value
    #expect(!session.isAwaitingPrepare)
    guard case .preview(let previewB) = session.coordinator.state else {
      Issue.record("Expected .preview on server B, got \(session.coordinator.state)")
      return
    }
    #expect(previewB.prepared.infoHash == original.infoHash)
    #expect(previewB.destinationDir == "/b")
    #expect(FileManager.default.fileExists(atPath: originalURL.path))
    #expect(FileManager.default.fileExists(atPath: otherURL.path))
  }
}
