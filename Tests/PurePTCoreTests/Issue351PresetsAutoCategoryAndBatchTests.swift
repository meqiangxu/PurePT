import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #351 Directory Presets, Auto Categories & Safe Batch Actions")
struct Issue351PresetsAutoCategoryAndBatchTests {
  private static func makeProfile(
    id: UUID = UUID(),
    name: String,
    engine: EngineKind,
    presets: [String] = [],
    password: String = "secret-\(UUID().uuidString)"
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: "10.0.0.5",
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: password,
      downloadDirPresets: presets,
      engine: engine
    )
  }

  private static func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    downloadDir: String = "/downloads",
    trackerHost: String = "tracker.example.org",
    seedingSeconds: Int64 = 3600,
    uploadRatio: Double = 0.2,
    isPrivate: Bool = true,
    addedDate: TimeInterval = 1_700_000_000,
    files: [TorrentFile] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: status == .seed ? 1024 : 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(1_000_000 * uploadRatio),
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://\(trackerHost)/announce?passkey=supersecret123",
          host: trackerHost,
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          nextAnnounceTime: 1_700_003_600,
          seederCount: 5,
          leecherCount: 1,
          downloadCount: 20,
          hasAnnounced: true
        )
      ],
      files: files,
      isPrivate: isPrivate,
      secondsSeeding: seedingSeconds
    )
  }

  private actor MockBatchBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "session-1",
      rotationCount: 0
    )

    var sessionConfig: SessionConfig
    var torrents: [Torrent]
    var categories: [TorrentCategory]
    var fileLists: [TorrentID: [TorrentFile]]
    var fetchError: (any Error & Sendable)?
    var categoriesError: (any Error & Sendable)?
    var mutationError: (any Error & Sendable)?
    var setLabelsError: (any Error & Sendable)?
    var failFileListFetch = false

    private(set) var stoppedIDs: [[TorrentID]] = []
    private(set) var startedIDs: [[TorrentID]] = []
    private(set) var removedCalls: [(ids: [TorrentID], deleteLocalData: Bool)] = []
    private(set) var addedLabels: [[String]] = []
    private(set) var addedCategories: [String?] = []
    private(set) var addedDirs: [String?] = []
    private(set) var postAddSetLabelsCalls: [(ids: [TorrentID], labels: [String])] = []
    private(set) var addCallCount = 0

    init(
      profile: ServerProfile,
      torrents: [Torrent] = [],
      categories: [TorrentCategory] = [],
      fileLists: [TorrentID: [TorrentFile]] = [:],
      isPTSafe: Bool = true,
      downloadDir: String = "/downloads"
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.torrents = torrents
      self.categories = categories
      self.fileLists = fileLists
      self.sessionConfig = SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: downloadDir,
        dhtEnabled: !isPTSafe,
        pexEnabled: !isPTSafe,
        lpdEnabled: !isPTSafe
      )
    }

    private var sessionReadHook: (@Sendable () async -> Void)?
    private var safeReadsRemaining: Int?
    private var failSessionRead = false

    func setFailSessionRead(_ fail: Bool) { failSessionRead = fail }
    private(set) var enforcements = 0

    func onSessionRead(_ hook: @escaping @Sendable () async -> Void) {
      sessionReadHook = hook
    }

    func becomeUnsafeAfterOneRead() { safeReadsRemaining = 1 }

    func resetLogin() {
      sessionSyncState = BackendSessionSyncState(sessionID: nil, rotationCount: 0)
    }

    func login() {
      sessionSyncState = BackendSessionSyncState(
        sessionID: "authenticated", rotationCount: sessionSyncState.rotationCount + 1)
    }

    func setTorrents(_ next: [Torrent]) { torrents = next }
    func setCategories(_ next: [TorrentCategory]) { categories = next }
    func setFetchError(_ error: (any Error & Sendable)?) { fetchError = error }
    func setCategoriesError(_ error: (any Error & Sendable)?) { categoriesError = error }
    func setMutationError(_ error: (any Error & Sendable)?) { mutationError = error }
    func setSetLabelsError(_ error: (any Error & Sendable)?) { setLabelsError = error }
    func setRPCVersion(_ version: Int) {
      sessionConfig = SessionConfig(
        version: sessionConfig.version,
        rpcVersion: version,
        downloadDir: sessionConfig.downloadDir,
        dhtEnabled: sessionConfig.dhtEnabled,
        pexEnabled: sessionConfig.pexEnabled,
        lpdEnabled: sessionConfig.lpdEnabled
      )
    }
    func setFailFileListFetch(_ fail: Bool) { failFileListFetch = fail }

    func totalMutationCount() -> Int {
      stoppedIDs.count + startedIDs.count + removedCalls.count
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func getSession() async throws -> SessionConfig {
      if let fetchError { throw fetchError }
      if sessionSyncState.sessionID == nil { login() }
      if failSessionRead { throw TransmissionRPCError.networkError("session unavailable") }
      await sessionReadHook?()
      if let remaining = safeReadsRemaining {
        if remaining == 0 {
          return SessionConfig(
            version: "4.0.6", rpcVersion: 17, downloadDir: "/downloads",
            dhtEnabled: true, pexEnabled: true, lpdEnabled: true)
        }
        safeReadsRemaining = remaining - 1
      }
      return sessionConfig
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }

    func setSession(_ updates: SessionUpdate) async throws {}

    func enforcePTSafeMode() async throws {
      enforcements += 1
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
        activeTorrentCount: torrents.count,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: torrents.count,
        uploadSpeed: 0
      )
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      try await getSessionStats()
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      torrents.map(FleetTorrentSummary.init(torrent:))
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
      if let fetchError { throw fetchError }
      if sessionSyncState.sessionID == nil { login() }
      guard let ids else { return torrents }
      let set = Set(ids)
      return torrents.filter { set.contains($0.id) }
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: try await getTorrents(
          ids: nil,
          includeFiles: false,
          includeFileStats: nil,
          includePeers: false,
          includePieces: false
        ),
        removedIDs: [],
        sessionStats: nil
      )
    }

    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      try await getRecentlyActiveTorrents()
    }

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
      if failFileListFetch {
        throw TransmissionRPCError.networkError("file list unavailable")
      }
      var result: [TorrentID: [TorrentFile]] = [:]
      for id in ids {
        if let list = fileLists[id] {
          result[id] = list
        }
      }
      return result
    }

    func getCategories() async throws -> [TorrentCategory] {
      guard engineKind == .qbittorrent else {
        throw TransmissionRPCError.invalidArgument("Categories unsupported")
      }
      if let categoriesError { throw categoriesError }
      if let fetchError { throw fetchError }
      return categories
    }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      addCallCount += 1
      addedDirs.append(downloadDir)
      addedLabels.append(labels)
      addedCategories.append(nil)
      return AddTorrentResult(
        id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        transmissionID: 1,
        name: "added.iso",
        hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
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
      addCallCount += 1
      addedDirs.append(downloadDir)
      addedLabels.append(labels)
      addedCategories.append(category)
      return AddTorrentResult(
        id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
        transmissionID: 1,
        name: "added.iso",
        hashString: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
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
      addCallCount += 1
      addedDirs.append(downloadDir)
      addedLabels.append(labels)
      addedCategories.append(nil)
      return AddTorrentResult(
        id: TorrentID("cccccccccccccccccccccccccccccccccccccccc"),
        transmissionID: 1,
        name: "magnet.iso",
        hashString: "cccccccccccccccccccccccccccccccccccccccc",
        isDuplicate: false
      )
    }

    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      category: String?,
      autoManaged: Bool?,
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      addCallCount += 1
      addedDirs.append(downloadDir)
      addedLabels.append(labels)
      addedCategories.append(category)
      return AddTorrentResult(
        id: TorrentID("dddddddddddddddddddddddddddddddddddddddd"),
        transmissionID: 1,
        name: "magnet.iso",
        hashString: "dddddddddddddddddddddddddddddddddddddddd",
        isDuplicate: false
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {
      if let mutationError { throw mutationError }
      startedIDs.append(ids ?? [])
    }

    func stopTorrents(ids: [TorrentID]?) async throws {
      if let mutationError { throw mutationError }
      stoppedIDs.append(ids ?? [])
    }

    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}

    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
      if let mutationError { throw mutationError }
      removedCalls.append((ids: ids, deleteLocalData: deleteLocalData))
    }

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
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
      if let setLabelsError { throw setLabelsError }
      postAddSetLabelsCalls.append((ids: ids, labels: labels))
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

  // MARK: - Presets CRUD & Preservation

  @Test("Directory presets CRUD validates safety, preserves credentials, and supports edit/delete")
  func testDirectoryPresetsCRUDAndValidation() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue351-presets")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let profile = Self.makeProfile(
      name: "NAS",
      engine: .qbittorrent,
      presets: ["/data/movies"],
      password: "keep-my-password"
    )
    try store.upsertProfile(profile, credentialUpdate: .set)

    let manager = MobileDirectoryPresetManager(store: store)
    let afterAdd = try manager.addPreset("/data/tv/", to: profile.id)
    #expect(afterAdd == ["/data/movies", "/data/tv"])

    // Reject duplicate, relative, and parent traversal paths.
    #expect(throws: MobileDirectoryPresetError.duplicatePreset("/data/tv")) {
      try manager.addPreset("/data/tv", to: profile.id)
    }
    #expect(throws: MobileDirectoryPresetError.self) {
      try manager.addPreset("relative/dir", to: profile.id)
    }
    #expect(throws: MobileDirectoryPresetError.self) {
      try manager.addPreset("/data/../etc", to: profile.id)
    }

    // Edit preset in place.
    let afterEdit = try manager.editPreset(
      oldPath: "/data/tv",
      to: "/data/series",
      for: profile.id
    )
    #expect(afterEdit == ["/data/movies", "/data/series"])

    // Delete preset.
    let afterDelete = try manager.deletePreset("/data/movies", from: profile.id)
    #expect(afterDelete == ["/data/series"])

    // Credentials remain intact across preset CRUD.
    let loadedPassword = try credentials.loadPassword(for: profile.id)
    #expect(loadedPassword == "keep-my-password")
  }

  @Test("Pending credential cleanup cannot replay stale presets after a successful change")
  func testPresetsDuringPendingEdit() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue351-recovery")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let profile = Self.makeProfile(name: "NAS", engine: .transmission, presets: ["/movies"])
    try store.upsertProfile(profile, credentialUpdate: .set)
    // Committed edit with a staged credential still awaiting cleanup.
    struct Journal: Encodable {
      let profile: ServerProfile
      let stagedPasswordID: UUID
    }
    let journal = Journal(profile: profile, stagedPasswordID: UUID())
    try credentials.savePassword(profile.password, for: journal.stagedPasswordID)
    defaults.set(try JSONEncoder().encode(journal), forKey: "PurePT.pendingServerEdit")
    let manager = MobileDirectoryPresetManager(store: store)
    _ = try manager.addPreset("/tv", to: profile.id)
    try store.recoverPendingEdit()
    let saved = try store.loadPersistedProfilesWithCredentials().profiles.first
    #expect(saved?.downloadDirPresets == ["/movies", "/tv"])
    #expect(saved?.password == profile.password)
    #expect(try credentials.loadPassword(for: journal.stagedPasswordID) == nil)
  }

  @Test("A saved daemon default remains an explicit directory override")
  func testExplicitDefaultPreset() {
    let profile = Self.makeProfile(name: "NAS", engine: .qbittorrent, presets: ["/movies/"])
    let suggestions = DownloadDirectoryCatalog.buildSuggestions(
      sessionDownloadDir: "/movies", savedPresets: profile.downloadDirPresets, discovered: [])
    let picker = MobileDirectoryPresetPickerModel(
      serverProfile: profile, suggestions: suggestions, hasProAccess: true)
    #expect(picker.savedPresetOptions.map(\.path) == ["/movies"])
    #expect(picker.savedPresetOptions.first?.source == .savedPreset)
    #expect(
      picker.resolveStatus(for: "/movies", ruleRequestedPreset: "/movies")
        == .matchedPreset(path: "/movies"))
    #expect(picker.resolveStatus(for: nil, ruleRequestedPreset: "/movies") == .serverDefault)
  }

  @Test("Server edit preserves directory presets and Free picker retains manual entry")
  func testServerEditPreservesPresetsAndFreeManualEntry() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue351-edit")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = Self.makeProfile(
      name: "Seedbox",
      engine: .transmission,
      presets: ["/srv/pt/movies", "/srv/pt/music"],
      password: "pw"
    )
    try store.upsertProfile(profile, credentialUpdate: .set)

    let controller = SingleServerProfileController(store: store)
    var draft = ServerEndpointDraft(editing: profile, hasStoredPassword: true)
    draft.name = "Seedbox v2"
    let result = await controller.saveServer(
      draft: draft,
      mode: .edit(existingID: profile.id),
      existingProfile: profile,
      verifyConnection: false,
      allowMultipleProfiles: true
    )
    guard case .success(let saved) = result else {
      Issue.record("Expected edit save to succeed")
      return
    }
    #expect(saved.state.profile.name == "Seedbox v2")
    #expect(saved.state.profile.downloadDirPresets == ["/srv/pt/movies", "/srv/pt/music"])

    let freePicker = MobileDirectoryPresetPickerModel(
      serverProfile: saved.state.profile,
      sessionDownloadDir: "/srv/downloads",
      hasProAccess: false
    )
    #expect(freePicker.allowsManualEntry)
    #expect(freePicker.resolveStatus(for: "/srv/manual") == .manualEntry(path: "/srv/manual"))
    #expect(
      freePicker.resolveStatus(for: "/srv/downloads", ruleRequestedPreset: "/srv/deleted")
        == .missingPreset(requestedPath: "/srv/deleted", fallbackDir: "/srv/downloads")
    )
  }

  // MARK: - Auto Category Rules, Overlap, Unavailable Categories & Missing Presets

  @Test("Overlapping rules resolve deterministically and surface shadowed rules")
  func testOverlappingRulesDeterministicWinner() {
    let server = Self.makeProfile(
      name: "qB",
      engine: .qbittorrent,
      presets: ["/data/movies", "/data/uhd"]
    )
    let globalRule = MobileAutoCategoryRule(
      name: "Global Tracker Rule",
      priority: 50,
      serverID: nil,
      trackerHost: "tracker.example.org",
      trackerMatchKind: .domainSuffix,
      category: "Movies",
      labels: ["global"]
    )
    let specificRule = MobileAutoCategoryRule(
      name: "Server UHD Rule",
      priority: 50,
      serverID: server.id,
      trackerHost: "sub.tracker.example.org",
      trackerMatchKind: .exact,
      nameKeywords: ["2160p", "REMUX"],
      keywordMatchMode: .all,
      category: "UHD",
      labels: ["4k"],
      directoryPreset: "/data/uhd"
    )
    let lowPriorityRule = MobileAutoCategoryRule(
      name: "Fallback Movies",
      priority: 100,
      nameKeywords: ["2160p"],
      category: "Movies"
    )

    let preview = MobileAutoCategoryResolver.resolve(
      trackerHosts: ["sub.tracker.example.org"],
      torrentName: "Example.Film.2026.2160p.REMUX.mkv",
      filePaths: [],
      serverProfile: server,
      capabilities: .qbittorrent,
      sessionDownloadDir: "/data/default",
      availableCategories: [
        TorrentCategory(name: "Movies", savePath: "/data/movies"),
        TorrentCategory(name: "UHD", savePath: "/data/uhd"),
      ],
      rules: [lowPriorityRule, globalRule, specificRule]
    )

    #expect(preview.winningRuleID == specificRule.id)
    #expect(preview.winningRuleName == "Server UHD Rule")
    #expect(preview.shadowedRuleNames == ["Global Tracker Rule", "Fallback Movies"])
    #expect(preview.hasOverlappingRules)
    #expect(preview.resolvedCategory == "UHD")
    #expect(preview.resolvedLabels == ["4k"])
    #expect(preview.resolvedDirectoryPreset == "/data/uhd")
    #expect(preview.presetStatus == .matchedPreset(path: "/data/uhd"))
  }

  @Test("Unavailable category, Transmission fallback, and missing preset degrade safely")
  func testUnavailableCategoryBackendFallbackAndMissingPreset() throws {
    let qbServer = Self.makeProfile(
      name: "qB Server",
      engine: .qbittorrent,
      presets: ["/data/existing"]
    )
    let qbRule = MobileAutoCategoryRule(
      name: "Anime Rule",
      trackerHost: "anime.example.org",
      category: "Anime",
      labels: ["hd"],
      directoryPreset: "/data/deleted-preset"
    )

    let qbPreview = MobileAutoCategoryResolver.resolve(
      trackerHosts: ["anime.example.org"],
      torrentName: "Show.S01.mkv",
      filePaths: [],
      serverProfile: qbServer,
      capabilities: .qbittorrent,
      sessionDownloadDir: "/data/default",
      availableCategories: [TorrentCategory(name: "Movies", savePath: "/data/movies")],
      rules: [qbRule]
    )
    #expect(qbPreview.resolvedCategory == nil)
    #expect(
      qbPreview.categoryStatus
        == .unavailableOnServer(requestedCategory: "Anime", availableCategories: ["Movies"])
    )
    #expect(qbPreview.resolvedDirectoryPreset == nil)
    #expect(
      qbPreview.presetStatus
        == .missingPreset(requestedPath: "/data/deleted-preset", fallbackDir: "/data/default")
    )
    #expect(qbPreview.resolvedLabels == ["hd"])
    #expect(!qbPreview.notices.isEmpty)

    // Transmission does not support categories: fallback label is applied instead.
    let trServer = Self.makeProfile(
      name: "TR Server",
      engine: .transmission,
      presets: ["/data/existing"]
    )
    let trRule = MobileAutoCategoryRule(
      name: "TR Movies",
      trackerHost: "movies.example.org",
      category: "Movies",
      labels: ["pt"],
      fallbackLabelWhenCategoryUnsupported: "cat-movies"
    )
    let trPreview = MobileAutoCategoryResolver.resolve(
      trackerHosts: ["movies.example.org"],
      torrentName: "Movie.mkv",
      filePaths: [],
      serverProfile: trServer,
      capabilities: .transmission,
      sessionDownloadDir: "/data/default",
      availableCategories: nil,
      rules: [trRule]
    )
    #expect(trPreview.resolvedCategory == nil)
    #expect(
      trPreview.categoryStatus
        == .unsupportedByBackend(requestedCategory: "Movies", fallbackLabel: "cat-movies")
    )
    #expect(trPreview.resolvedLabels == ["pt", "cat-movies"])
  }

  @Test("Import fails closed if selected category disappears before submit or is unsupported")
  func testImportCategoryValidationBeforeSubmit() async throws {
    let qbProfile = Self.makeProfile(name: "qB", engine: .qbittorrent, presets: ["/downloads/tv"])
    let qbBackend = MockBatchBackend(
      profile: qbProfile,
      categories: [TorrentCategory(name: "TV", savePath: "/downloads/tv")]
    )
    let magnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&dn=TestShow&tr=https%3A%2F%2Ftv.example.org%2Fannounce"
    let rule = MobileAutoCategoryRule(
      name: "TV Rule",
      trackerHost: "tv.example.org",
      category: "TV",
      labels: ["series"],
      directoryPreset: "/downloads/tv"
    )
    let safetyGuard = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: qbBackend,
      safetyGuard: safetyGuard,
      autoCategoryRules: [rule],
      enableAutoClassification: true
    )
    #expect(preview.selectedCategory == "TV")
    #expect(preview.selectedLabels == ["series"])
    #expect(preview.destinationDir == "/downloads/tv")

    // Category vanishes on server before submit -> fail closed with 0 adds.
    await qbBackend.setCategories([])
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview,
        using: qbBackend,
        safetyGuard: safetyGuard
      )
      Issue.record("Expected unavailableCategory error")
    } catch let error {
      #expect(error == .unavailableCategory("TV"))
    }
    #expect(await qbBackend.addCallCount == 0)

    // User overrides category to nil before submitting -> succeeds with labels.
    let overridden = preview.withCategory(nil).withLabels(["manual-label"])
    let outcome = try await MobileTorrentImporter.submit(
      preview: overridden,
      using: qbBackend,
      safetyGuard: safetyGuard
    )
    guard case .added = outcome else {
      Issue.record("Expected .added outcome")
      return
    }
    #expect(await qbBackend.addCallCount == 1)
    #expect(await qbBackend.addedCategories == [nil])
    #expect(await qbBackend.addedLabels == [["manual-label"]])

    // Transmission rejects forced category override with 0 adds.
    let trProfile = Self.makeProfile(name: "TR", engine: .transmission)
    let trBackend = MockBatchBackend(profile: trProfile)
    let trPreview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: trBackend,
      safetyGuard: safetyGuard
    )
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: trPreview.withCategory("TV"),
        using: trBackend,
        safetyGuard: safetyGuard
      )
      Issue.record("Expected unsupportedCategory error")
    } catch let error {
      #expect(error == .unsupportedCategory("TV"))
    }
    #expect(await trBackend.addCallCount == 0)
  }

  @Test("Auto-category rules store fails closed on corrupt JSON")
  func testAutoCategoryRulesFailClosedOnCorruptJSON() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue351-rules")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    defaults.set(Data("{not-json".utf8), forKey: AppPersistenceKeys.mobileAutoCategoryRules)
    #expect(throws: PurePTStoreError.self) {
      try store.loadMobileAutoCategoryRulesStrict()
    }
    let validRule = MobileAutoCategoryRule(
      name: "Valid",
      trackerHost: "tracker.example.org",
      labels: ["ok"]
    )
    #expect(throws: PurePTStoreError.self) {
      try store.saveMobileAutoCategoryRules([validRule])
    }
  }

  // MARK: - Safe Batch Actions (Mixed Server, Offline, Protected, Retry, Cancel)

  @Test(
    "Mixed-server batch blocks protected task, isolates offline server, and retries only failed")
  @MainActor
  func testMixedServerBatchPartialFailureAndRetry() async {
    let serverAProfile = Self.makeProfile(name: "Alpha TR", engine: .transmission)
    let serverBProfile = Self.makeProfile(name: "Beta qB", engine: .qbittorrent)

    let eligibleAHash = "1111111111111111111111111111111111111111"
    let protectedAHash = "2222222222222222222222222222222222222222"
    let offlineBHash = "3333333333333333333333333333333333333333"

    let eligibleA = Self.makeTorrent(
      hash: eligibleAHash,
      name: "safe-ubuntu.iso",
      status: .seed,
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0
    )
    let protectedA = Self.makeTorrent(
      hash: protectedAHash,
      name: "hr-protected.mkv",
      status: .seed,
      seedingSeconds: 600,
      uploadRatio: 0.1
    )
    let taskB = Self.makeTorrent(
      hash: offlineBHash,
      name: "beta-release.iso",
      status: .seed,
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0
    )

    let backendA = MockBatchBackend(profile: serverAProfile, torrents: [eligibleA, protectedA])
    let backendB = MockBatchBackend(profile: serverBProfile, torrents: [taskB])
    await backendB.setFetchError(TransmissionRPCError.networkError("offline"))

    let hrPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true
    )

    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { id in
        if id == serverAProfile.id {
          return MobileBatchResolvedServer(profile: serverAProfile, backend: backendA)
        }
        if id == serverBProfile.id {
          return MobileBatchResolvedServer(profile: serverBProfile, backend: backendB)
        }
        return nil
      },
      safetyGuardProvider: {
        MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: hrPolicy)
      }
    )

    let targets = [
      MobileBatchTarget(
        serverID: serverAProfile.id,
        torrentID: eligibleA.id,
        name: eligibleA.name,
        observedStatus: .seed
      ),
      MobileBatchTarget(
        serverID: serverAProfile.id,
        torrentID: protectedA.id,
        name: protectedA.name,
        observedStatus: .seed
      ),
      MobileBatchTarget(
        serverID: serverBProfile.id,
        torrentID: taskB.id,
        name: taskB.name,
        observedStatus: .seed
      ),
    ]

    await coordinator.preparePreview(action: .pause, targets: targets)
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview state")
      return
    }
    #expect(preview.serverGroups.count == 2)
    #expect(preview.totalEligibleCount == 1)
    #expect(preview.totalBlockedCount == 2)
    #expect(preview.hasOfflineServer)

    let result = await coordinator.executeConfirmedPreview()
    guard let result else {
      Issue.record("Expected execution result")
      return
    }
    #expect(result.succeededCount == 1)
    #expect(result.blockedCount == 1)
    #expect(result.failedCount == 1)
    #expect(result.hasPartialFailure)
    #expect(result.retryableTargets.map(\.torrentID) == [taskB.id])

    // Server A received ONLY eligibleA — never protectedA!
    #expect(await backendA.stoppedIDs == [[eligibleA.id]])
    // Server B was offline -> 0 mutating RPCs sent.
    #expect(await backendB.totalMutationCount() == 0)

    // A first retry while still offline must allow another safety check after reconnection.
    await coordinator.prepareRetryForFailedItems()
    guard case .preview(let offline) = coordinator.state else {
      Issue.record("Expected an offline retry preview")
      return
    }
    #expect(offline.isRetryPreview && !offline.canExecute)
    #expect(offline.originalTargets.map(\.torrentID) == [taskB.id])
    #expect(await coordinator.executeConfirmedPreview() == nil)

    // Bring Server B online and retry ONLY failed items.
    await backendB.setFetchError(nil)
    await coordinator.prepareRetryForFailedItems()
    guard case .preview(let retryPreview) = coordinator.state else {
      Issue.record("Expected retry preview state")
      return
    }
    #expect(retryPreview.isRetryPreview)
    #expect(retryPreview.totalSelectedCount == 1)
    #expect(retryPreview.serverGroups.map(\.serverID) == [serverBProfile.id])

    let retryResult = await coordinator.executeConfirmedPreview()
    #expect(retryResult?.succeededCount == 1)
    // Server A MUST NOT receive a repeated command.
    #expect(await backendA.stoppedIDs == [[eligibleA.id]])
    #expect(await backendB.stoppedIDs == [[taskB.id]])
  }

  @Test("Removal separates task removal from data deletion and blocks cross-seed collision")
  @MainActor
  func testRemovalSeparationAndCollisionFailClosed() async {
    let profile = Self.makeProfile(name: "Storage", engine: .transmission)
    let targetFile = [
      TorrentFile(name: "shared/movie.mkv", length: 500_000, bytesCompleted: 500_000)
    ]
    let target = Self.makeTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "shared-movie",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: targetFile
    )
    let sibling = Self.makeTorrent(
      hash: "5555555555555555555555555555555555555555",
      name: "shared-movie-sibling",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: targetFile
    )
    let backend = MockBatchBackend(
      profile: profile,
      torrents: [target, sibling],
      fileLists: [target.id: targetFile, sibling.id: targetFile]
    )
    await backend.setFailFileListFetch(true)

    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )

    let batchTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: target.id,
      name: target.name,
      observedStatus: .seed
    )

    // Remove task only (keep files) -> eligible.
    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false), targets: [batchTarget])
    guard case .preview(let keepPreview) = coordinator.state else {
      Issue.record("Expected keep-files preview")
      return
    }
    #expect(keepPreview.totalEligibleCount == 1)

    // Toggle to delete remote data -> populated files detect cross-seed collision and block.
    await coordinator.switchRemovalDeleteLocalData(true)
    guard case .preview(let collisionPreview) = coordinator.state else {
      Issue.record("Expected delete-data collision preview")
      return
    }
    #expect(collisionPreview.totalEligibleCount == 0)
    #expect(collisionPreview.totalBlockedCount == 1)
    #expect(
      collisionPreview.serverGroups.first?.items.first?.blockReason
        == .crossSeedCollision(siblingNames: ["shared-movie-sibling"], count: 1)
    )
    #expect(!collisionPreview.canExecute)

    let blockedRun = await coordinator.executeConfirmedPreview()
    #expect(blockedRun == nil)
    #expect(await backend.removedCalls.isEmpty)

    // Uncached files + failing file-list fetch -> fail-closed incomplete collision check.
    let uncachedTarget = Self.makeTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "shared-movie",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: []
    )
    let uncachedSibling = Self.makeTorrent(
      hash: "5555555555555555555555555555555555555555",
      name: "shared-movie-sibling",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: []
    )
    await backend.setTorrents([uncachedTarget, uncachedSibling])
    await coordinator.preparePreview(
      action: .remove(deleteLocalData: true),
      targets: [batchTarget]
    )
    guard case .preview(let incompletePreview) = coordinator.state else {
      Issue.record("Expected incomplete collision preview")
      return
    }
    #expect(incompletePreview.totalEligibleCount == 0)
    #expect(incompletePreview.totalBlockedCount == 1)
    #expect(incompletePreview.hasIncompleteCollisionCheck)
    #expect(!incompletePreview.canExecute)
    #expect(await coordinator.executeConfirmedPreview() == nil)
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Resume verifies discovery flags after inventory even on an established session")
  @MainActor
  func testResumeAfterSettingsChange() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let row = Self.makeTorrent(
      hash: String(repeating: "a", count: 40), name: "movie", status: .stopped, isPrivate: false)
    let backend = MockBatchBackend(profile: profile, torrents: [row])
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) })
    let targets = [MobileBatchTarget(serverID: profile.id, torrentID: row.id, name: row.name)]
    await batch.preparePreview(action: .resume, targets: targets)
    await backend.becomeUnsafeAfterOneRead()
    let result = await batch.executeConfirmedPreview()
    #expect(result?.blockedCount == 1)
    #expect(await backend.startedIDs.isEmpty)
    #expect(await backend.enforcements == 0)
    #expect(result?.retryableTargets.isEmpty == true)
  }

  @Test(
    "An interrupted PT read before dispatch retries only after fresh confirmation",
    arguments: [false, true])
  @MainActor
  func testRetryDisconnectedResume(duringFinalCheck: Bool) async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let row = Self.makeTorrent(
      hash: String(repeating: "d", count: 40), name: "movie", status: .stopped, isPrivate: false)
    let backend = MockBatchBackend(profile: profile, torrents: [row])
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    let targets = [MobileBatchTarget(serverID: profile.id, torrentID: row.id, name: row.name)]
    await batch.preparePreview(action: .resume, targets: targets)
    if duringFinalCheck {
      batch.beforeServerDispatch = { _, _ in await backend.setFailSessionRead(true) }
    } else {
      await backend.setFailSessionRead(true)
    }
    let result = await batch.executeConfirmedPreview()
    #expect(result?.failedCount == 1)
    #expect(result?.retryableTargets == targets)
    #expect(await backend.startedIDs.isEmpty)
    batch.beforeServerDispatch = nil
    await backend.setFailSessionRead(false)
    await batch.prepareRetryForFailedItems()
    #expect(await backend.startedIDs.isEmpty)
    let retried = await batch.executeConfirmedPreview()
    #expect(retried?.succeededCount == 1)
    #expect(await backend.startedIDs == [[row.id]])
  }

  @Test("Removal mode switches preserve distinct titles and stable password masking")
  @MainActor
  func testRemovalTitleIdentity() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission, password: "E")
    let rows = ["Basic Mathematics", "Basic Instinct.mkv", "Episode"].enumerated().map {
      index, name in
      Self.makeTorrent(
        hash: String(repeating: String(index + 1), count: 40), name: name, isPrivate: false)
    }
    let backend = MockBatchBackend(profile: profile, torrents: rows)
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    let targets = rows.map {
      MobileBatchTarget(serverID: profile.id, torrentID: $0.id, name: $0.name)
    }
    await batch.preparePreview(action: .remove(deleteLocalData: false), targets: targets)
    func titles() -> [String] {
      guard case .preview(let preview) = batch.state else { return [] }
      return preview.originalTargets.map(\.redactedName)
    }
    let initial = titles()
    #expect(initial.prefix(2) == ["Basic Mathematics", "Basic Instinct.mkv"])
    #expect(initial.last?.contains("Episode") == false)
    await batch.switchRemovalDeleteLocalData(true)
    #expect(titles() == initial)
    await batch.switchRemovalDeleteLocalData(false)
    #expect(titles() == initial)
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Batch preview and results redact the server password in names and proxy paths")
  @MainActor
  func testBatchServerSecrets() async throws {
    var draft = Self.makeProfile(name: "NAS bluebird", engine: .transmission, password: "bluebird")
    draft.rpcPath = "/bluebird/rpc"
    let profile = draft
    let row = Self.makeTorrent(
      hash: String(repeating: "b", count: 40), name: "movie-bluebird", status: .stopped,
      isPrivate: false)
    let backend = MockBatchBackend(profile: profile, torrents: [row])
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    await batch.preparePreview(
      action: .resume,
      targets: [
        MobileBatchTarget(serverID: profile.id, torrentID: row.id, name: row.name)
      ])
    guard case .preview(let preview) = batch.state else {
      Issue.record("Expected preview")
      return
    }
    let group = try #require(preview.serverGroups.first)
    #expect(!group.serverName.contains(profile.password))
    #expect(!group.redactedEndpoint.contains(profile.password))
    #expect(group.items.first?.target.redactedName == "movie-REDACTED")
    #expect(preview.originalTargets.first?.redactedName == "movie-REDACTED")
    let result = await batch.executeConfirmedPreview()
    #expect(result?.succeededCount == 1)
    #expect(result?.serverResults.first?.serverName.contains(profile.password) == false)
    #expect(result?.allOutcomes.first?.target.redactedName == "movie-REDACTED")
    #expect(await backend.startedIDs == [[row.id]])
  }

  @Test("Batch resume blocks all tasks when PT Safe Mode is unsafe and sends zero start RPCs")
  @MainActor
  func testBatchResumeBlockedByPTSafeMode() async {
    let profile = Self.makeProfile(name: "Unsafe TR", engine: .transmission)
    let paused = Self.makeTorrent(
      hash: "7777777777777777777777777777777777777777",
      name: "paused.iso",
      status: .stopped
    )
    let backend = MockBatchBackend(profile: profile, torrents: [paused], isPTSafe: false)
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )
    let target = MobileBatchTarget(
      serverID: profile.id,
      torrentID: paused.id,
      name: paused.name,
      observedStatus: .stopped
    )

    // Override enforcePTSafeMode to fail so PT Safe Mode remains unsafe.
    let failingSafeBackend = UnsafePTSafeBackend(profile: profile, torrents: [paused])
    let safeCoordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in
        MobileBatchResolvedServer(profile: profile, backend: failingSafeBackend)
      },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )
    await safeCoordinator.preparePreview(action: .resume, targets: [target])
    guard case .preview(let preview) = safeCoordinator.state else {
      Issue.record("Expected resume preview")
      return
    }
    #expect(preview.totalEligibleCount == 0)
    #expect(preview.totalBlockedCount == 1)
    #expect(!preview.canExecute)
    #expect(await safeCoordinator.executeConfirmedPreview() == nil)
    #expect(await failingSafeBackend.startedCount == 0)

    // Keep unused variable check clean by verifying healthy auto-enforcement backend too.
    await coordinator.preparePreview(action: .resume, targets: [target])
    guard case .preview(let enforcedPreview) = coordinator.state else {
      Issue.record("Expected enforced preview")
      return
    }
    #expect(enforcedPreview.totalEligibleCount == 1)
  }

  private actor UnsafePTSafeBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind = .transmission
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "unsafe-session",
      rotationCount: 0
    )
    private let torrents: [Torrent]
    private(set) var startedCount = 0

    init(profile: ServerProfile, torrents: [Torrent]) {
      self.currentProfile = profile
      self.torrents = torrents
    }

    func updateProfile(_ newProfile: ServerProfile) { currentProfile = newProfile }
    func clearSession() {}
    func getSession() async throws -> SessionConfig {
      SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: true,
        lpdEnabled: true
      )
    }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }
    func setSession(_ updates: SessionUpdate) async throws {
      throw TransmissionRPCError.rpcError(result: "permission denied")
    }
    func enforcePTSafeMode() async throws {
      throw TransmissionRPCError.rpcError(result: "permission denied")
    }
    func getSessionStats() async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: torrents.count,
        torrentCount: torrents.count,
        uploadSpeed: 0
      )
    }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      try await getSessionStats()
    }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      torrents.map(FleetTorrentSummary.init(torrent:))
    }
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000)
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
      TorrentDeltaResponse(torrents: torrents, removedIDs: [], sessionStats: nil)
    }
    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      try await getRecentlyActiveTorrents()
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
        id: TorrentID("8888888888888888888888888888888888888888"),
        transmissionID: 1,
        name: "stub",
        hashString: "8888888888888888888888888888888888888888",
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
        id: TorrentID("9999999999999999999999999999999999999999"),
        transmissionID: 1,
        name: "stub",
        hashString: "9999999999999999999999999999999999999999",
        isDuplicate: false
      )
    }
    func startTorrents(ids: [TorrentID]?) async throws { startedCount += 1 }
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

  private final class RecordingTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(path: String, body: String)] = []
    private let handler: @Sendable (URLRequest, String) throws -> (Data, URLResponse)

    init(_ handler: @escaping @Sendable (URLRequest, String) throws -> (Data, URLResponse)) {
      self.handler = handler
    }

    func snapshot() -> [(path: String, body: String)] {
      lock.withLock { requests }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      lock.withLock {
        requests.append((request.url?.path ?? "", bodyText))
      }
      return try handler(request, bodyText)
    }
  }

  @Test("QBittorrentBackend.addForMobileSetup forwards labels and category and deletes only marker")
  func testQBittorrentAddForMobileSetupForwardsCategoryAndLabels() async throws {
    func bencodeString(_ value: String) -> Data {
      let bytes = Data(value.utf8)
      return Data("\(bytes.count):".utf8) + bytes
    }
    func bencodeInt(_ value: Int) -> Data {
      Data("i\(value)e".utf8)
    }
    func bencodeDict(_ entries: [(String, Data)]) -> Data {
      var out = Data("d".utf8)
      for (key, value) in entries.sorted(by: { $0.0 < $1.0 }) {
        out.append(bencodeString(key))
        out.append(value)
      }
      out.append(Data("e".utf8))
      return out
    }
    let info = bencodeDict([
      ("length", bencodeInt(4096)),
      ("name", bencodeString("sample.iso")),
      ("piece length", bencodeInt(16384)),
      ("pieces", Data("20:".utf8) + Data(repeating: 0x11, count: 20)),
    ])
    let torrentData = bencodeDict([
      ("announce", bencodeString("https://tracker.example.org/announce")),
      ("info", info),
    ])
    let metadata = try TorrentFileParser.parse(data: torrentData)
    let infoHash = try #require(metadata.infoHash)
    let capturedMarker = LockedMarker()

    let transport = RecordingTransport { request, body in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: nil,
          headerFields: url.path.hasSuffix("/auth/login")
            ? ["Set-Cookie": "SID=test-sid; Path=/"] : nil
        )
      )
      switch url.path {
      case "/api/v2/auth/login":
        return (Data("Ok.".utf8), response)
      case "/api/v2/app/version":
        return (Data("v5.2.0".utf8), response)
      case "/api/v2/app/webapiVersion":
        return (Data("2.15.0".utf8), response)
      case "/api/v2/torrents/add":
        if let tagHeader = body.range(of: "name=\"tags\"\r\n\r\n") {
          let afterHeader = body[tagHeader.upperBound...]
          if let range = afterHeader.range(of: "PurePT-[A-Fa-f0-9-]+", options: .regularExpression)
          {
            capturedMarker.set(String(afterHeader[range]))
          }
        }
        return (Data("Ok.".utf8), response)
      case "/api/v2/torrents/info":
        let marker = capturedMarker.get() ?? ""
        let payload = """
          [{"hash":"\(infoHash)","name":"sample.iso","tags":"hd, \(marker)"}]
          """
        return (Data(payload.utf8), response)
      case "/api/v2/torrents/deleteTags":
        return (Data(), response)
      default:
        return (Data(), response)
      }
    }

    let profile = Self.makeProfile(name: "qB 5.2", engine: .qbittorrent)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let added = try await backend.addForMobileSetup(
      metadata: metadata,
      downloadDir: "/downloads/movies",
      labels: ["hd"],
      category: "Movies",
      unwanted: [],
      canSubmit: { true }
    )
    #expect(added?.isDuplicate == false)

    let recorded = transport.snapshot()
    let addRequest = try #require(recorded.first { $0.path == "/api/v2/torrents/add" })
    #expect(addRequest.body.contains("Movies"))
    #expect(addRequest.body.contains("hd"))
    #expect(addRequest.body.contains("PurePT-"))
    let marker = try #require(capturedMarker.get())

    let deleteRequest = try #require(recorded.first { $0.path == "/api/v2/torrents/deleteTags" })
    #expect(deleteRequest.body.contains(marker))
    #expect(!deleteRequest.body.contains("hd"))
  }

  private final class LockedMarker: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ next: String) { lock.withLock { value = next } }
    func get() -> String? { lock.withLock { value } }
  }

  @Test("Category without preset omits savepath and transport error is not unavailableCategory")
  func testCategoryOmitsSavePathAndTransportErrorPreserved() async throws {
    let qbProfile = Self.makeProfile(name: "qB", engine: .qbittorrent, presets: [])
    let qbBackend = MockBatchBackend(
      profile: qbProfile,
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      downloadDir: "/default"
    )
    let magnet =
      "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      + "&dn=Film&tr=https%3A%2F%2Fmovies.example.org%2Fannounce"
    let rule = MobileAutoCategoryRule(
      name: "Movies Rule",
      trackerHost: "movies.example.org",
      category: "Movies",
      labels: ["hd"]
    )
    let safetyGuard = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: qbBackend,
      safetyGuard: safetyGuard,
      autoCategoryRules: [rule],
      enableAutoClassification: true
    )
    #expect(!preview.isDestinationExplicitOrPreset)
    #expect(preview.selectedCategory == "Movies")

    // Transport error during live category verification -> .submissionFailed (not unavailable).
    await qbBackend.setCategoriesError(TransmissionRPCError.networkError("timeout"))
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview,
        using: qbBackend,
        safetyGuard: safetyGuard
      )
      Issue.record("Expected submissionFailed error")
    } catch let error {
      guard case .submissionFailed = error else {
        Issue.record("Expected .submissionFailed, got \(error)")
        return
      }
    }
    #expect(await qbBackend.addCallCount == 0)

    // Healthy verification -> omits downloadDir so qBittorrent uses category savePath.
    await qbBackend.setCategoriesError(nil)
    let outcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: qbBackend,
      safetyGuard: safetyGuard
    )
    guard case .added = outcome else {
      Issue.record("Expected .added outcome")
      return
    }
    #expect(await qbBackend.addedCategories == ["Movies"])
    #expect(await qbBackend.addedDirs == [nil])
  }

  @Test("Transmission RPC v16 applies labels post-add and surfaces warning on label failure")
  func testTransmissionRPCv16PostAddLabelFallback() async throws {
    let trProfile = Self.makeProfile(name: "TR 3.0", engine: .transmission)
    let trBackend = MockBatchBackend(profile: trProfile)
    await trBackend.setRPCVersion(16)
    let magnet =
      "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      + "&dn=Show&tr=https%3A%2F%2Ftv.example.org%2Fannounce"
    let rule = MobileAutoCategoryRule(
      name: "TV Fallback",
      trackerHost: "tv.example.org",
      category: "TV",
      labels: ["series"],
      fallbackLabelWhenCategoryUnsupported: "cat-tv"
    )
    let safetyGuard = MobileSafetyGuard(ptSafeModeEnabled: true)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(magnet),
      startImmediately: false,
      using: trBackend,
      safetyGuard: safetyGuard,
      autoCategoryRules: [rule],
      enableAutoClassification: true
    )

    let outcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: trBackend,
      safetyGuard: safetyGuard
    )
    guard case .added = outcome else {
      Issue.record("Expected .added")
      return
    }
    #expect(await trBackend.addedLabels == [[]])
    let calls = await trBackend.postAddSetLabelsCalls
    #expect(calls.count == 1)
    #expect(calls.first?.labels == ["series", "cat-tv"])

    await trBackend.setSetLabelsError(TransmissionRPCError.rpcError(result: "labels denied"))
    let warnOutcome = try await MobileTorrentImporter.submit(
      preview: preview,
      using: trBackend,
      safetyGuard: safetyGuard
    )
    guard case .added(_, let warningMessage) = warnOutcome else {
      Issue.record("Expected .added with warning")
      return
    }
    #expect(warningMessage?.contains("labels denied") == true)
  }

  @Test("Multi-restriction batch removal preserves H&R, collision, and sibling warnings")
  @MainActor
  func testMultiRestrictionBatchRemovalPreservesAllReasons() async {
    let profile = Self.makeProfile(name: "CrossSeed", engine: .transmission, password: "bluebird")
    let files = [TorrentFile(name: "shared/film.mkv", length: 500_000, bytesCompleted: 500_000)]
    let target = Self.makeTorrent(
      hash: "9999999999999999999999999999999999999991",
      name: "target-film",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100,
      uploadRatio: 0.1,
      files: files
    )
    let sibling = Self.makeTorrent(
      hash: "9999999999999999999999999999999999999992",
      name: "sibling-film-bluebird",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100,
      uploadRatio: 0.1,
      files: files
    )
    let backend = MockBatchBackend(
      profile: profile,
      torrents: [target, sibling],
      fileLists: [target.id: files, sibling.id: files]
    )
    let hrPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true
    )
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: {
        MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: hrPolicy)
      }
    )
    let batchTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: target.id,
      name: target.name,
      observedStatus: .seed
    )
    await coordinator.preparePreview(
      action: .remove(deleteLocalData: true),
      targets: [batchTarget]
    )
    guard case .preview(let preview) = coordinator.state,
      let item = preview.serverGroups.first?.items.first
    else {
      Issue.record("Expected preview item")
      return
    }
    let hasHR = item.blockReasons.contains {
      if case .hitAndRunRemovalWarning = $0 { return true }
      return false
    }
    let hasCollision = item.blockReasons.contains {
      if case .crossSeedCollision = $0 { return true }
      return false
    }
    let hasSiblingHR = item.blockReasons.contains {
      if case .siblingHitAndRunProtected = $0 { return true }
      return false
    }
    #expect(hasHR)
    #expect(hasCollision)
    #expect(hasSiblingHR)
    for reason in item.blockReasons {
      #expect(!reason.localizedDescription.contains(profile.password))
    }
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Sibling H&R warning names the exact protected sibling when an earlier sibling is safe")
  @MainActor
  func testSiblingHRWarningAttributesProtectedSiblingByID() async {
    let profile = Self.makeProfile(name: "MultiSibling", engine: .transmission)
    let files = [TorrentFile(name: "shared/show.mkv", length: 500_000, bytesCompleted: 500_000)]
    let target = Self.makeTorrent(
      hash: "8888888888888888888888888888888888888881",
      name: "target-show",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: files
    )
    let safeSibling = Self.makeTorrent(
      hash: "8888888888888888888888888888888888888882",
      name: "alpha-safe-sibling",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0,
      files: files
    )
    let protectedSibling = Self.makeTorrent(
      hash: "8888888888888888888888888888888888888883",
      name: "zeta-protected-sibling",
      status: .seed,
      downloadDir: "/downloads",
      seedingSeconds: 120,
      uploadRatio: 0.05,
      files: files
    )
    let backend = MockBatchBackend(
      profile: profile,
      torrents: [target, safeSibling, protectedSibling],
      fileLists: [
        target.id: files,
        safeSibling.id: files,
        protectedSibling.id: files,
      ]
    )
    let hrPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true
    )
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: {
        MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: hrPolicy)
      }
    )
    let batchTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: target.id,
      name: target.name,
      observedStatus: .seed
    )
    await coordinator.preparePreview(
      action: .remove(deleteLocalData: true),
      targets: [batchTarget]
    )
    guard case .preview(let preview) = coordinator.state,
      let item = preview.serverGroups.first?.items.first
    else {
      Issue.record("Expected preview item")
      return
    }
    let siblingNames = item.blockReasons.compactMap { reason -> String? in
      if case .siblingHitAndRunProtected(let name, _) = reason {
        return name
      }
      return nil
    }
    #expect(siblingNames == ["zeta-protected-sibling"])
    #expect(!siblingNames.contains("alpha-safe-sibling"))
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("In-flight batch cancellation prevents dispatch to cancelled servers")
  @MainActor
  func testInFlightBatchCancellationPreventsDispatch() async {
    let serverA = Self.makeProfile(name: "A", engine: .transmission)
    let serverB = Self.makeProfile(name: "B", engine: .transmission)
    let taskA = Self.makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1",
      name: "a.iso",
      status: .seed,
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0
    )
    let taskB = Self.makeTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb2",
      name: "b.iso",
      status: .seed,
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0
    )
    let backendA = MockBatchBackend(profile: serverA, torrents: [taskA])
    let backendB = MockBatchBackend(profile: serverB, torrents: [taskB])
    let coordinator = MobileBatchActionCoordinator(
      maxConcurrentServers: 1,
      resolveServer: { id in
        if id == serverA.id {
          return MobileBatchResolvedServer(profile: serverA, backend: backendA)
        }
        if id == serverB.id {
          return MobileBatchResolvedServer(profile: serverB, backend: backendB)
        }
        return nil
      },
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )
    coordinator.beforeServerDispatch = { _, _ in
      await MainActor.run {
        coordinator.cancel()
      }
    }
    let targets = [
      MobileBatchTarget(serverID: serverA.id, torrentID: taskA.id, name: taskA.name),
      MobileBatchTarget(serverID: serverB.id, torrentID: taskB.id, name: taskB.name),
    ]
    await coordinator.preparePreview(action: .pause, targets: targets)
    let result = await coordinator.executeConfirmedPreview()
    #expect(result == nil)
    #expect(coordinator.state == .idle)
    #expect(await backendA.totalMutationCount() == 0)
    #expect(await backendB.totalMutationCount() == 0)
  }

  @Test("Keywords match the original magnet name while the preview hides known secrets")
  func testRuleMatchesBeforeDisplayRedaction() async throws {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission, password: "bluebird")
    let backend = MockBatchBackend(profile: profile)
    let original = MobileAutoCategoryRule(
      name: "Film", nameKeywords: ["bluebird"], labels: ["film"])
    let mask = MobileAutoCategoryRule(name: "Mask", nameKeywords: ["REDACTED"], labels: ["other"])
    let preview = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI(
        "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=bluebird.Movie"),
      startImmediately: false, using: backend, safetyGuard: MobileSafetyGuard(),
      autoCategoryRules: [mask, original], enableAutoClassification: true)
    #expect(!preview.prepared.displayName.contains(profile.password))
    #expect(preview.autoClassification.winningRuleID == original.id)
    #expect(preview.selectedLabels == ["film"])
    #expect(!preview.autoClassification.hasOverlappingRules)
    let unnamed = try await MobileTorrentImporter.preparePreview(
      input: .magnetURI("magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      startImmediately: false, using: backend, safetyGuard: MobileSafetyGuard(),
      autoCategoryRules: [MobileAutoCategoryRule(name: "No hash matching", nameKeywords: ["aaaa"])],
      enableAutoClassification: true)
    #expect(unnamed.autoClassification.winningRuleID == nil)
  }

  @Test("missingPresetNotice is populated independent of locale")
  func testMissingPresetNoticeAcrossLocales() {
    let server = Self.makeProfile(
      name: "NAS bluebird", engine: .qbittorrent, presets: ["/data/ok"], password: "bluebird")
    let rule = MobileAutoCategoryRule(
      name: "Missing Preset Rule",
      trackerHost: "tracker.example.org",
      directoryPreset: "/data/missing/bluebird"
    )
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      let preview = L10n.withLanguageMode(mode) {
        MobileAutoCategoryResolver.resolve(
          trackerHosts: ["tracker.example.org"],
          torrentName: "Movie.mkv",
          filePaths: [],
          serverProfile: server,
          capabilities: .qbittorrent,
          sessionDownloadDir: "/data/default",
          availableCategories: [],
          rules: [rule]
        )
      }
      #expect(preview.missingPresetNotice?.contains("/data/missing") == true)
      #expect(preview.missingPresetNotice?.contains(server.password) == false)
      #expect(!preview.notices.joined().contains(server.password))
    }
  }

  @Test("RemoteTransferBrowser.updateDirectoryPresets preserves visible rows")
  @MainActor
  func testUpdateDirectoryPresetsPreservesVisibleRows() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission, presets: ["/a"])
    let task = Self.makeTorrent(
      hash: "ccccccccccccccccccccccccccccccccccccccc3",
      name: "kept-row.iso",
      status: .seed
    )
    let backend = MockBatchBackend(profile: profile, torrents: [task])
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.visibleRows.count == 1)

    browser.updateDirectoryPresets(["/a", "/b"])
    #expect(browser.serverProfile?.downloadDirPresets == ["/a", "/b"])
    #expect(browser.visibleRows.count == 1)
    #expect(browser.viewState == .populated)
  }

  @Test("Cancellation and live safety drift never submit blocked or cancelled actions")
  @MainActor
  func testCancellationAndLiveSafetyDriftPreventDispatch() async {
    let profile = Self.makeProfile(name: "Drift", engine: .transmission)
    let safeHash = "6666666666666666666666666666666666666666"
    let safeTorrent = Self.makeTorrent(
      hash: safeHash,
      name: "initially-safe",
      status: .seed,
      seedingSeconds: 100 * 3600,
      uploadRatio: 2.0
    )
    let backend = MockBatchBackend(profile: profile, torrents: [safeTorrent])
    let hrPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true
    )

    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: {
        MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: hrPolicy)
      }
    )

    let target = MobileBatchTarget(
      serverID: profile.id,
      torrentID: safeTorrent.id,
      name: safeTorrent.name,
      observedStatus: .seed
    )

    // Preview is eligible initially.
    await coordinator.preparePreview(action: .pause, targets: [target])
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    #expect(preview.totalEligibleCount == 1)

    // Cancel submits zero commands.
    coordinator.cancel()
    #expect(coordinator.state == .idle)
    #expect(await backend.totalMutationCount() == 0)

    // Live safety drift: task becomes H&R-protected between preview and execution.
    await coordinator.preparePreview(action: .pause, targets: [target])
    let protectedNow = Self.makeTorrent(
      hash: safeHash,
      name: "initially-safe",
      status: .seed,
      seedingSeconds: 120,
      uploadRatio: 0.05
    )
    await backend.setTorrents([protectedNow])

    let result = await coordinator.executeConfirmedPreview()
    #expect(result?.succeededCount == 0)
    #expect(result?.blockedCount == 1)
    #expect(await backend.totalMutationCount() == 0)
  }

  @Test("First login is allowed, later session changes and uncertain replies are not retried")
  @MainActor
  func testSessionAndRetryBoundary() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let row = Self.makeTorrent(
      hash: String(repeating: "1", count: 40), name: "movie", isPrivate: false)
    let backend = MockBatchBackend(profile: profile, torrents: [row])
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    let targets = [MobileBatchTarget(serverID: profile.id, torrentID: row.id, name: row.name)]
    await batch.preparePreview(action: .pause, targets: targets)
    await backend.resetLogin()
    let first = await batch.executeConfirmedPreview()
    #expect(first?.succeededCount == 1)
    await batch.preparePreview(action: .pause, targets: targets)
    batch.beforeServerDispatch = { _, _ in await backend.login() }
    let rotated = await batch.executeConfirmedPreview()
    #expect(rotated?.blockedCount == 1)
    batch.beforeServerDispatch = nil
    await batch.preparePreview(action: .pause, targets: targets)
    await backend.setMutationError(TransmissionRPCError.decodingError("truncated reply"))
    let uncertain = await batch.executeConfirmedPreview()
    #expect(uncertain?.failedCount == 1)
    #expect(uncertain?.retryableTargets.isEmpty == true)
    #expect(await backend.stoppedIDs == [[row.id]])
  }

  @Test(
    "Non-deleting batches skip a replacement task while dispatching unchanged siblings",
    arguments: [MobileBatchAction.pause, .resume, .remove(deleteLocalData: false)])
  @MainActor
  func testBatchTaskReplacement(action: MobileBatchAction) async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let status: TorrentStatus = action == .resume ? .stopped : .seed
    let original = Self.makeTorrent(
      hash: String(repeating: "a", count: 40), name: "original", status: status, isPrivate: false)
    let replacement = Self.makeTorrent(
      hash: String(repeating: "a", count: 40), name: "original", status: status, isPrivate: false,
      addedDate: 1_700_010_000)
    let other = Self.makeTorrent(
      hash: String(repeating: "b", count: 40), name: "unchanged", status: status, isPrivate: false)
    let backend = MockBatchBackend(profile: profile, torrents: [original, other])
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    let targets = [original, other].map {
      MobileBatchTarget(serverID: profile.id, torrentID: $0.id, name: $0.name)
    }
    await batch.preparePreview(action: action, targets: targets)
    let progressed = Self.makeTorrent(
      hash: String(repeating: "b", count: 40), name: "unchanged", status: status,
      seedingSeconds: 4000, isPrivate: false)
    await backend.setTorrents([replacement, progressed])
    let result = await batch.executeConfirmedPreview()
    #expect(result?.succeededCount == 1)
    #expect(result?.blockedCount == 1)
    #expect(result?.retryableTargets.isEmpty == true)
    switch action {
    case .pause: #expect(await backend.stoppedIDs == [[other.id]])
    case .resume: #expect(await backend.startedIDs == [[other.id]])
    case .remove:
      let calls = await backend.removedCalls
      #expect(calls.map(\.ids) == [[other.id]])
      #expect(calls.first?.deleteLocalData == false)
    }
  }

  @Test("Removal never deletes moved files or data shared with a newly protected target")
  @MainActor
  func testDeletionScopeDrift() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let files = [TorrentFile(name: "shared.mkv", length: 100, bytesCompleted: 100)]
    func row(_ digit: String, directory: String = "/downloads", protected: Bool = false) -> Torrent
    {
      Self.makeTorrent(
        hash: String(repeating: digit, count: 40), name: digit, downloadDir: directory,
        seedingSeconds: protected ? 60 : 360000, uploadRatio: protected ? 0.01 : 2, files: files)
    }
    let a = row("1")
    let b = row("2")
    let backend = MockBatchBackend(profile: profile, torrents: [a, b])
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true, minimumSeedHours: 72, targetRatio: 1, conditionMode: .either))
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: policy) })
    let targets = [a, b].map {
      MobileBatchTarget(serverID: profile.id, torrentID: $0.id, name: $0.name)
    }
    await batch.preparePreview(action: .remove(deleteLocalData: true), targets: targets)
    await backend.setTorrents([a, row("2", protected: true)])
    let shrunk = await batch.executeConfirmedPreview()
    #expect(shrunk?.blockedCount == 2)
    #expect(await backend.removedCalls.isEmpty)
    await batch.preparePreview(action: .remove(deleteLocalData: true), targets: targets)
    if case .preview(let preview) = batch.state {
      #expect(preview.totalEligibleCount == 0)
    } else {
      Issue.record("Missing preview")
    }
    await backend.setTorrents([a])
    await batch.preparePreview(action: .remove(deleteLocalData: true), targets: [targets[0]])
    await backend.setTorrents([row("1", directory: "/other")])
    let moved = await batch.executeConfirmedPreview()
    #expect(moved?.blockedCount == 1)
    #expect(await backend.removedCalls.isEmpty)
    await batch.preparePreview(action: .remove(deleteLocalData: true), targets: [targets[0]])
    let confirmed = await batch.executeConfirmedPreview()
    #expect(confirmed?.succeededCount == 1)
    #expect(await backend.removedCalls.count == 1)

    let independent = row("3", directory: "/independent")
    await backend.setTorrents([a, row("2", protected: true), independent])
    let third = MobileBatchTarget(
      serverID: profile.id, torrentID: independent.id, name: independent.name)
    await batch.preparePreview(action: .remove(deleteLocalData: true), targets: targets + [third])
    let mixed = await batch.executeConfirmedPreview()
    #expect(mixed?.succeededCount == 1)
    #expect(mixed?.blockedCount == 2)
    #expect(await backend.removedCalls.last?.ids == [independent.id])
  }

  @Test("Cancellation during resume preview prevents later safety mutations")
  @MainActor
  func testCancelResumeProbe() async {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let backend = MockBatchBackend(profile: profile, isPTSafe: false)
    let batch = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) })
    await backend.onSessionRead { [weak batch] in await batch?.cancel() }
    let target = MobileBatchTarget(
      serverID: profile.id,
      torrentID: TorrentID(String(repeating: "3", count: 40)), name: "movie")
    await batch.preparePreview(action: .resume, targets: [target])
    #expect(batch.state == .idle)
    #expect(await backend.enforcements == 0)
  }

  @Test("Transmission label support and discovery flags are checked before starting")
  func testImportSessionDrift() async throws {
    let profile = Self.makeProfile(name: "NAS", engine: .transmission)
    let backend = MockBatchBackend(profile: profile)
    let safety = MobileSafetyGuard(ptSafeModeEnabled: true)
    let input = MobileImportInput.magnetURI(
      "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=Film")
    let rule = MobileAutoCategoryRule(name: "film", nameKeywords: ["Film"], category: "Movies")
    await backend.setRPCVersion(15)
    let legacy = try await MobileTorrentImporter.preparePreview(
      input: input,
      using: backend, safetyGuard: safety, autoCategoryRules: [rule], enableAutoClassification: true
    )
    #expect(legacy.selectedLabels.isEmpty)
    #expect(!legacy.autoClassification.notices.isEmpty)
    await backend.setRPCVersion(17)
    let preview = try await MobileTorrentImporter.preparePreview(
      input: input,
      startImmediately: true, using: backend, safetyGuard: safety
    ).withLabels(["movie"])
    await backend.setFailSessionRead(true)
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview, using: backend, safetyGuard: safety)
      Issue.record("Unverified labels must not be sent")
    } catch {
      guard case .labelsUnavailable = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }
    await backend.setFailSessionRead(false)
    await backend.becomeUnsafeAfterOneRead()
    do {
      _ = try await MobileTorrentImporter.submit(
        preview: preview, using: backend, safetyGuard: safety)
      Issue.record("Expected an unsafe start to be blocked")
    } catch {
      guard case .ptSafeModeBlocked = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }
    #expect(await backend.addCallCount == 0)
  }

  @Test("A malformed tracker cannot turn a scoped rule into a keyword-only rule")
  func testMalformedHost() throws {
    let rule = MobileAutoCategoryRule(
      name: "film", trackerHost: "tracker.example:badport",
      nameKeywords: ["film"], labels: ["movie"])
    #expect(throws: MobileAutoCategoryRuleError.self) { try rule.validate() }
    var ip = MobileAutoCategoryRule(name: "Local", trackerHost: "127.0.0.1", labels: ["lan"])
    try ip.validate()
    ip.trackerMatchKind = .domainSuffix
    #expect(throws: MobileAutoCategoryRuleError.self) { try ip.validate() }
    let data = try JSONEncoder().encode(rule)
    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(MobileAutoCategoryRule.self, from: data)
    }
  }

  @Test("Changing saved presets refreshes category routing while preserving manual edits")
  @MainActor
  func testLivePresetEdits() async throws {
    let profile = Self.makeProfile(name: "NAS", engine: .qbittorrent, presets: ["/films"])
    let backend = MockBatchBackend(
      profile: profile,
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")])
    let rule = MobileAutoCategoryRule(
      name: "film", nameKeywords: ["Film"], category: "Movies",
      directoryPreset: "/films")
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: { _ in backend }, safetyGuardProvider: { MobileSafetyGuard() },
      autoCategoryRulesProvider: { [rule] }, enableAutoClassificationProvider: { true })
    await coordinator.prepare(
      input: .magnetURI(
        "magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc&dn=Film"), profile: profile)
    func current() throws -> MobileImportPreview {
      let preview: MobileImportPreview? =
        if case .preview(let value) = coordinator.state { value } else { nil }
      return try #require(preview)
    }
    #expect(try current().destinationDir == "/films")
    coordinator.refreshDirectoryPresets([])
    let missing = try current()
    #expect(missing.usesCategoryRouting)
    #expect(missing.destinationDir == nil)
    #expect(missing.autoClassification.missingPresetNotice != nil)
    #expect(missing.withCategory(nil).destinationDir == "/downloads")
    coordinator.updateDestinationDir("/manual")
    coordinator.refreshDirectoryPresets(["/films"])
    let restored = try current()
    #expect(restored.autoClassification.missingPresetNotice == nil)
    #expect(restored.destinationDir == "/manual")
    #expect(!restored.usesCategoryRouting)
    _ = await coordinator.submit(profile: profile)
    #expect(await backend.addedDirs == ["/manual"])
  }

  @Test("Stop remaining retains prior successes and checks live authorization at dispatch")
  @MainActor
  func testPartialCancellationAndAuthorization() async {
    let a = Self.makeProfile(name: "A", engine: .transmission)
    let b = Self.makeProfile(name: "B", engine: .transmission)
    let row = Self.makeTorrent(
      hash: String(repeating: "f", count: 40), name: "task", isPrivate: false)
    let first = MockBatchBackend(profile: a, torrents: [row])
    let second = MockBatchBackend(profile: b, torrents: [row])
    let batch = MobileBatchActionCoordinator(
      maxConcurrentServers: 1,
      resolveServer: { id in
        id == a.id
          ? MobileBatchResolvedServer(profile: a, backend: first)
          : MobileBatchResolvedServer(profile: b, backend: second)
      })
    let targets = [a, b].map {
      MobileBatchTarget(serverID: $0.id, torrentID: row.id, name: row.name)
    }
    batch.beforeServerDispatch = { [weak batch] id, _ in
      if id == b.id { await batch?.cancelRemaining() }
    }
    var refreshed: Set<UUID> = []
    batch.onAfterExecution = { refreshed = $0 }
    await batch.preparePreview(action: .pause, targets: targets)
    let partial = await batch.executeConfirmedPreview()
    #expect(partial?.succeededCount == 1)
    #expect(partial?.cancelledCount == 1)
    #expect(partial?.retryableTargets.isEmpty == true)
    #expect(refreshed == [a.id])
    batch.beforeServerDispatch = { [weak batch] _, _ in
      guard let batch else { return }
      await MainActor.run { batch.serverIsCurrent = { _ in false } }
    }
    await batch.preparePreview(action: .pause, targets: [targets[1]])
    let stale = await batch.executeConfirmedPreview()
    #expect(stale?.blockedCount == 1)
    batch.serverIsCurrent = { _ in true }
    batch.beforeServerDispatch = { [weak batch] _, _ in
      guard let batch else { return }
      await MainActor.run {
        batch.safetyGuardProvider = { MobileSafetyGuard(ptSafeModeEnabled: false) }
      }
    }
    await batch.preparePreview(action: .pause, targets: [targets[1]])
    let changed = await batch.executeConfirmedPreview()
    #expect(changed?.blockedCount == 1)
    #expect(await second.totalMutationCount() == 0)
  }
}
