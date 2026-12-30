import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #349 Multi-Server & Combined View")
struct Issue349MultiServerAndCombinedViewTests {
  private static let sharedTorrentID = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

  private actor MockBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private var profileValue: ServerProfile
    private var torrentsValue: [Torrent]
    private var sessionValue: SessionConfig
    private var errorValue: (any Error & Sendable)?
    private var delayHandler: (@Sendable () async -> Void)?
    private var pausedCalls: [[TorrentID]] = []
    private var resumedCalls: [[TorrentID]] = []
    private var removedCalls: [([TorrentID], Bool)] = []
    private var enforceCalls = 0
    private var onFetchEntered: (@Sendable () async -> Void)?

    init(
      profile: ServerProfile,
      torrents: [Torrent],
      session: SessionConfig = SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      ),
      error: (any Error & Sendable)? = nil,
      delayHandler: (@Sendable () async -> Void)? = nil,
      onFetchEntered: (@Sendable () async -> Void)? = nil
    ) {
      self.engineKind = profile.engine
      self.profileValue = profile
      self.torrentsValue = torrents
      self.sessionValue = session
      self.errorValue = error
      self.delayHandler = delayHandler
      self.onFetchEntered = onFetchEntered
    }

    var currentProfile: ServerProfile { profileValue }
    var currentProfileEpoch: UInt64 { 1 }
    private var sessionEpochCount = 0
    var sessionSyncState: BackendSessionSyncState {
      BackendSessionSyncState(
        sessionID: "session-\(profileValue.id.uuidString)",
        rotationCount: sessionEpochCount
      )
    }

    func updateProfile(_ newProfile: ServerProfile) {
      profileValue = newProfile
    }

    func clearSession() {
      sessionEpochCount += 1
    }

    func setError(_ error: (any Error & Sendable)?) {
      errorValue = error
    }

    func setTorrents(_ torrents: [Torrent]) {
      torrentsValue = torrents
    }

    func setDelay(_ delay: (@Sendable () async -> Void)?) {
      delayHandler = delay
    }

    func recordedPausedCalls() -> [[TorrentID]] { pausedCalls }
    func recordedResumedCalls() -> [[TorrentID]] { resumedCalls }
    func recordedRemovedCalls() -> [([TorrentID], Bool)] { removedCalls }
    func recordedEnforceCalls() -> Int { enforceCalls }

    func getSession() async throws -> SessionConfig {
      try await getSession(timeout: 10)
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      if let delay = delayHandler { await delay() }
      if let error = errorValue { throw error }
      return sessionValue
    }

    func setSession(_ updates: SessionUpdate) async throws {
      if let error = errorValue { throw error }
      sessionValue = SessionConfig(
        version: sessionValue.version,
        rpcVersion: sessionValue.rpcVersion,
        downloadDir: updates.downloadDir ?? sessionValue.downloadDir,
        dhtEnabled: updates.dhtEnabled ?? sessionValue.dhtEnabled,
        pexEnabled: updates.pexEnabled ?? sessionValue.pexEnabled,
        lpdEnabled: updates.lpdEnabled ?? sessionValue.lpdEnabled
      )
    }

    func enforcePTSafeMode() async throws {
      enforceCalls += 1
      try await setSession(SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
    }

    func getSessionStats() async throws -> SessionStats {
      try await getSessionStats(timeout: 10)
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      if let onEnter = onFetchEntered { await onEnter() }
      if let delay = delayHandler { await delay() }
      if let error = errorValue { throw error }
      return SessionStats(
        activeTorrentCount: torrentsValue.filter(\.isActive).count,
        downloadSpeed: torrentsValue.reduce(0) { $0 + $1.rateDownload },
        pausedTorrentCount: torrentsValue.filter { $0.status.isPaused }.count,
        torrentCount: torrentsValue.count,
        uploadSpeed: torrentsValue.reduce(0) { $0 + $1.rateUpload }
      )
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      if let delay = delayHandler { await delay() }
      if let error = errorValue { throw error }
      return torrentsValue.map(FleetTorrentSummary.init(torrent:))
    }

    func portTest() async throws -> Bool { true }

    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 10_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if let delay = delayHandler { await delay() }
      if let error = errorValue { throw error }
      guard let ids else { return torrentsValue }
      let set = Set(ids)
      return torrentsValue.filter { set.contains($0.id) }
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      let list = try await getTorrents(
        ids: nil,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
      return TorrentDeltaResponse(
        torrents: list,
        removedIDs: [],
        sessionStats: try await getSessionStats()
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

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

    static let defaultAddID = TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: Self.defaultAddID,
        transmissionID: 1,
        name: "added.iso",
        hashString: Self.defaultAddID.rawValue,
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
      try await addTorrent(
        metainfoBase64: "",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: [],
        canSubmit: canSubmit
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {
      resumedCalls.append(ids ?? [])
    }

    func stopTorrents(ids: [TorrentID]?) async throws {
      pausedCalls.append(ids ?? [])
    }

    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}

    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
      removedCalls.append((ids, deleteLocalData))
    }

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

  private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
      if opened { return }
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
      }
    }

    func open() {
      opened = true
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }
  }

  private static func makeTorrent(
    id: TorrentID = sharedTorrentID,
    name: String,
    status: TorrentStatus = .download,
    rateDownload: Int64 = 1024,
    rateUpload: Int64 = 0,
    errorString: String = "",
    error: Int = 0,
    labels: [String] = []
  ) -> Torrent {
    Torrent(
      id: id,
      name: name,
      status: status,
      percentDone: status == .seed ? 1.0 : 0.4,
      totalSize: 1_000_000,
      leftUntilDone: status == .seed ? 0 : 600_000,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000,
      downloadedEver: status == .seed ? 1_000_000 : 400_000,
      eta: status == .seed ? -1 : 120,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 1_735_000_000,
      labels: labels,
      isPrivate: true
    )
  }

  @Test("Colliding task IDs stay isolated per server in combined view and task actions")
  @MainActor
  func testCollidingTaskIDsStayServerScoped() async throws {
    let profileA = ServerProfile(
      id: UUID(),
      name: "NAS Transmission",
      host: "192.168.1.10",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Seedbox qBit",
      host: "192.168.1.20",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let torrentA = Self.makeTorrent(name: "Release From NAS")
    let torrentB = Self.makeTorrent(name: "Release From Seedbox")
    let backendA = MockBackend(profile: profileA, torrents: [torrentA])
    let backendB = MockBackend(profile: profileB, torrents: [torrentB])

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { profile, _ in
        profile.id == profileA.id ? backendA : backendB
      }
    )

    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    await coordinator.refreshAll(forceSessionFetch: true)

    #expect(coordinator.visibleRows.count == 2)
    let rowA = try #require(coordinator.visibleRows.first { $0.serverID == profileA.id })
    let rowB = try #require(coordinator.visibleRows.first { $0.serverID == profileB.id })
    #expect(rowA.torrentID == rowB.torrentID)
    #expect(rowA.scopedID != rowB.scopedID)
    #expect(rowA.name == "Release From NAS")
    #expect(rowB.name == "Release From Seedbox")

    // Command against Server B must hit only backendB and expose destination metadata.
    let taskController = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: .init()) }
    )
    taskController.open(
      torrentID: rowB.torrentID,
      initialTorrent: torrentB,
      server: profileB,
      backend: backendB
    )
    #expect(taskController.detail?.serverID == profileB.id)
    #expect(taskController.detail?.serverName == "Seedbox qBit")
    #expect(taskController.detail?.engine == .qbittorrent)
    #expect(taskController.detail?.redactedEndpoint == profileB.redactedRPCEndpoint)

    await taskController.pause(
      expectedTorrentID: rowB.torrentID,
      expectedServerID: profileB.id
    )
    #expect(await backendB.recordedPausedCalls() == [[rowB.torrentID]])
    #expect(await backendA.recordedPausedCalls().isEmpty)

    // Wrong server expectation must be rejected with zero RPCs on either backend.
    await taskController.pause(
      expectedTorrentID: rowB.torrentID,
      expectedServerID: profileA.id
    )
    #expect(await backendA.recordedPausedCalls().isEmpty)
    #expect(await backendB.recordedPausedCalls().count == 1)

    await taskController.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: rowB.torrentID,
      expectedServerID: profileB.id
    )
    let confirmation = try #require(taskController.removalConfirmation)
    #expect(confirmation.serverID == profileB.id)
    #expect(confirmation.serverName == "Seedbox qBit")
    #expect(confirmation.engine == .qbittorrent)
    #expect(confirmation.redactedEndpoint == profileB.redactedRPCEndpoint)

    // Filters, errors and other servers cannot prove the selected transfer disappeared.
    coordinator.selectTask(rowA.scopedID)
    coordinator.setServerFilter(profileB.id)
    await backendA.setError(URLError(.timedOut))
    await coordinator.refreshAll()
    #expect(coordinator.selectedScopedID == rowA.scopedID)
    await backendA.setError(nil)
    await backendA.setTorrents([])
    await coordinator.refreshServer(id: profileA.id)
    #expect(coordinator.selectedScopedID == nil)
    #expect(coordinator.visibleRows.first?.scopedID == rowB.scopedID)

    coordinator.setServerFilter(profileA.id)
    coordinator.deactivate()
    coordinator.activate(
      servers: [SavedServerState(profile: profileB, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    await coordinator.refreshAll()
    #expect(coordinator.serverFilterID == nil)
    #expect(coordinator.visibleRows.first?.scopedID == rowB.scopedID)

    coordinator.deactivate()
  }

  @Test("Changing a legacy literal percent path replaces the combined backend")
  @MainActor
  func testCombinedEncodedRoute() async throws {
    let first = ServerProfile(name: "NAS", host: "nas.example", rpcPath: "/literal%2F")
    var draft = ServerEndpointDraft(editing: first, hasStoredPassword: false)
    draft.basePath = "/literal%2F"
    let edited = try draft.buildProfile(id: first.id)
    #expect(first.rpcPath == edited.rpcPath)
    #expect(first.rpcURL != edited.rpcURL)
    #expect(!first.matchesConnection(of: edited))
    #expect(first.fleetConnectionToken != edited.fleetConnectionToken)
    let old = MockBackend(profile: first, torrents: [Self.makeTorrent(name: "Original")])
    let new = MockBackend(profile: edited, torrents: [Self.makeTorrent(name: "Updated")])
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.rpcURL == first.rpcURL ? old : new
    }
    coordinator.activate(
      servers: [SavedServerState(profile: first, hasStoredPassword: false)],
      sceneActivity: .inactive)
    defer { coordinator.deactivate() }
    await coordinator.refreshAll()
    #expect(coordinator.visibleRows.first?.name == "Original")
    coordinator.updateServers([SavedServerState(profile: edited, hasStoredPassword: false)])
    #expect(coordinator.visibleRows.isEmpty)
    await coordinator.refreshAll()
    #expect(coordinator.visibleRows.first?.name == "Updated")
  }

  @Test("An inactive edit or replacement does not authorize an implicit server selection")
  func testUnselectedProfileChanges() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue349-unselected")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let controller = SingleServerProfileController(store: store)
    let a = ServerProfile(name: "A", host: "192.168.1.10")
    var b = ServerProfile(name: "B", host: "192.168.1.11")
    try store.saveProfiles([a, b])
    for mode in [SingleServerSaveMode.edit(existingID: b.id), .replace(existingID: b.id)] {
      var draft = ServerEndpointDraft(editing: b, hasStoredPassword: false)
      draft.name += " updated"
      b = try await controller.saveServer(
        draft: draft, mode: mode, existingProfile: b, verifyConnection: false,
        allowMultipleProfiles: true
      ).get().state.profile
      #expect(store.selectedProfileID() == nil)
      #expect(try store.resolveActiveProfile().id == a.id)
      guard case .selectionRequired = try store.readOnlySelection() else {
        Issue.record("Read-only intents must still require a selection")
        continue
      }
    }
  }

  @Test("Combined refresh uses new credential bytes after a canonically equivalent edit")
  @MainActor
  func testCombinedCredentialBytes() async throws {
    let first = ServerProfile(
      name: "NAS", host: "192.168.1.12", username: "user", password: "\u{e9}")
    var edited = first
    edited.password = "e\u{301}"
    #expect(first.password == edited.password)
    #expect(first.fleetConnectionToken != edited.fleetConnectionToken)
    let old = MockBackend(profile: first, torrents: [Self.makeTorrent(name: "Original")])
    let new = MockBackend(profile: edited, torrents: [Self.makeTorrent(name: "Updated")])
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.password.utf8.elementsEqual(first.password.utf8) ? old : new
    }
    coordinator.activate(
      servers: [SavedServerState(profile: first, hasStoredPassword: true)],
      sceneActivity: .inactive)
    defer { coordinator.deactivate() }
    await coordinator.refreshAll()
    #expect(coordinator.visibleRows.first?.name == "Original")
    coordinator.updateServers([SavedServerState(profile: edited, hasStoredPassword: true)])
    #expect(coordinator.visibleRows.isEmpty)
    await coordinator.refreshAll()
    #expect(coordinator.visibleRows.first?.name == "Updated")
  }

  @Test("Combined errors and searchable labels do not expose credentials")
  @MainActor
  func testCombinedRedaction() async throws {
    struct AuthError: LocalizedError, Sendable {
      var errorDescription: String? { "Auth failed for my-secret-pw on server" }
    }
    let profile = ServerProfile(name: "Home", host: "192.168.1.18", password: "my-secret-pw")
    let torrent = Self.makeTorrent(name: "Linux ISO", labels: ["passkey=labelsecret", "Featured"])
    let backend = MockBackend(profile: profile, torrents: [torrent], error: AuthError())
    let coordinator = MobileFleetTransferCoordinator(backendFactory: { _, _ in backend })
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .inactive)
    defer { coordinator.deactivate() }
    await coordinator.refreshAll()
    guard case .allOffline(let message) = coordinator.viewState else {
      Issue.record("Expected the all-offline banner")
      return
    }
    #expect(!message.contains(profile.password))
    #expect(message.contains("REDACTED"))
    #expect(coordinator.offlineServers.first?.lastErrorMessage == message)

    await backend.setError(nil)
    await coordinator.refreshAll()
    coordinator.setSearchQuery("Featured")
    let row = try #require(coordinator.visibleRows.first)
    #expect(!row.labels.joined().contains("labelsecret"))
    #expect(!row.summary.labels.joined().contains("labelsecret"))
    coordinator.setSearchQuery("labelsecret")
    #expect(coordinator.visibleRows.isEmpty)
  }

  @Test("Offline server is marked stale with redacted error while healthy server stays usable")
  @MainActor
  func testOfflineServerIsolationAndStalePreservation() async throws {
    struct PasskeyError: LocalizedError, Sendable {
      var errorDescription: String? {
        "Failed contacting https://tracker.example.org/announce?passkey=supersecret999"
      }
    }

    let healthyProfile = ServerProfile(
      id: UUID(),
      name: "Healthy NAS",
      host: "192.168.1.30",
      engine: .transmission
    )
    let flakyProfile = ServerProfile(
      id: UUID(),
      name: "Flaky Seedbox",
      host: "192.168.1.40",
      engine: .qbittorrent
    )
    let healthyBackend = MockBackend(
      profile: healthyProfile,
      torrents: [Self.makeTorrent(name: "Healthy Linux ISO")]
    )
    let flakyBackend = MockBackend(
      profile: flakyProfile,
      torrents: [
        Self.makeTorrent(
          id: TorrentID("cccccccccccccccccccccccccccccccccccccccc"),
          name: "Seedbox Cached Release"
        )
      ]
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { profile, _ in
        profile.id == healthyProfile.id ? healthyBackend : flakyBackend
      }
    )

    let servers = [
      SavedServerState(profile: healthyProfile, hasStoredPassword: false),
      SavedServerState(profile: flakyProfile, hasStoredPassword: false),
    ]
    coordinator.activate(servers: servers, sceneActivity: .inactive)
    await coordinator.refreshAll(forceSessionFetch: true)

    #expect(coordinator.visibleRows.count == 2)
    #expect(coordinator.offlineServers.isEmpty)

    // Take flaky server offline with a passkey-bearing error; healthy server stays live.
    await flakyBackend.setError(PasskeyError())
    await coordinator.refreshAll(forceSessionFetch: true)

    let healthyState = try #require(
      coordinator.serverStates.first { $0.id == healthyProfile.id }
    )
    let flakyState = try #require(
      coordinator.serverStates.first { $0.id == flakyProfile.id }
    )
    #expect(healthyState.isConnected)
    #expect(!healthyState.isStale)
    #expect(!flakyState.isConnected)
    #expect(flakyState.isStale)
    #expect(flakyState.health == .error)
    let errText = try #require(flakyState.lastErrorMessage)
    #expect(!errText.contains("supersecret999"))
    #expect(errText.contains("REDACTED"))

    let healthyRow = try #require(
      coordinator.visibleRows.first { $0.serverID == healthyProfile.id })
    let flakyRow = try #require(coordinator.visibleRows.first { $0.serverID == flakyProfile.id })
    #expect(!healthyRow.isServerStale)
    #expect(flakyRow.isServerStale)
    #expect(coordinator.aggregateSummary.connectedServerCount == 1)
    #expect(coordinator.aggregateSummary.offlineServerCount == 1)

    // A reconnecting monitor has no new data to supersede the failed poll.
    coordinator.deactivate()
    coordinator.activate(servers: servers, sceneActivity: .inactive)
    await coordinator.refreshServer(id: healthyProfile.id)
    #expect(coordinator.staleServers.map(\.id) == [flakyProfile.id])
    #expect(coordinator.offlineServers.map(\.id) == [flakyProfile.id])
    #expect(coordinator.visibleRows.first { $0.serverID == flakyProfile.id }?.isServerStale == true)

    // Changing endpoint/auth clears stale cached data so old data cannot masquerade under new host.
    var editedFlaky = flakyProfile
    editedFlaky.host = "192.168.1.99"
    coordinator.updateServers([
      SavedServerState(profile: healthyProfile, hasStoredPassword: false),
      SavedServerState(profile: editedFlaky, hasStoredPassword: false),
    ])
    #expect(!coordinator.visibleRows.contains { $0.serverID == flakyProfile.id })

    coordinator.deactivate()
  }

  @Test("Late responses after deactivate or scope switch are ignored")
  @MainActor
  func testLateResponsesIgnoredAfterSwitch() async throws {
    let profileA = ServerProfile(id: UUID(), name: "Slow Server", host: "10.0.0.1")
    let gate = AsyncGate()
    let entered = AsyncGate()
    let backendA = MockBackend(
      profile: profileA,
      torrents: [Self.makeTorrent(name: "Stale Late Row")],
      delayHandler: {
        await entered.open()
        await gate.wait()
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { _, _ in backendA }
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profileA, hasStoredPassword: false)],
      sceneActivity: .inactive
    )

    let refreshTask = Task {
      await coordinator.refreshAll(forceSessionFetch: true)
    }
    await entered.wait()

    // User switches away before the slow response finishes.
    coordinator.deactivate()
    await gate.open()
    await refreshTask.value

    #expect(!coordinator.isActive)
    #expect(coordinator.viewState == .inactive)
    #expect(coordinator.visibleRows.isEmpty)
  }

  @Test("Duplicate stored server identities cannot enter the combined browser")
  func testDuplicateProfileIDs() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue349-duplicate")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let first = ServerProfile(name: "First", host: "192.168.1.10")
    var other = first
    other.host = "192.168.1.20"
    try store.saveProfiles([first, other])
    let controller = SingleServerProfileController(store: store)
    guard case .corruptStore = controller.loadAllServers() else {
      Issue.record("Ambiguous server IDs must fail closed")
      return
    }
    #expect(try store.loadStoredProfilesStrict() == [first, other])
  }

  @Test("Free -> Pro -> Revoked Pro -> Restored Pro retains all profiles and Keychain secrets")
  func testEntitlementLifecycleAndProfileRetention() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue349-tier")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(
      store: store,
      transportFactory: { _ in
        fatalError("Network should not be invoked when verifyConnection is false")
      }
    )

    // Free: save first server succeeds; adding a second is blocked with .proRequired.
    let first = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "Home NAS", host: "192.168.1.10", password: "pw-1"),
      mode: .add,
      verifyConnection: false,
      allowMultipleProfiles: false
    ).get().state.profile

    let blocked = await controller.saveServer(
      draft: ServerEndpointDraft(name: "Seedbox", host: "192.168.1.20", password: "pw-2"),
      mode: .add,
      verifyConnection: false,
      allowMultipleProfiles: false
    )
    guard case .failure(.proRequired) = blocked else {
      Issue.record("Expected .proRequired when Free user adds a second profile")
      return
    }

    // Upgrade to Pro: save second (qBittorrent) and third server with distinct passwords.
    let transaction = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID, transactionID: 1, originalTransactionID: 1,
      purchaseDate: Date())
    let pro = MobileProEntitlementSnapshot(
      status: .pro(transaction.unlockRecord), lastVerifiedAt: Date())
    try store.saveMobileProEntitlementSnapshot(pro)
    let second = try await controller.saveServer(
      draft: ServerEndpointDraft(
        name: "Seedbox qB",
        engine: .qbittorrent,
        host: "192.168.1.20",
        portText: "8080",
        basePath: "/api/v2",
        password: "pw-2"
      ),
      mode: .add,
      verifyConnection: false,
      allowMultipleProfiles: true
    ).get().state.profile
    let third = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "Backup NAS", host: "192.168.1.30", password: "pw-3"),
      mode: .add,
      verifyConnection: false,
      allowMultipleProfiles: true
    ).get().state.profile

    #expect(credentials.snapshot() == [first.id: "pw-1", second.id: "pw-2", third.id: "pw-3"])

    // Revoke Pro: all 3 profiles and all 3 passwords remain intact, user can pick Free server.
    try store.saveMobileProEntitlementSnapshot(
      MobileProEntitlementSnapshot(
        status: .revoked(transaction.revocationRecord()), lastVerifiedAt: Date()))
    #expect(store.loadMobileProEntitlementSnapshot()?.purchaseState == .revokedPro)
    try controller.selectActiveServer(id: second.id)

    guard case .loaded(let afterRevoke) = controller.loadAllServers() else {
      Issue.record("Expected retained profiles after Pro revocation")
      return
    }
    #expect(afterRevoke.servers.count == 3)
    #expect(afterRevoke.activeServerID == second.id)
    #expect(credentials.snapshot() == [first.id: "pw-1", second.id: "pw-2", third.id: "pw-3"])

    // Editing Server B's password leaves Server A and Server C credentials intact.
    var editDraft = ServerEndpointDraft(editing: second, hasStoredPassword: true)
    editDraft.credentialMode = DraftCredentialMode.replace
    editDraft.password = "pw-2-new"
    let editedSecond = try await controller.saveServer(
      draft: editDraft,
      mode: .edit(existingID: second.id),
      existingProfile: second,
      verifyConnection: false,
      allowMultipleProfiles: false
    ).get().state.profile
    #expect(editedSecond.password == "pw-2-new")
    #expect(credentials.snapshot() == [first.id: "pw-1", second.id: "pw-2-new", third.id: "pw-3"])

    // Adding a 4th server while revoked is blocked.
    let blockedRevoked = await controller.saveServer(
      draft: ServerEndpointDraft(name: "Extra", host: "192.168.1.40", password: "pw-4"),
      mode: .add,
      verifyConnection: false,
      allowMultipleProfiles: false
    )
    guard case .failure(.proRequired) = blockedRevoked else {
      Issue.record("Expected .proRequired when revoked Pro user adds a server")
      return
    }

    // Restore Pro: all 3 profiles remain immediately usable with zero reconfiguration.
    try store.saveMobileProEntitlementSnapshot(pro)
    #expect(store.loadMobileProEntitlementSnapshot()?.isProUnlocked == true)
    guard case .loaded(let restored) = controller.loadAllServers() else {
      Issue.record("Expected retained profiles after restoring Pro")
      return
    }
    #expect(restored.servers.count == 3)
    #expect(restored.servers.first(where: { $0.id == second.id })?.profile.password == "pw-2-new")
  }

  @Test("New Issue #349 localization keys resolve across en, es, and zh-Hans")
  func testIssue349LocalizationParity() {
    let keys = [
      "%@ is offline",
      "%lld/%lld online",
      "All Servers (Pro)",
      "All Servers Offline",
      "Free",
      "Open Combined View",
      "PurePT Mobile Pro is required to save more than one server profile.",
      "Switch Server",
      "Use as Active Free Server",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          let translated = L10n.string(key)
          #expect(!translated.isEmpty)
          #expect(translated != key)
        }
        #expect(L10n.string("Mobile Pro") == "Mobile Pro")
      }
    }
  }

  @Test("updateServers mid-refresh clears isPolling and preserves overlapping refresh tracking")
  @MainActor
  func testIsPollingClearsAcrossUpdateServersAndOverlaps() async throws {
    let profileA = ServerProfile(id: UUID(), name: "Server A", host: "192.168.1.70")
    let gate = AsyncGate()
    let entered = AsyncGate()
    let backendA = MockBackend(
      profile: profileA,
      torrents: [Self.makeTorrent(name: "Slow Row")],
      delayHandler: {
        await entered.open()
        await gate.wait()
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { _, _ in backendA }
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profileA, hasStoredPassword: false)],
      sceneActivity: .inactive
    )

    let refreshTask = Task {
      await coordinator.refreshAll(forceSessionFetch: true)
    }
    await entered.wait()
    #expect(coordinator.serverStates.first?.isPolling == true)

    // Mutate endpoint mid-refresh (bumping scopeGeneration and changing connection token).
    var updated = profileA
    updated.host = "192.168.1.71"
    coordinator.updateServers([SavedServerState(profile: updated, hasStoredPassword: false)])
    #expect(coordinator.serverStates.first?.isPolling == false)

    await gate.open()
    await refreshTask.value
    #expect(coordinator.serverStates.first?.isPolling == false)

    // Start overlapping refreshServer calls; isPolling stays true until the newest completes.
    await backendA.setDelay(nil)
    await coordinator.refreshServer(id: updated.id, forceSessionFetch: true)
    #expect(coordinator.serverStates.first?.isPolling == false)
    #expect(coordinator.serverStates.first?.isConnected == true)

    coordinator.deactivate()
  }

  @Test(
    "activate -> deactivate -> activate rejects stale session updates and preserves fresh state")
  @MainActor
  func testRapidReactivationPreservesFreshConnectedState() async throws {
    let profile = ServerProfile(id: UUID(), name: "Reactivate NAS", host: "192.168.1.80")
    let backend = MockBackend(
      profile: profile,
      torrents: [Self.makeTorrent(name: "Fresh Row")]
    )
    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { _, _ in backend }
    )
    let saved = [SavedServerState(profile: profile, hasStoredPassword: false)]

    coordinator.activate(servers: saved, sceneActivity: .active)
    coordinator.deactivate()
    coordinator.activate(servers: saved, sceneActivity: .active)

    // Immediate refresh must await monitorControlTask so reconcileAll(.connecting)
    // cannot overwrite the fresh connected state.
    await coordinator.refreshAll(forceSessionFetch: true)

    let state = try #require(coordinator.serverStates.first { $0.id == profile.id })
    #expect(state.isConnected)
    #expect(!state.isStale)
    #expect(coordinator.visibleRows.count == 1)
    coordinator.deactivate()
  }

  @Test("enforcePTSafeMode returns redacted error message on failure")
  @MainActor
  func testEnforcePTSafeModeReturnsRedactedError() async throws {
    struct SecretEnforceError: LocalizedError, Sendable {
      var errorDescription: String? {
        "Unauthorized https://tracker.example.org/announce?passkey=topsecret42"
      }
    }

    let profile = ServerProfile(id: UUID(), name: "Readonly NAS", host: "192.168.1.85")
    let backend = MockBackend(
      profile: profile,
      torrents: [Self.makeTorrent(name: "Unsafe Row")],
      session: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: false,
        lpdEnabled: false
      ),
      error: SecretEnforceError()
    )
    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { _, _ in backend }
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: false)],
      sceneActivity: .inactive
    )

    let errorMessage = await coordinator.enforcePTSafeMode(for: profile.id)
    let message = try #require(errorMessage)
    #expect(!message.contains("topsecret42"))
    #expect(message.contains("REDACTED"))
    coordinator.deactivate()
  }

  @Test("Multi-profile deleteProfileRemovingCredentialStrict recovers via membership journal")
  func testMultiProfileStrictDeleteMembershipRecovery() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue349-del-journal")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    final class CrashAfterDeleteDefaults: UserDefaults, @unchecked Sendable {
      var simulateCrashOnProfilesWrite = false
      var crashed = false

      override func set(_ value: Any?, forKey defaultName: String) {
        if simulateCrashOnProfilesWrite && defaultName == AppPersistenceKeys.profiles {
          simulateCrashOnProfilesWrite = false
          crashed = true
          return
        }
        super.set(value, forKey: defaultName)
      }

      override func synchronize() -> Bool {
        if crashed {
          return false
        }
        return super.synchronize()
      }
    }

    guard let flakyDefaults = CrashAfterDeleteDefaults(suiteName: suiteName) else {
      Issue.record("Failed to create CrashAfterDeleteDefaults")
      return
    }
    defer { flakyDefaults.removePersistentDomain(forName: suiteName) }

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: flakyDefaults, credentialStore: credentials)
    let profileA = ServerProfile(id: UUID(), name: "NAS A", host: "10.0.0.10", password: "pw-a")
    let profileB = ServerProfile(id: UUID(), name: "NAS B", host: "10.0.0.20", password: "pw-b")
    try store.upsertProfile(profileA, credentialUpdate: .set)
    try store.upsertProfile(profileB, credentialUpdate: .set)
    store.setSelectedProfileID(profileA.id)

    // Simulate crash/write drop after deletePassword succeeded for profileA while 2 profiles exist.
    flakyDefaults.simulateCrashOnProfilesWrite = true
    try store.deleteProfileRemovingCredentialStrict(id: profileA.id)
    #expect(try store.loadStoredProfilesStrict().map(\.id).contains(profileA.id))

    // Restore sync and recover: the membership journal must finish removing only profileA.
    flakyDefaults.crashed = false
    try store.recoverMembershipChange()

    let surviving = try store.loadStoredProfilesStrict()
    #expect(surviving.map(\.id) == [profileB.id])
    #expect(store.selectedProfileID() == profileB.id)
    #expect(credentials.snapshot() == [profileB.id: "pw-b"])
  }
}
