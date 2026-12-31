import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #575 Combined Server Filter State")
struct Issue575CombinedServerFilterStateTests {
  private static func makeProfile(
    name: String,
    host: String,
    engine: EngineKind = .transmission,
    password: String = ""
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "",
      password: password,
      engine: engine
    )
  }

  private static func makeTorrent(
    hash: String = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    name: String,
    status: TorrentStatus = .seed
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: status == .seed ? 1.0 : 0.4,
      totalSize: 1_000_000,
      leftUntilDone: status == .seed ? 0 : 600_000,
      rateDownload: status == .download ? 50_000 : 0,
      rateUpload: status == .seed ? 25_000 : 0,
      uploadRatio: 1.5,
      uploadedEver: 1_500_000,
      downloadedEver: 1_000_000,
      eta: status == .seed ? -1 : 12,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: ["Featured"],
      isPrivate: true,
      secondsSeeding: 3600
    )
  }

  private actor StubGate {
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var didEnter = false
    private var didRelease = false

    func enterAndWait() async {
      didEnter = true
      let waiters = enteredContinuations
      enteredContinuations.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
      if didRelease { return }
      await withCheckedContinuation { continuation in
        if didRelease {
          continuation.resume()
        } else {
          releaseContinuations.append(continuation)
        }
      }
    }

    func waitUntilEntered() async {
      if didEnter { return }
      await withCheckedContinuation { continuation in
        if didEnter {
          continuation.resume()
        } else {
          enteredContinuations.append(continuation)
        }
      }
    }

    func release() {
      didRelease = true
      let waiters = releaseContinuations
      releaseContinuations.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
    }
  }

  private actor StubCombinedBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private var profileValue: ServerProfile
    private var torrentsValue: [Torrent]
    private var sessionValue: SessionConfig
    private var errorValue: (any Error & Sendable)?
    private var gate: StubGate?

    init(
      profile: ServerProfile,
      torrents: [Torrent],
      error: (any Error & Sendable)? = nil,
      gate: StubGate? = nil
    ) {
      self.engineKind = profile.engine
      self.profileValue = profile
      self.torrentsValue = torrents
      self.sessionValue = SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
      self.errorValue = error
      self.gate = gate
    }

    var currentProfile: ServerProfile { profileValue }
    var currentProfileEpoch: UInt64 { 1 }
    var sessionSyncState: BackendSessionSyncState {
      BackendSessionSyncState(sessionID: "session-\(profileValue.id.uuidString)", rotationCount: 0)
    }

    func updateProfile(_ newProfile: ServerProfile) { profileValue = newProfile }
    func clearSession() {}
    func setError(_ error: (any Error & Sendable)?) { errorValue = error }
    func setTorrents(_ torrents: [Torrent]) { torrentsValue = torrents }
    func setGate(_ gate: StubGate?) { self.gate = gate }

    func getSession() async throws -> SessionConfig {
      try await getSession(timeout: 10)
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      if let gate { await gate.enterAndWait() }
      if let error = errorValue { throw error }
      return sessionValue
    }

    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}

    func getSessionStats() async throws -> SessionStats {
      try await getSessionStats(timeout: 10)
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      if let gate { await gate.enterAndWait() }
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
      if let gate { await gate.enterAndWait() }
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
      if let error = errorValue { throw error }
      return torrentsValue
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: torrentsValue,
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

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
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
      try await addTorrent(
        metainfoBase64: "",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: [],
        canSubmit: canSubmit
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

  private struct NamedError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
  }

  @Test("Filtering to an offline server reports its error instead of empty")
  @MainActor
  func testFilteredOfflineServerDoesNotReportEmpty() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(
      name: "Server B",
      host: "10.0.0.2",
      engine: .qbittorrent,
      password: "secret-b-password"
    )
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [],
      error: NamedError(message: "Connection refused for secret-b-password")
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: true),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    #expect(coordinator.viewState == .populated)
    #expect(coordinator.filteredServerState == nil)

    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.filteredServerState?.id == serverB.id)
    guard case .allOffline(let message) = coordinator.viewState else {
      Issue.record("Expected .allOffline for offline server B, got \(coordinator.viewState)")
      return
    }
    #expect(message.contains("Connection refused"))
    #expect(!message.contains("secret-b-password"))
    #expect(message.contains("REDACTED"))

    coordinator.setServerFilter(nil)
    #expect(coordinator.viewState == .populated)
    #expect(coordinator.filteredServerState == nil)
  }

  @Test("Filtering to a loading server reports loading even when another server is connected")
  @MainActor
  func testFilteredLoadingServerReportsLoading() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Server B", host: "10.0.0.2")
    let gateB = StubGate()
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [],
      gate: gateB
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    // Connect A first while B has not completed its initial poll.
    await coordinator.refreshServer(id: serverA.id, forceSessionFetch: true)
    #expect(coordinator.viewState == .populated)

    let pollB = Task { @MainActor in
      await coordinator.refreshServer(id: serverB.id, forceSessionFetch: true)
    }
    await gateB.waitUntilEntered()

    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.viewState == .loading)

    await gateB.release()
    await pollB.value
    #expect(coordinator.viewState == .empty)

    coordinator.clearFiltersAndSearch()
    #expect(coordinator.filteredServerState == nil)
    #expect(coordinator.viewState == .populated)
  }

  @Test("Filtering to a successfully empty server reports empty while A stays populated")
  @MainActor
  func testFilteredEmptyServerReportsEmpty() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Server B", host: "10.0.0.2")
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(profile: serverB, torrents: [])
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    #expect(coordinator.viewState == .populated)

    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.viewState == .empty)
    #expect(coordinator.visibleRows.isEmpty)
  }

  @Test("Offline error message comes from the filtered server rather than earlier servers")
  @MainActor
  func testFilteredOfflineUsesSelectedServerErrorAndCredentialWarning() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Server B", host: "10.0.0.2")
    let serverC = Self.makeProfile(name: "Server C", host: "10.0.0.3")
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [],
      error: NamedError(message: "Alpha timeout")
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [],
      error: NamedError(message: "Beta DNS failure")
    )
    let backendC = StubCombinedBackend(profile: serverC, torrents: [])
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      if profile.id == serverA.id { return backendA }
      if profile.id == serverB.id { return backendB }
      return backendC
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
        SavedServerState(
          profile: serverC,
          hasStoredPassword: true,
          credentialLoadWarning: "Keychain locked for Server C"
        ),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()

    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.viewState == .allOffline(message: "Beta DNS failure"))

    coordinator.setServerFilter(serverC.id)
    #expect(coordinator.viewState == .allOffline(message: "Keychain locked for Server C"))

    coordinator.setServerFilter(nil)
    #expect(coordinator.viewState == .allOffline(message: "Alpha timeout"))
  }

  @Test("Blank offline error falls back to single-server wording when filtered")
  @MainActor
  func testBlankOfflineErrorUsesScopedFallback() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Home Box", host: "10.0.0.2")
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [],
      error: NamedError(message: "   ")
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    coordinator.setServerFilter(serverB.id)

    L10n.withLanguageMode(.english) {
      coordinator.refreshLocalization()
      #expect(coordinator.viewState == .allOffline(message: "Home Box is currently offline."))
    }
    L10n.withLanguageMode(.spanish) {
      coordinator.refreshLocalization()
      #expect(
        coordinator.viewState == .allOffline(message: "Home Box está desconectado en este momento.")
      )
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      coordinator.refreshLocalization()
      #expect(coordinator.viewState == .allOffline(message: "Home Box 当前处于离线状态。"))
    }
  }

  @Test("Offline server with cached rows preserves stale rows and noResults count")
  @MainActor
  func testFilteredOfflineServerPreservesStaleRowsAndNoResults() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Server B", host: "10.0.0.2")
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [
        Self.makeTorrent(
          hash: "cccccccccccccccccccccccccccccccccccccccc",
          name: "Cached Release",
          status: .seed
        )
      ]
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    await backendB.setError(NamedError(message: "B went offline"))
    await coordinator.refreshServer(id: serverB.id, forceSessionFetch: true)

    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.viewState == .populated)
    let staleRow = try #require(coordinator.visibleRows.first)
    #expect(staleRow.name == "Cached Release")
    #expect(staleRow.isServerStale)

    coordinator.setFilter(.downloading)
    #expect(coordinator.viewState == .noResults(totalCount: 1))

    coordinator.setFilter(.all)
    coordinator.setSearchQuery("does-not-match")
    #expect(coordinator.viewState == .noResults(totalCount: 1))
  }

  @Test("Removing filtered server clears filteredServerState")
  @MainActor
  func testRemovingFilteredServerClearsFilter() async throws {
    let serverA = Self.makeProfile(name: "Server A", host: "10.0.0.1")
    let serverB = Self.makeProfile(name: "Server B", host: "10.0.0.2")
    let backendA = StubCombinedBackend(
      profile: serverA,
      torrents: [Self.makeTorrent(name: "Server A ISO")]
    )
    let backendB = StubCombinedBackend(
      profile: serverB,
      torrents: [],
      error: NamedError(message: "Offline")
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == serverA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: serverA, hasStoredPassword: false),
        SavedServerState(profile: serverB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    coordinator.setServerFilter(serverB.id)
    #expect(coordinator.filteredServerState?.id == serverB.id)
    #expect(coordinator.viewState == .allOffline(message: "Offline"))

    coordinator.updateServers([SavedServerState(profile: serverA, hasStoredPassword: false)])
    #expect(coordinator.filteredServerState == nil)
    #expect(coordinator.viewState == .populated)
  }

  @Test("New issue 575 localization keys have matching format specifiers")
  func testLocalizationFormatSpecifiers() throws {
    let keys = [
      "%@ is currently offline.",
      "Loading transfers from %@...",
      "No transfers match the active filter or search (%lld total on %@).",
      "No transfers were reported by %@.",
    ]
    let url = try #require(L10n.catalogURL())
    let data = try Data(contentsOf: url)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let strings = try #require(root["strings"] as? [String: Any])

    for key in keys {
      let entry = try #require(strings[key] as? [String: Any], "Missing key \(key)")
      #expect(entry["extractionState"] == nil)
      let localizations = try #require(entry["localizations"] as? [String: Any])
      let enEntry = try #require(localizations["en"] as? [String: Any])
      let enUnit = try #require(enEntry["stringUnit"] as? [String: Any])
      let enValue = try #require(enUnit["value"] as? String)
      let enSpecs = StringCatalog.formatSpecifiers(in: enValue)

      for locale in ["es", "zh-Hans"] {
        let locEntry = try #require(localizations[locale] as? [String: Any])
        let locUnit = try #require(locEntry["stringUnit"] as? [String: Any])
        let locValue = try #require(locUnit["value"] as? String)
        #expect(!locValue.isEmpty)
        #expect(StringCatalog.formatSpecifiers(in: locValue) == enSpecs)
      }
    }
  }
}
