import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #343 Mobile Manual Torrent & Magnet Import")
struct Issue343MobileTorrentImporterTests {
  // MARK: - Legal Multi-File Bencode Fixture Builder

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

  private static func makeMultiFileTorrentData(
    name: String = "Linux-ISO-Bundle",
    announce: String = "https://tracker.example.org/announce?passkey=SECRET_PASSKEY_12345",
    isPrivate: Bool = true,
    includeEmpty: Bool = false,
    includePadding: Bool = true
  ) -> Data {
    var fileDicts: [Data] = [
      bencodeDict([
        ("length", bencodeInt(1024)),
        ("path", bencodeList([bencodeString("docs"), bencodeString("README.txt")])),
      ]),
      bencodeDict([
        ("length", bencodeInt(4096)),
        ("path", bencodeList([bencodeString("images"), bencodeString("disk1.iso")])),
      ]),
      bencodeDict([
        ("length", bencodeInt(2048)),
        ("path", bencodeList([bencodeString("checksums.sha256")])),
      ]),
    ]
    if includeEmpty {
      fileDicts.insert(
        bencodeDict([
          ("length", bencodeInt(0)), ("path", bencodeList([bencodeString("empty")])),
        ]), at: 0)
    }
    if includePadding {
      fileDicts.append(
        bencodeDict([
          ("attr", bencodeString("p")),
          ("length", bencodeInt(512)),
          ("path", bencodeList([bencodeString(".pad"), bencodeString("512")])),
        ])
      )
    }

    let info = bencodeDict([
      ("files", bencodeList(fileDicts)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(16384)),
      ("pieces", bencodeString(String(repeating: "a", count: 20))),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ])
    return bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", info),
    ])
  }

  private static func makeProfile(engine: EngineKind = .transmission) -> ServerProfile {
    ServerProfile(
      id: UUID(uuidString: "11111111-2222-3333-4444-555555555555") ?? UUID(),
      name: "Home Server",
      host: "127.0.0.1",
      port: engine == .transmission ? 9091 : 8080,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      useHTTPS: false,
      username: "admin",
      password: "super-secret-password",
      downloadDirPresets: ["/data/downloads", "/data/isos"],
      engine: engine
    )
  }

  // MARK: - Recording Mock Backend

  private actor RecordingImportBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    var sessionSyncState = BackendSessionSyncState(sessionID: "sess-1", rotationCount: 0)

    var sessionConfig: SessionConfig
    private var dispatchHook: (@Sendable () async -> Void)?
    func setDispatchHook(_ hook: @escaping @Sendable () async -> Void) {
      dispatchHook = hook
    }
    private var priorityHook: (@Sendable () async -> Void)?
    func setPriorityHook(_ hook: @escaping @Sendable () async -> Void) {
      priorityHook = hook
    }
    private var inventoryHook: (@Sendable () async -> Void)?
    func setInventoryHook(_ hook: @escaping @Sendable () async -> Void) {
      inventoryHook = hook
    }
    var existingTorrents: [Torrent] = []
    var addResultIsDuplicate = false
    var addError: Error?
    var setPriorityError: Error?
    var startError: Error?
    var enforceError: Error?
    var addDelayNanoseconds: UInt64 = 0

    private(set) var events: [String] = []
    private(set) var lastAddedPaused: Bool?
    private(set) var lastAddedUnwanted: [Int] = []
    private(set) var lastAddedDownloadDir: String?
    private(set) var lastAddedMagnet: String?
    private(set) var appliedPriorities: [TorrentFilePriority: [Int]] = [:]
    private(set) var startedIDs: [[TorrentID]] = []
    private(set) var addCallCount = 0

    init(
      profile: ServerProfile,
      isPTSafe: Bool = true,
      downloadDir: String = "/srv/default"
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionConfig = SessionConfig(
        version: profile.engine == .transmission ? "4.0.6" : "5.0.0",
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    func setExistingTorrents(_ torrents: [Torrent]) { existingTorrents = torrents }
    func setAddDuplicate(_ value: Bool) { addResultIsDuplicate = value }
    func setAddError(_ error: Error?) { addError = error }
    func setPriorityError(_ error: Error?) { setPriorityError = error }
    func setStartError(_ error: Error?) { startError = error }
    func setEnforceError(_ error: Error?) { enforceError = error }
    func setAddDelay(nanoseconds: UInt64) { addDelayNanoseconds = nanoseconds }
    func setPTSafe(_ isSafe: Bool) {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: !isSafe,
        pexEnabled: !isSafe,
        lpdEnabled: !isSafe
      )
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}
    func getSession() async throws -> SessionConfig { sessionConfig }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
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
      if let enforceError { throw enforceError }
      setPTSafe(true)
    }
    func getSessionStats() async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: existingTorrents.count,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: existingTorrents.count,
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
      await inventoryHook?()
      return existingTorrents
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(torrents: existingTorrents, removedIDs: [])
    }
    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(torrents: existingTorrents, removedIDs: [])
    }
    var daemonFiles: [TorrentFile] = []
    func setDaemonFiles(_ files: [TorrentFile]) { daemonFiles = files }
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
      await dispatchHook?()
      if let canSubmit, !(await canSubmit()) {
        throw CancellationError()
      }
      addCallCount += 1
      events.append("add(paused:\(paused))")
      lastAddedPaused = paused
      lastAddedDownloadDir = downloadDir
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
        isDuplicate: addResultIsDuplicate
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
      events.append("addMagnet(paused:\(paused))")
      lastAddedPaused = paused
      lastAddedDownloadDir = downloadDir
      lastAddedMagnet = filenameOrMagnet
      if let addError { throw addError }
      let parsed = MagnetLinkParser.parse(filenameOrMagnet)
      let hash = parsed?.infoHash ?? String(repeating: "b", count: 40)
      return AddTorrentResult(
        id: TorrentID(validating: hash) ?? .fallback(transmissionID: 2),
        transmissionID: 2,
        name: parsed?.name ?? "Magnet",
        hashString: hash,
        isDuplicate: addResultIsDuplicate
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {
      events.append("start")
      if let startError { throw startError }
      if let ids { startedIDs.append(ids) }
    }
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
      events.append("priority(\(priority.rawValue):\(fileIndices))")
      await priorityHook?()
      if let setPriorityError { throw setPriorityError }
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

  // MARK: - Tests

  @Test("Immediate imports verify daemon settings after inventory")
  func unsafeDuringInventory() async throws {
    let backend = RecordingImportBackend(profile: Self.makeProfile())
    let policy = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()), using: backend, safetyGuard: policy)
    await backend.setInventoryHook { await backend.setPTSafe(false) }
    await backend.setEnforceError(TransmissionRPCError.rpcError(result: "denied"))
    await #expect(throws: MobileImportValidationError.self) {
      try await MobileTorrentImporter.submit(preview: preview, using: backend, safetyGuard: policy)
    }
    #expect(await backend.addCallCount == 0)
  }

  @Test(
    "Transmission may omit zero-length entries from its file indices", arguments: [true, false])
  func emptyFileMapping(omit: Bool) async throws {
    let backend = RecordingImportBackend(profile: Self.makeProfile())
    let policy = MobileSafetyGuard()
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData(includeEmpty: true, includePadding: false)),
      using: backend, safetyGuard: policy)
    let metadata = try #require(preview.prepared.metadata)
    await backend.setDaemonFiles(
      metadata.files.filter { !omit || $0.length > 0 }.map {
        TorrentFile(
          name: metadata.name + "/" + $0.relativePath, length: $0.length, bytesCompleted: 0)
      })
    var selection = preview.fileSelection
    selection.setWanted(false, for: 1)
    selection.setPriority(.high, for: 2)
    _ = try await MobileTorrentImporter.submit(
      preview: preview.withFileSelection(selection), using: backend, safetyGuard: policy)
    #expect(await backend.lastAddedPaused == true)
    #expect(await backend.lastAddedUnwanted == [omit ? 0 : 1])
    #expect(await backend.appliedPriorities[.high] == [omit ? 1 : 2])
    #expect(await backend.startedIDs.count == 1)
  }

  @Test("An invalid v2 node is distinct from a limited inspection preview")
  func invalidTreeNode() throws {
    let tree = Self.bencodeDict([("x", Self.bencodeInt(123))])
    let info = Self.bencodeDict([
      ("file tree", tree), ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("x")), ("piece length", Self.bencodeInt(16384)),
    ])
    let data = Self.bencodeDict([("info", info)])
    #expect(try !TorrentFileParser.parse(data: data).hasKnownFileLayout)
    #expect(throws: MobileImportValidationError.self) {
      try MobileTorrentImporter.parseInput(.torrentData(data))
    }
  }

  @Test("Import checks v2 piece geometry and always validates the file tree")
  func v2PieceValidation() throws {
    for (pieceLength, root, spuriousLength) in [
      (1, 32, false), (24576, 32, false), (16384, 1, false), (16384, 1, true),
    ] {
      let file = Self.bencodeDict([
        ("length", Self.bencodeInt(1)),
        ("pieces root", Self.bencodeString(String(repeating: "a", count: root))),
      ])
      let tree = Self.bencodeDict([("x", Self.bencodeDict([("", file)]))])
      let extra = spuriousLength ? [("length", Self.bencodeInt(1))] : []
      let info = Self.bencodeDict(
        extra + [
          ("file tree", tree), ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("x")), ("piece length", Self.bencodeInt(Int64(pieceLength))),
        ])
      let data = Self.bencodeDict([("info", info)])
      _ = try TorrentFileParser.parse(data: data)
      #expect(throws: MobileImportValidationError.self) {
        try MobileTorrentImporter.parseInput(.torrentData(data))
      }
    }
  }

  @Test("Pure v2 selection verifies the entire qBittorrent layout", arguments: [true, false])
  func v2ContentFolder(overlap: Bool) throws {
    let file = Self.bencodeDict([
      ("length", Self.bencodeInt(16384)),
      ("pieces root", Self.bencodeString(String(repeating: "a", count: 32))),
    ])
    let paths = ["A.bin", overlap ? "Bundle/A.bin" : "B.bin"]
    let leaf = Self.bencodeDict([("", file)])
    let second = overlap ? ("Bundle", Self.bencodeDict([("A.bin", leaf)])) : ("B.bin", leaf)
    let tree = Self.bencodeDict([("A.bin", leaf), second])
    let info = Self.bencodeDict([
      ("file tree", tree), ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("Bundle")), ("piece length", Self.bencodeInt(16384)),
    ])
    let data = Self.bencodeDict([("info", info)])
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(data))
    let metadata = try #require(prepared.metadata)
    for prefix in ["", "Bundle/"] {
      let daemon = paths.enumerated().map { index, path in
        QBittorrentFileDTO(
          index: index + 2, name: prefix + path, size: 16384, progress: 0, priority: 1)
      }
      for index in paths.indices.reversed() {
        let ids = try QBittorrentBackend.mapParsedUnwantedFileIDs(
          metadata: metadata, unwantedIndices: [index], daemonFiles: daemon)
        #expect(ids == [index + 2])
      }
    }
  }

  @Test("Selective download excludes unselected and BEP 47 padding files")
  func selectiveDownloadExcludesUnwantedAndPadding() async throws {
    let profile = Self.makeProfile(engine: .transmission)
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let data = Self.makeMultiFileTorrentData(includePadding: true)

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data, sourceName: "bundle.torrent"),
      destinationDir: "/data/isos",
      startImmediately: true,
      using: backend,
      safetyGuard: guardPolicy
    )

    #expect(preview.prepared.supportsFileSelection)
    #expect(preview.prepared.paddingExcludedCount == 1)
    #expect(preview.safetyReport.preview.trackerHosts == ["tracker.example.org"])
    #expect(!preview.safetyReport.preview.redactedAnnounceURLs.joined().contains("SECRET_PASSKEY"))

    var selection = preview.fileSelection
    selection.setWanted(false, for: 2)
    selection.setPriority(.high, for: 1)
    selection.setPriority(.low, for: 0)
    let updated = preview.withFileSelection(selection)

    let outcome = try await MobileTorrentImporter.submit(
      preview: updated,
      using: backend,
      safetyGuard: guardPolicy
    )

    guard case .added = outcome else {
      Issue.record("Expected .added outcome, got \(outcome)")
      return
    }
    let events = await backend.events
    // Must add paused first, apply priorities, then start only after priorities succeed.
    #expect(events == ["add(paused:true)", "priority(1:[1])", "priority(-1:[0])", "start"])
    #expect(await backend.lastAddedUnwanted == [2, 3])
    #expect(await backend.lastAddedDownloadDir == "/data/isos")
  }

  @Test("Priority failure keeps torrent paused instead of silently starting")
  func priorityFailureKeepsTorrentPaused() async throws {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    await backend.setPriorityError(TransmissionRPCError.rpcError(result: "priority denied"))
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData(includePadding: false)),
      startImmediately: true,
      using: backend,
      safetyGuard: guardPolicy
    )

    var selection = preview.fileSelection
    selection.setPriority(.high, for: 0)
    let updated = preview.withFileSelection(selection)

    let outcome = try await MobileTorrentImporter.submit(
      preview: updated,
      using: backend,
      safetyGuard: guardPolicy
    )
    guard case .added(let result, let warning) = outcome else {
      Issue.record("Expected .added paused-with-warning outcome, got \(outcome)")
      return
    }
    #expect(!result.isDuplicate)
    #expect(warning?.contains("priority denied") == true)
    #expect(await backend.startedIDs.isEmpty)
    #expect(await backend.lastAddedPaused == true)
  }

  @Test("Invalid files, invalid magnets, empty selection, and bad destination fail safely")
  func invalidInputsRejected() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)

    do {
      _ = try MobileTorrentImporter.parseInput(.torrentData(Data("not-bencode".utf8)))
      Issue.record("Expected invalidTorrentFile")
    } catch {
      guard case .invalidTorrentFile = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }

    do {
      _ = try MobileTorrentImporter.parseInput(.magnetURI("https://example.org/file.torrent"))
      Issue.record("Expected unsupportedInput")
    } catch {
      guard case .unsupportedInput = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }

    do {
      _ = try MobileTorrentImporter.parseInput(.magnetURI("magnet:?dn=NoHash"))
      Issue.record("Expected invalidMagnetURI")
    } catch {
      guard case .invalidMagnetURI = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }

    do {
      _ = try MobileTorrentImporter.validateDestinationDir("/data/bad\npath")
      Issue.record("Expected invalidDestinationDirectory")
    } catch {
      #expect(error == .invalidDestinationDirectory)
    }

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()),
      using: backend,
      safetyGuard: guardPolicy
    )
    var noneSelected = preview.fileSelection
    noneSelected.deselectAll()
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview.withFileSelection(noneSelected),
        using: backend,
        safetyGuard: guardPolicy
      )
      Issue.record("Expected noFilesSelected")
    } catch {
      #expect(error == .noFilesSelected)
    }
    #expect(await backend.addCallCount == 0)
  }

  @Test("Magnet links explain pending metadata and redact passkeys")
  func magnetPendingMetadataAndRedaction() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let hash = String(repeating: "c", count: 40)
    let magnet =
      "magnet:?xt=urn:btih:\(hash)&dn=Ubuntu%20ISO"
      + "&tr=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3DMEGA_SECRET"

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: backend,
      safetyGuard: guardPolicy
    )

    #expect(!preview.prepared.supportsFileSelection)
    #expect(!preview.prepared.supportsFilePriorities)
    #expect(preview.prepared.magnetPendingMetadataNotice != nil)
    #expect(preview.safetyReport.preview.trackerHosts == ["tracker.example.org"])
    #expect(!(preview.safetyReport.preview.redactedSourceURI?.contains("MEGA_SECRET") ?? false))

    let outcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: backend,
      safetyGuard: guardPolicy
    )
    guard case .added(_, let warning) = outcome else {
      Issue.record("Expected .added outcome for paused magnet")
      return
    }
    #expect(warning != nil)
    #expect(await backend.lastAddedPaused == true)
  }

  @Test("Duplicate detection warns before add and leaves existing task untouched")
  func duplicateHandlingDoesNotMutateExisting() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    let data = Self.makeMultiFileTorrentData()
    let parsed = try TorrentFileParser.parse(data: data)
    let existingHash = try #require(parsed.infoHash)
    let existing = Torrent(
      id: try #require(TorrentID(validating: existingHash)),
      name: "Linux-ISO-Bundle",
      status: .seed,
      percentDone: 1.0,
      totalSize: 7168,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.5,
      uploadedEver: 10752,
      downloadedEver: 7168,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/srv/default",
      addedDate: 1_700_000_000,
      hashString: existingHash
    )
    await backend.setExistingTorrents([existing])
    await backend.setAddDuplicate(true)

    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data),
      startImmediately: true,
      using: backend,
      safetyGuard: guardPolicy
    )
    #expect(preview.existingTaskMatch != nil)
    #expect(preview.existingTaskMatch?.statusLabel == TorrentStatus.seed.label)

    var selection = preview.fileSelection
    selection.setPriority(.high, for: 0)
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview.withFileSelection(selection),
      using: backend,
      safetyGuard: guardPolicy
    )
    guard case .duplicate = outcome else {
      Issue.record("Expected .duplicate outcome")
      return
    }
    #expect(await backend.appliedPriorities.isEmpty)
    #expect(await backend.startedIDs.isEmpty)
  }

  @Test(
    "Delayed start rechecks daemon PT flags and reports an unconfirmed start",
    arguments: [false, true])
  func delayedStartSafety(timeout: Bool) async throws {
    let backend = RecordingImportBackend(profile: Self.makeProfile())
    let policy = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()), startImmediately: true,
      using: backend, safetyGuard: policy)
    var selection = preview.fileSelection
    selection.setPriority(.high, for: 0)
    if timeout {
      await backend.setStartError(URLError(.timedOut))
    } else {
      await backend.setPriorityHook { await backend.setPTSafe(false) }
      await backend.setEnforceError(TransmissionRPCError.rpcError(result: "denied"))
    }
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview.withFileSelection(selection), using: backend, safetyGuard: policy)
    guard case .added(_, let warning) = outcome else {
      Issue.record("Expected a confirmed add")
      return
    }
    #expect(await backend.lastAddedPaused == true)
    #expect(await backend.events.contains("start") == timeout)
    let expected =
      timeout
      ? L10n.string(
        "Transfer added. It may already be running. Refresh Transfers to check its status.")
      : L10n.string("Transfer added paused. Verify PT Safe Mode before starting it.")
    #expect(warning == expected)
  }

  @Test("PT Safe Mode blocks immediate start when unverified but allows paused add")
  func ptSafeModeBlocksImmediateStartOnly() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: false)
    await backend.setEnforceError(TransmissionRPCError.rpcError(result: "permission denied"))
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let data = Self.makeMultiFileTorrentData()

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data),
      startImmediately: true,
      using: backend,
      safetyGuard: guardPolicy
    )
    #expect(!preview.safetyReport.canProceed)

    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview,
        using: backend,
        safetyGuard: guardPolicy
      )
      Issue.record("Expected .ptSafeModeBlocked")
    } catch {
      guard case .ptSafeModeBlocked = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }

    // Switching to Start Paused succeeds without exposing the torrent immediately.
    let pausedOutcome = try await MobileTorrentImporter.submit(
      preview: preview.withStartImmediately(false),
      using: backend,
      safetyGuard: guardPolicy
    )
    guard case .added = pausedOutcome else {
      Issue.record("Expected paused add to succeed")
      return
    }
    #expect(await backend.lastAddedPaused == true)
  }

  @Test("Lost connection during submission reports uncertain outcome")
  func lostConnectionReportsUncertainOutcome() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    await backend.setAddError(URLError(.networkConnectionLost))
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()),
      startImmediately: false,
      using: backend,
      safetyGuard: guardPolicy
    )
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: backend,
      safetyGuard: guardPolicy
    )
    guard case .uncertainAfterConnectionLoss(let hash, let explanation) = outcome else {
      Issue.record("Expected .uncertainAfterConnectionLoss, got \(outcome)")
      return
    }
    #expect(hash != nil)
    #expect(explanation.contains("Refresh"))
  }

  @MainActor
  @Test("Coordinator cleans temporary files on cancel and blocks double-submit")
  func coordinatorCleanupAndDoubleSubmitGuard() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: true)
    await backend.setAddDelay(nanoseconds: 150_000_000)

    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free) }
    )

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let tempFile = tempDir.appendingPathComponent("cancel.torrent")
    try Self.makeMultiFileTorrentData().write(to: tempFile)

    await coordinator.prepare(
      input: .torrentFile(tempFile, cleanupTemporaryFile: true),
      profile: profile
    )
    #expect(FileManager.default.fileExists(atPath: tempFile.path))
    coordinator.cancel()
    #expect(!FileManager.default.fileExists(atPath: tempFile.path))

    // Verify double-submit sends only one RPC.
    let submitFile = tempDir.appendingPathComponent("submit.torrent")
    try Self.makeMultiFileTorrentData().write(to: submitFile)
    await coordinator.prepare(
      input: .torrentFile(submitFile, cleanupTemporaryFile: true),
      profile: profile
    )
    async let first = coordinator.submit(profile: profile)
    try await Task.sleep(nanoseconds: 20_000_000)
    let second = await coordinator.submit(profile: profile)
    let firstResult = await first
    #expect(firstResult != nil)
    #expect(second == nil)
    #expect(await backend.addCallCount == 1)
    #expect(!FileManager.default.fileExists(atPath: submitFile.path))
  }

  // MARK: - Real Backend Transport Tests

  private final class StubRPCTransport: RPCTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
      self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      try handler(request)
    }
  }

  private static func httpResponse(
    url: URL,
    statusCode: Int,
    headers: [String: String] = [:]
  ) -> HTTPURLResponse {
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    ) ?? HTTPURLResponse()
  }

  private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var filesAttempts = 0

    func record(_ entry: String) {
      lock.lock()
      values.append(entry)
      lock.unlock()
    }

    func snapshot() -> [String] {
      lock.lock()
      defer { lock.unlock() }
      return values
    }

    func nextFilesAttempt() -> Int {
      lock.lock()
      defer { lock.unlock() }
      filesAttempts += 1
      return filesAttempts
    }
  }

  @Test("Real TransmissionRPCClient maps connection loss under zh-Hans to uncertain outcome")
  func realTransmissionConnectionLossIsUncertain() async throws {
    let profile = Self.makeProfile(engine: .transmission)
    let transport = StubRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let bodyData = request.httpBody ?? Data()
      let body = String(data: bodyData, encoding: .utf8) ?? ""
      if body.contains("\"method\":\"session-get\"") {
        let json = """
          {
            "result":"success",
            "arguments":{
              "version":"4.0.6",
              "download-dir":"/srv/tx",
              "dht-enabled":false,
              "pex-enabled":false,
              "lpd-enabled":false
            }
          }
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if body.contains("\"method\":\"torrent-get\"") {
        let json = #"{"result":"success","arguments":{"torrents":[]}}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if body.contains("\"method\":\"torrent-add\"") {
        throw URLError(.networkConnectionLost)
      }
      let json = #"{"result":"success","arguments":{}}"#
      return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let outcome = try await L10n.withLanguageMode(.simplifiedChinese) {
      let preview = try await MobileTorrentImporter.preparePreview(
        input: .torrentData(Self.makeMultiFileTorrentData()),
        startImmediately: false,
        using: client,
        safetyGuard: guardPolicy
      )
      return try await MobileTorrentImporter.submit(
        preview: preview,
        using: client,
        safetyGuard: guardPolicy
      )
    }
    guard case .uncertainAfterConnectionLoss = outcome else {
      Issue.record("Expected .uncertainAfterConnectionLoss, got \(outcome)")
      return
    }
  }

  @Test("Real TransmissionRPCClient redacts magnet dn= URL/passkey in returned AddTorrentResult")
  func realTransmissionRedactsReturnedResultName() async throws {
    let profile = Self.makeProfile(engine: .transmission)
    let hash = String(repeating: "d", count: 40)
    let rawLeakName = "https://tracker.example.org/announce?passkey=SUPER_SECRET_LEAK"
    let transport = StubRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
      if body.contains("\"method\":\"session-get\"") {
        let json = """
          {
            "result":"success",
            "arguments":{
              "version":"4.0.6",
              "download-dir":"/srv/tx",
              "dht-enabled":false,
              "pex-enabled":false,
              "lpd-enabled":false
            }
          }
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if body.contains("\"method\":\"torrent-get\"") {
        let json = #"{"result":"success","arguments":{"torrents":[]}}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if body.contains("\"method\":\"torrent-add\"") {
        let json = """
          {
            "result":"success",
            "arguments":{
              "torrent-added":{
                "id":42,
                "name":"\(rawLeakName)",
                "hashString":"\(hash)"
              }
            }
          }
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      return (
        Data(#"{"result":"success","arguments":{}}"#.utf8),
        Self.httpResponse(url: url, statusCode: 200)
      )
    }

    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Safe%20Name"
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: client,
      safetyGuard: guardPolicy
    )
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: client,
      safetyGuard: guardPolicy
    )
    guard case .added(let result, _) = outcome else {
      Issue.record("Expected .added outcome, got \(outcome)")
      return
    }
    #expect(!result.name.contains("SUPER_SECRET_LEAK"))
    #expect(!result.name.contains("https://"))
  }

  @Test("Real QBittorrentBackend handles 200 Ok. duplicate, timeout, low priority, and padding")
  func realQBittorrentPaths() async throws {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let data = Self.makeMultiFileTorrentData(includePadding: true)
    let parsed = try TorrentFileParser.parse(data: data)
    let hash = try #require(parsed.infoHash)
    let guardPolicy = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)

    // 1. Timeout during torrents/add -> .uncertainAfterConnectionLoss
    let timeoutTransport = StubRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let path = url.path
      if path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          Self.httpResponse(url: url, statusCode: 200, headers: ["Set-Cookie": "SID=abc; Path=/"])
        )
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/preferences") {
        let json = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/srv/qb"}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/sync/maindata") {
        let json = #"{"rid":1,"full_update":true,"torrents":{}}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/info") {
        return (Data("[]".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/add") {
        throw URLError(.timedOut)
      }
      return (Data("Ok.".utf8), Self.httpResponse(url: url, statusCode: 200))
    }
    let timeoutBackend = QBittorrentBackend(profile: profile, transport: timeoutTransport)
    let timeoutPreview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data),
      startImmediately: false,
      using: timeoutBackend,
      safetyGuard: guardPolicy
    )
    #expect(timeoutPreview.supportedFilePriorities == [.normal, .high])
    #expect(timeoutPreview.capabilitiesNotice?.contains("Low") == true)

    let timeoutOutcome = try await MobileTorrentImporter.submit(
      preview: timeoutPreview,
      using: timeoutBackend,
      safetyGuard: guardPolicy
    )
    guard case .uncertainAfterConnectionLoss = timeoutOutcome else {
      Issue.record("Expected .uncertainAfterConnectionLoss for qBittorrent timeout")
      return
    }

    // 2. Unsupported .low priority rejected before submission
    var lowSelection = timeoutPreview.fileSelection
    lowSelection.setPriority(.low, for: 0)
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: timeoutPreview.withFileSelection(lowSelection),
        using: timeoutBackend,
        safetyGuard: guardPolicy
      )
      Issue.record("Expected unsupported priority rejection")
    } catch {
      guard case .submissionFailed(let detail) = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
      #expect(detail.contains("qBittorrent"))
    }

    // 3. Existing task on qBittorrent short-circuits before torrents/add (even on HTTP 200)
    let dupCounter = CounterBox()
    let dupTransport = StubRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let path = url.path
      dupCounter.record(path)
      if path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          Self.httpResponse(url: url, statusCode: 200, headers: ["Set-Cookie": "SID=abc; Path=/"])
        )
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/preferences") {
        let json = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/srv/qb"}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/sync/maindata") {
        let json = """
          {
            "rid":1,
            "full_update":true,
            "torrents":{
              "\(hash)":{
                "name":"Existing",
                "state":"uploading",
                "progress":1,
                "size":7168,
                "amount_left":0,
                "dlspeed":0,
                "upspeed":0,
                "ratio":1.2,
                "uploaded":8600,
                "downloaded":7168,
                "eta":8640000,
                "save_path":"/srv/qb",
                "added_on":1700000000
              }
            }
          }
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/info") {
        let json = """
          [{
            "hash":"\(hash)",
            "name":"Existing",
            "state":"uploading",
            "progress":1,
            "size":7168,
            "amount_left":0,
            "dlspeed":0,
            "upspeed":0,
            "ratio":1.2,
            "uploaded":8600,
            "downloaded":7168,
            "eta":8640000,
            "save_path":"/srv/qb",
            "added_on":1700000000
          }]
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), Self.httpResponse(url: url, statusCode: 200))
    }
    let dupBackend = QBittorrentBackend(profile: profile, transport: dupTransport)
    let dupPreview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data),
      startImmediately: true,
      using: dupBackend,
      safetyGuard: guardPolicy
    )
    let dupOutcome = try await MobileTorrentImporter.submit(
      preview: dupPreview,
      using: dupBackend,
      safetyGuard: guardPolicy
    )
    guard case .duplicate = dupOutcome else {
      Issue.record("Expected .duplicate outcome, got \(dupOutcome)")
      return
    }
    #expect(!dupCounter.snapshot().contains(where: { $0.hasSuffix("/torrents/add") }))

    // 4. Priority mapping after padding with 404 retry on torrents/files
    let prioCounter = CounterBox()
    let prioTransport = StubRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let path = url.path
      let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
      prioCounter.record("\(path)|\(body)")
      if path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          Self.httpResponse(url: url, statusCode: 200, headers: ["Set-Cookie": "SID=abc; Path=/"])
        )
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/preferences") {
        let json = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/srv/qb"}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/sync/maindata") {
        let json = #"{"rid":1,"full_update":true,"torrents":{}}"#
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/info") {
        return (Data("[]".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/add") {
        return (Data("Ok.".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/files") {
        if prioCounter.nextFilesAttempt() == 1 {
          return (Data("Not Found".utf8), Self.httpResponse(url: url, statusCode: 404))
        }
        // Simulate libtorrent omitting padding and returning wire IDs 10, 11, 12.
        let json = """
          [
            {
              "index":10,"name":"Linux-ISO-Bundle/docs/README.txt",
              "size":1024,"progress":0,"priority":1
            },
            {
              "index":11,"name":"Linux-ISO-Bundle/images/disk1.iso",
              "size":4096,"progress":0,"priority":1
            },
            {
              "index":12,"name":"Linux-ISO-Bundle/checksums.sha256",
              "size":2048,"progress":0,"priority":1
            }
          ]
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), Self.httpResponse(url: url, statusCode: 200))
    }
    let prioBackend = QBittorrentBackend(profile: profile, transport: prioTransport)
    let prioPreview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(data),
      startImmediately: true,
      using: prioBackend,
      safetyGuard: guardPolicy
    )
    var highSelection = prioPreview.fileSelection
    highSelection.setPriority(.high, for: 2)
    let prioOutcome = try await MobileTorrentImporter.submit(
      preview: prioPreview.withFileSelection(highSelection),
      using: prioBackend,
      safetyGuard: guardPolicy
    )
    guard case .added(_, let prioWarning) = prioOutcome else {
      Issue.record("Expected .added outcome for qBittorrent priority mapping")
      return
    }
    #expect(prioWarning == nil)
    let recorded = prioCounter.snapshot()
    #expect(
      recorded.contains(where: {
        $0.contains("/torrents/filePrio") && $0.contains("id=12") && $0.contains("priority=6")
      })
    )
  }

  @Test("Preview labels scrub filenames, remote paths and profile passwords")
  func safeLabels() {
    for value in [
      "https://tracker.example/announce?passkey=SECRET", "passkey=SECRET",
      "/downloads?token=SECRET", "Box pw=PASSWORD",
    ] {
      let label = MobileTorrentImporter.displayText(value, secrets: ["PASSWORD"])
      #expect(!label.contains("SECRET"))
      #expect(!label.contains("PASSWORD"))
    }
    #expect(MobileTorrentImporter.displayText("/srv/linux", secrets: []) == "/srv/linux")
  }

  @Test("Reject empty metainfo and copy long file names without extending them")
  func validatePickerInput() throws {
    #expect(throws: MobileImportValidationError.self) {
      try MobileTorrentImporter.parseInput(.torrentData(Data("d4:infodee".utf8)))
    }
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + String(repeating: "x", count: 184) + ".torrent")
    defer { try? FileManager.default.removeItem(at: source) }
    let data = Self.makeMultiFileTorrentData()
    try data.write(to: source)
    let copy = try MobileImportTempFileCleaner.copyToTemporaryFile(from: source)
    defer { MobileImportTempFileCleaner.removeTemporaryFiles([copy]) }
    #expect(try Data(contentsOf: copy) == data)
  }

  @MainActor
  @Test("Confirmation cannot change the server or reuse a stale profile generation")
  func rejectChangedServer() async throws {
    let profile = Self.makeProfile()
    var edited = profile
    edited.host = "other.example.org"
    let first = RecordingImportBackend(profile: profile)
    let second = RecordingImportBackend(profile: edited)
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { $0 == profile ? first : second },
      safetyGuardProvider: { MobileSafetyGuard() })
    await coordinator.prepare(
      input: .torrentData(Self.makeMultiFileTorrentData()), profile: profile)
    let result = await coordinator.submit(profile: edited)
    #expect(result == nil)
    #expect(coordinator.lastError == .serverChanged)
    #expect(await second.addCallCount == 0)

    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()), using: first,
      safetyGuard: MobileSafetyGuard())
    await first.updateProfile(edited)
    await first.updateProfile(profile)
    await #expect(throws: MobileImportValidationError.serverChanged) {
      try await MobileTorrentImporter.submit(
        preview: preview, using: first, safetyGuard: MobileSafetyGuard())
    }
    #expect(await first.addCallCount == 0)
  }

  @MainActor
  @Test("Cancelling during the last inventory read prevents add")
  func cancelBeforeDispatch() async throws {
    var isolated = Self.makeProfile()
    isolated.id = UUID()
    let profile = isolated
    let backend = RecordingImportBackend(profile: profile)
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend }, safetyGuardProvider: { MobileSafetyGuard() })
    await coordinator.prepare(
      input: .torrentData(Self.makeMultiFileTorrentData()), profile: profile)
    await backend.setInventoryHook { await coordinator.cancel() }
    let result = await coordinator.submit(profile: profile)
    #expect(result == nil)
    #expect(coordinator.state == .idle)
    #expect(await backend.addCallCount == 0)
  }

  @Test("Transmission must not retry an active add on a replacement session")
  func rejectSessionRotation() async throws {
    let requests = CounterBox()
    let transport = StubRPCTransport { request in
      let url = try #require(request.url)
      let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      var arguments = #"{"torrents":[]}"#
      if body.contains("session-get") {
        arguments =
          #"{"version":"4.0.6","dht-enabled":false,"pex-enabled":false,"lpd-enabled":false}"#
      } else if body.contains("torrent-add") {
        requests.record("add")
        return (
          Data(),
          Self.httpResponse(
            url: url, statusCode: 409,
            headers: ["X-Transmission-Session-Id": "new-session"])
        )
      }
      return (
        Data("{\"result\":\"success\",\"arguments\":\(arguments)}".utf8),
        Self.httpResponse(url: url, statusCode: 200)
      )
    }
    let backend = TransmissionRPCClient(profile: Self.makeProfile(), transport: transport)
    let policy = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .torrentData(Self.makeMultiFileTorrentData()), using: backend, safetyGuard: policy)
    await #expect(throws: MobileImportValidationError.serverChanged) {
      try await MobileTorrentImporter.submit(preview: preview, using: backend, safetyGuard: policy)
    }
    #expect(requests.snapshot() == ["add"])
  }

  @Test(
    "qBittorrent uses exact v2 identity and keeps successful adds after start errors",
    arguments: [
      "duplicate", "inventoryFailure", "priority", "startFailure", "rotatedAfterAdd",
      "pendingHybrid", "pendingMagnet",
      "hybrid", "policyOnRetry", "concurrentUpload", "unknownVersion", "failedVerification",
    ])
  func qBittorrentImportGuards(scenario: String) async throws {
    let file = Self.bencodeDict([
      ("length", Self.bencodeInt(1024)),
      ("pieces root", Self.bencodeString(String(repeating: "a", count: 32))),
    ])
    let tree = Self.bencodeDict([("one.bin", Self.bencodeDict([("", file)]))])
    let pending = scenario == "pendingHybrid" || scenario == "pendingMagnet"
    let hybrid = scenario == "hybrid" || pending
    let extra =
      hybrid
      ? [
        ("length", Self.bencodeInt(1024)),
        ("pieces", Self.bencodeString(String(repeating: "a", count: 20))),
      ] : []
    let info = Self.bencodeDict(
      extra + [
        ("file tree", tree), ("meta version", Self.bencodeInt(2)),
        ("name", Self.bencodeString("one.bin")), ("piece length", Self.bencodeInt(16384)),
      ])
    let concurrent = ["concurrentUpload", "unknownVersion", "failedVerification"].contains(scenario)
    let policyOnRetry = scenario == "policyOnRetry"
    let selective =
      scenario == "startFailure" || scenario == "rotatedAfterAdd" || policyOnRetry || concurrent
    let data =
      selective
      ? Self.makeMultiFileTorrentData(includePadding: false)
      : Self.bencodeDict([("info", info)])
    let metadata = try TorrentFileParser.parse(data: data)
    let hash = try #require(metadata.infoHash)
    let fullV2 = SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined()
    let wire =
      hybrid
      ? String(fullV2.prefix(40))
      : String(hash.prefix(40))
    let calls = CounterBox()
    let transport = StubRPCTransport { request in
      let url = try #require(request.url)
      let path = url.lastPathComponent
      let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      var reply = "Ok."
      var status = 200
      switch path {
      case "login":
        return (
          Data(reply.utf8),
          Self.httpResponse(
            url: url, statusCode: 200,
            headers: ["Set-Cookie": "SID=test; Path=/"])
        )
      case "version", "webapiVersion":
        if scenario == "unknownVersion" {
          status = 404
        } else if path == "version" {
          reply = concurrent ? "v5.2.2" : "v5.0.0"
        } else {
          reply = concurrent ? "2.15.1" : "2.11.0"
        }
      case "preferences":
        reply =
          policyOnRetry
          ? #"{"dht":true,"pex":true,"lsd":true,"save_path":"/srv/qb"}"#
          : #"{"dht":false,"pex":false,"lsd":false,"save_path":"/srv/qb"}"#
      case "speedLimitsMode": reply = "0"
      case "info":
        if pending {
          reply = """
            [{"hash":"\(wire)","infohash_v2":"\(fullV2)","name":"pending","state":"metaDL"}]
            """
        } else if hybrid && calls.snapshot().contains("add") {
          reply =
            url.query?.contains(wire) == true
            ? #"[{"hash":"\#(wire)","infohash_v1":"\#(hash)","name":"a","state":"stoppedDL"}]"#
            : "[]"
        } else if scenario == "inventoryFailure" {
          throw URLError(.timedOut)
        } else if concurrent && calls.snapshot().contains("add") {
          if scenario == "failedVerification" { throw URLError(.timedOut) }
          reply = """
            [{"hash":"\(wire)","name":"other","state":"stoppedDL","tags":"other-client"}]
            """
        } else if scenario == "duplicate" || calls.snapshot().contains("add") {
          reply = """
            [{"hash":"\(wire)","infohash_v2":"\(hash)","name":"one.bin","state":"stoppedDL"}]
            """
        } else {
          reply = "[]"
        }
      case "add":
        calls.record(path)
        if concurrent {
          reply = #"{"added_torrent_ids":["\#(wire)"],"success_count":1,"failure_count":0}"#
        }
        if scenario == "rotatedAfterAdd" {
          return (
            Data(reply.utf8),
            Self.httpResponse(
              url: url, statusCode: 200,
              headers: ["Set-Cookie": "SID=refreshed; Path=/"])
          )
        }
      case "files":
        if !url.absoluteString.hasSuffix("hash=\(wire)") { status = 404 }
        reply =
          selective
          ? """
          [{"index":0,"name":"Linux-ISO-Bundle/docs/README.txt",
            "progress":0,"priority":1,"size":1024},
           {"index":1,"name":"Linux-ISO-Bundle/images/disk1.iso",
            "progress":0,"priority":1,"size":4096},
           {"index":2,"name":"Linux-ISO-Bundle/checksums.sha256",
            "progress":0,"priority":1,"size":2048}]
          """
          : #"[{"index":0,"name":"one.bin","progress":0,"priority":1,"size":1024}]"#
      case "filePrio": calls.record(path)
      case "start", "resume":
        calls.record(body == "hashes=\(wire)" ? "start" : "wrong ID")
        if policyOnRetry && path == "start" {
          status = 404
        } else if selective {
          status = 500
        }
      default: break
      }
      return (Data(reply.utf8), Self.httpResponse(url: url, statusCode: status))
    }
    let backend = QBittorrentBackend(
      profile: Self.makeProfile(engine: .qbittorrent),
      transport: transport)
    let policy = MobileSafetyGuard(ptSafeModeEnabled: !policyOnRetry)
    let input: MobileImportInput =
      scenario == "pendingMagnet"
      ? .magnetURI("magnet:?xt=urn:btih:\(hash)&xt=urn:btmh:1220\(fullV2)")
      : .torrentData(data)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: input, using: backend, safetyGuard: policy)
    var selection = preview.fileSelection
    if selective {
      selection.setWanted(false, for: 1)
    } else {
      selection.setPriority(.high, for: 0)
    }
    if scenario == "inventoryFailure" {
      await #expect(throws: MobileImportValidationError.self) {
        try await MobileTorrentImporter.submit(
          preview: preview, using: backend, safetyGuard: policy)
      }
      #expect(calls.snapshot().isEmpty)
      return
    }
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview.withFileSelection(selection), using: backend, safetyGuard: policy,
      authorizeStart: { !policyOnRetry || !calls.snapshot().contains("start") })
    if scenario == "failedVerification" {
      #expect(outcome == .unconfirmedUpload)
      #expect(calls.snapshot() == ["add"])
    } else if concurrent {
      guard case .duplicate = outcome else {
        Issue.record("A competing client won the upload")
        return
      }
      #expect(calls.snapshot() == ["add"])
    } else if scenario == "duplicate" || pending {
      #expect(preview.existingTaskMatch?.id.rawValue == wire)
      guard case .duplicate = outcome else {
        Issue.record("Missed duplicate")
        return
      }
      #expect(calls.snapshot().isEmpty)
    } else {
      guard case .added(let result, let warning) = outcome else {
        Issue.record("Expected a successful add")
        return
      }
      #expect(result.id.rawValue == wire)
      #expect((warning != nil) == selective)
      if policyOnRetry {
        #expect(
          warning == L10n.string("Transfer added paused. Verify PT Safe Mode before starting it."))
      }
      let expected = scenario == "rotatedAfterAdd" ? ["add"] : ["add", "filePrio", "start"]
      #expect(calls.snapshot() == expected)
    }
  }

  @Test("Mobile imports require coherent v1 file entries and piece counts")
  func invalidFileEntries() throws {
    let path = Self.bencodeList([Self.bencodeString("file")])
    let zero = Self.bencodeDict([("length", Self.bencodeInt(0)), ("path", path)])
    func torrent(_ files: [Data]) -> Data {
      let info = Self.bencodeDict([
        ("files", Self.bencodeList(files)),
        ("name", Self.bencodeString("Bundle")),
        ("piece length", Self.bencodeInt(16384)),
        ("pieces", Self.bencodeString(String(repeating: "a", count: 20))),
      ])
      return Self.bencodeDict([("info", info)])
    }
    let valid = Self.bencodeDict([
      ("length", Self.bencodeInt(1)),
      ("path", Self.bencodeList([Self.bencodeString("valid")])),
    ])
    let prepared = try MobileTorrentImporter.parseInput(.torrentData(torrent([zero, valid])))
    #expect(prepared.metadata?.files.count == 2)
    let malformed = [
      Self.bencodeDict([]),
      Self.bencodeDict([("path", path)]),
      Self.bencodeDict([("length", Self.bencodeInt(-1)), ("path", path)]),
      Self.bencodeDict([("length", Self.bencodeInt(1))]),
      Self.bencodeDict([("length", Self.bencodeInt(1)), ("path", Self.bencodeList([]))]),
      Self.bencodeDict([("length", Self.bencodeInt(16384)), ("path", path)]),
    ]
    for entry in malformed {
      let data = torrent([valid, entry])
      #expect(try TorrentFileParser.parse(data: data).files.count == 2)
      #expect(throws: MobileImportValidationError.self) {
        try MobileTorrentImporter.parseInput(.torrentData(data))
      }
    }
  }

  @Test("Import rejects missing payload declarations even with a piece length")
  func missingPayload() {
    let info = Self.bencodeDict([
      ("meta version", Self.bencodeInt(2)), ("piece length", Self.bencodeInt(16384)),
    ])
    let v1 = Self.bencodeDict([
      ("name", Self.bencodeString("MissingLayout")),
      ("piece length", Self.bencodeInt(16384)),
      ("pieces", Self.bencodeString(String(repeating: "a", count: 20))),
    ])
    for declaration in [info, v1] {
      let data = Self.bencodeDict([("info", declaration)])
      #expect(throws: MobileImportValidationError.self) {
        try MobileTorrentImporter.parseInput(.torrentData(data, sourceName: "fixture.torrent"))
      }
    }
  }

  @MainActor
  @Test("A paused add cannot target a server removed during inventory")
  func removedServerDuringInventory() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile)
    let changes = CounterBox()
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend },
      safetyGuardProvider: { MobileSafetyGuard() },
      profileIsCurrent: { $0 == profile && changes.snapshot().isEmpty })
    await coordinator.prepare(
      input: .torrentData(Self.makeMultiFileTorrentData(name: "RemovedServer")),
      profile: profile, startImmediately: false)
    await backend.setInventoryHook { changes.record("removed") }
    let outcome = await coordinator.submit(profile: profile)
    #expect(outcome == nil)
    #expect(coordinator.lastError == .serverChanged)
    #expect(await backend.addCallCount == 0)
  }

  @MainActor
  @Test("Two windows reserve all supplied identities", arguments: [true, false])
  func concurrentWindows(dualMagnet: Bool) async throws {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let first = RecordingImportBackend(profile: profile)
    let second = RecordingImportBackend(profile: profile)
    let a = MobileTorrentImportCoordinator(
      backendFactory: { _ in first }, safetyGuardProvider: { MobileSafetyGuard() })
    let b = MobileTorrentImportCoordinator(
      backendFactory: { _ in second }, safetyGuardProvider: { MobileSafetyGuard() })
    let data = Self.makeMultiFileTorrentData(name: "Concurrent")
    let v2 = "xt=urn:btmh:1220" + String(repeating: "c", count: 64)
    let v1 = "xt=urn:btih:" + String(repeating: "d", count: 40)
    let input: MobileImportInput =
      dualMagnet ? .magnetURI("magnet:?\(v1)&\(v2)") : .torrentData(data)
    await a.prepare(input: input, profile: profile, startImmediately: false)
    await b.prepare(input: dualMagnet ? .magnetURI("magnet:?\(v2)") : input, profile: profile)
    await first.setInventoryHook { _ = await b.submit(profile: profile) }
    let outcome = await a.submit(profile: profile)
    #expect(outcome != nil)
    #expect(await first.addCallCount == 1)
    #expect(await second.addCallCount == 0)
    #expect(b.lastError == .duplicateSubmissionInFlight)
    await first.setInventoryHook {}
    b.cancel()
  }

  @MainActor
  private final class SafetyPreference {
    var enabled = false
    func enable() { enabled = true }
  }

  @MainActor
  @Test(
    "Enabling PT while importing blocks the pending active add or delayed start",
    arguments: [false, true])
  func enablePTDuringSubmission(delayedStart: Bool) async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: false)
    let policy = SafetyPreference()
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: policy.enabled) })
    let data = Self.makeMultiFileTorrentData(name: delayedStart ? "Setup" : "Immediate")
    await coordinator.prepare(input: .torrentData(data), profile: profile)
    if delayedStart {
      guard case .preview(let preview) = coordinator.state else {
        Issue.record("Expected preview")
        return
      }
      var selection = preview.fileSelection
      selection.setPriority(.high, for: 0)
      coordinator.updateFileSelection(selection)
      await backend.setPriorityHook { await policy.enable() }
    } else {
      await backend.setInventoryHook { await policy.enable() }
    }
    let result = await coordinator.submit(profile: profile)
    if delayedStart {
      guard case .added(_, let warning) = result else {
        Issue.record("Expected an acknowledged paused transfer")
        return
      }
      #expect(warning != nil)
      #expect(await backend.lastAddedPaused == true)
      #expect(await backend.startedIDs.isEmpty)
    } else {
      #expect(await backend.addCallCount == 0)
    }
  }

  @MainActor
  @Test("PT denial at dispatch keeps file selection and allows a paused add")
  func dispatchPolicyRecovery() async throws {
    let profile = Self.makeProfile()
    let backend = RecordingImportBackend(profile: profile, isPTSafe: false)
    let policy = SafetyPreference()
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: policy.enabled) })
    await coordinator.prepare(
      input: .torrentData(Self.makeMultiFileTorrentData(name: "Recovery")),
      profile: profile, destinationDir: "/chosen")
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    var selection = preview.fileSelection
    selection.setWanted(false, for: 0)
    coordinator.updateFileSelection(selection)
    await backend.setDispatchHook { await policy.enable() }
    _ = await coordinator.submit(profile: profile)
    #expect(await backend.addCallCount == 0)
    guard case .ptSafeModeBlocked = coordinator.lastError,
      case .preview(let retained) = coordinator.state
    else {
      Issue.record("Expected recoverable PT denial")
      return
    }
    #expect(retained.fileSelection == selection)
    #expect(retained.destinationDir == "/chosen")
    coordinator.updateStartImmediately(false)
    _ = await coordinator.submit(profile: profile)
    #expect(await backend.lastAddedPaused == true)
  }
}
