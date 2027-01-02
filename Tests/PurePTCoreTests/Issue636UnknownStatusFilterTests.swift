import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #636 Unknown Status Filter")
struct Issue636UnknownStatusFilterTests {
  private static func makeProfile(
    name: String = "qBit Server",
    host: String = "10.0.0.10",
    engine: EngineKind = .qbittorrent
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "",
      password: "",
      engine: engine
    )
  }

  private static func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .stopped,
    hasStatusEvidence: Bool,
    error: Int = 0,
    errorString: String = ""
  ) -> Torrent {
    var torrent = Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: 0.5,
      totalSize: 1_000_000,
      leftUntilDone: 500_000,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 500_000,
      downloadedEver: 500_000,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      secondsSeeding: 0
    )
    torrent.telemetry.status = hasStatusEvidence
    return torrent
  }

  private final class QBitStateTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var payloadJSON: String

    init(payloadJSON: String) {
      self.payloadJSON = payloadJSON
    }

    func setPayloadJSON(_ json: String) {
      lock.withLock { payloadJSON = json }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      guard let url = request.url else {
        throw URLError(.badURL)
      }
      let path = url.path
      let body: String
      var headers: [String: String] = ["Content-Type": "application/json"]
      if path.hasSuffix("/api/v2/auth/login") {
        body = "Ok."
        headers["Content-Type"] = "text/plain"
        headers["Set-Cookie"] = "SID=test-sid; Path=/"
      } else if path.hasSuffix("/api/v2/app/webapiVersion") {
        body = "2.11.0"
        headers["Content-Type"] = "text/plain"
      } else if path.hasSuffix("/api/v2/app/preferences") {
        body = #"{"dht":false,"pex":false,"lsd":false}"#
      } else if path.hasSuffix("/api/v2/transfer/info") {
        body = #"{"dl_info_speed":0,"up_info_speed":0}"#
      } else if path.hasSuffix("/api/v2/torrents/info") {
        body = lock.withLock { payloadJSON }
      } else {
        body = "{}"
      }
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
      guard let response else {
        throw URLError(.badServerResponse)
      }
      return (Data(body.utf8), response)
    }
  }

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private var profileValue: ServerProfile
    private var torrents: [Torrent]

    init(profile: ServerProfile, torrents: [Torrent]) {
      self.engineKind = profile.engine
      self.profileValue = profile
      self.torrents = torrents
    }

    var currentProfile: ServerProfile { profileValue }
    var currentProfileEpoch: UInt64 { 1 }
    var sessionSyncState: BackendSessionSyncState {
      BackendSessionSyncState(sessionID: "session-\(profileValue.id.uuidString)", rotationCount: 0)
    }

    func updateProfile(_ newProfile: ServerProfile) {
      profileValue = newProfile
    }

    func clearSession() {}

    func setTorrents(_ next: [Torrent]) {
      torrents = next
    }

    func testConnection() async throws -> String { "Stub 1.0" }
    func getSession() async throws -> SessionConfig {
      try await getSession(timeout: 10)
    }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats {
      try await getSessionStats(timeout: 10)
    }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: torrents.filter(\.isActive).count,
        downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
        pausedTorrentCount: torrents.filter { $0.telemetry.status && $0.status.isPaused }.count,
        torrentCount: torrents.count,
        uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
      )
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
      torrents
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: torrents,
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

  @Test("FleetTorrentSummary preserves hasStatusEvidence and TorrentFilter excludes unknowns")
  func testSummaryAndFilterRespectStatusEvidence() {
    let unknownTorrent = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Unknown Status",
      status: .stopped,
      hasStatusEvidence: false
    )
    let stoppedTorrent = Self.makeTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "Stopped Status",
      status: .stopped,
      hasStatusEvidence: true
    )

    let unknownSummary = FleetTorrentSummary(torrent: unknownTorrent)
    let stoppedSummary = FleetTorrentSummary(torrent: stoppedTorrent)

    #expect(!unknownSummary.hasStatusEvidence)
    #expect(unknownSummary.status == .stopped)
    #expect(!TorrentFilter.paused.matches(unknownSummary))
    #expect(!TorrentFilter.downloading.matches(unknownSummary))
    #expect(!TorrentFilter.seeding.matches(unknownSummary))
    #expect(TorrentFilter.all.matches(unknownSummary))

    let copiedUnknown = unknownSummary.updatingRates(rateDownload: 1024, rateUpload: 0)
    #expect(!copiedUnknown.hasStatusEvidence)

    #expect(stoppedSummary.hasStatusEvidence)
    #expect(stoppedSummary.status == .stopped)
    #expect(TorrentFilter.paused.matches(stoppedSummary))

    let unverifiedDownload = FleetTorrentSummary(
      id: TorrentID("3333333333333333333333333333333333333333"),
      name: "Unverified Download",
      status: .download,
      hasStatusEvidence: false,
      percentDone: 0.2,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false
    )
    #expect(!TorrentFilter.downloading.matches(unverifiedDownload))

    let unverifiedSeed = FleetTorrentSummary(
      id: TorrentID("4444444444444444444444444444444444444444"),
      name: "Unverified Seed",
      status: .seed,
      hasStatusEvidence: false,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false
    )
    #expect(!TorrentFilter.seeding.matches(unverifiedSeed))
  }

  @Test("CombinedTransferRowPresentation renders unavailable status instead of Paused")
  func testRowPresentationRendersUnavailableStatus() {
    L10n.withLanguageMode(.english) {
      let profile = Self.makeProfile()
      let server = CombinedServerState(
        id: profile.id,
        profileName: profile.name,
        redactedEndpoint: profile.host,
        engine: profile.engine,
        health: .healthy,
        isConnected: true,
        isStale: false,
        freshnessState: .fresh(lastUpdated: Date()),
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 0,
        totalTorrentCount: 1,
        errorTorrentCount: 0,
        isPTSafe: true,
        lastErrorMessage: nil,
        lastUpdatedAt: Date()
      )

      let unknownSummary = FleetTorrentSummary(
        torrent: Self.makeTorrent(
          hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          name: "Omitted State Task",
          status: .stopped,
          hasStatusEvidence: false
        )
      )
      let unknownRow = CombinedTransferRowPresentation(
        summary: unknownSummary,
        server: server,
        locale: "en"
      )
      #expect(!unknownRow.hasStatusEvidence)
      #expect(unknownRow.stateLabel == "—")
      #expect(unknownRow.stateSymbolName == "questionmark.circle")

      let errorUnknownSummary = FleetTorrentSummary(
        torrent: Self.makeTorrent(
          hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          name: "Unknown Status With Error",
          status: .stopped,
          hasStatusEvidence: false,
          error: 3,
          errorString: "Tracker failure"
        )
      )
      let errorUnknownRow = CombinedTransferRowPresentation(
        summary: errorUnknownSummary,
        server: server,
        locale: "en"
      )
      #expect(!errorUnknownRow.hasStatusEvidence)
      #expect(errorUnknownRow.stateLabel == "—")
      #expect(errorUnknownRow.stateSymbolName == "exclamationmark.triangle.fill")

      let stoppedSummary = FleetTorrentSummary(
        torrent: Self.makeTorrent(
          hash: "cccccccccccccccccccccccccccccccccccccccc",
          name: "Stopped Task",
          status: .stopped,
          hasStatusEvidence: true
        )
      )
      let stoppedRow = CombinedTransferRowPresentation(
        summary: stoppedSummary,
        server: server,
        locale: "en"
      )
      #expect(stoppedRow.hasStatusEvidence)
      #expect(stoppedRow.stateLabel == "Paused")
      #expect(stoppedRow.stateSymbolName == TorrentStatus.stopped.symbolName)
    }
  }

  @Test("All Servers excludes omitted and unknown qBittorrent states from Paused filter and count")
  @MainActor
  func testQBittorrentOmittedUnknownAndStoppedStates() async throws {
    let profile = Self.makeProfile()
    let omittedHash = "1111111111111111111111111111111111111111"
    let unknownHash = "2222222222222222222222222222222222222222"
    let stoppedHash = "3333333333333333333333333333333333333333"
    let torrentsInfo = """
      [
        {"hash": "\(omittedHash)", "name": "Omitted State", "size": 1000},
        {"hash": "\(unknownHash)", "name": "Unknown State", "state": "futureUnknown", "size": 1000},
        {"hash": "\(stoppedHash)", "name": "Stopped State", "state": "stoppedDL", "size": 1000}
      ]
      """
    let transport = QBitStateTransport(payloadJSON: torrentsInfo)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let coordinator = MobileFleetTransferCoordinator { _, _ in backend }
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await L10n.withLanguageMode(.english) {
      await coordinator.refreshAll()
      #expect(coordinator.filterCounts[.all] == 3)
      #expect(coordinator.filterCounts[.paused] == 1)

      let byName = Dictionary(
        uniqueKeysWithValues: coordinator.visibleRows.map { ($0.name, $0) }
      )
      #expect(byName["Omitted State"]?.hasStatusEvidence == false)
      #expect(byName["Omitted State"]?.stateLabel == "—")
      #expect(byName["Omitted State"]?.stateSymbolName == "questionmark.circle")

      #expect(byName["Unknown State"]?.hasStatusEvidence == false)
      #expect(byName["Unknown State"]?.stateLabel == "—")
      #expect(byName["Unknown State"]?.stateSymbolName == "questionmark.circle")

      #expect(byName["Stopped State"]?.hasStatusEvidence == true)
      #expect(byName["Stopped State"]?.stateLabel == "Paused")

      coordinator.setFilter(.paused)
      #expect(coordinator.visibleRows.map(\.name) == ["Stopped State"])
    }
  }

  @Test("Filter mask and row label invalidate when status evidence flips on fallback .stopped")
  @MainActor
  func testFilterMaskInvalidatesWhenStatusEvidenceChanges() async throws {
    let profile = Self.makeProfile(engine: .transmission)
    let hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let backend = StubBackend(
      profile: profile,
      torrents: [
        Self.makeTorrent(
          hash: hash,
          name: "Toggle Task",
          status: .stopped,
          hasStatusEvidence: false
        )
      ]
    )
    let coordinator = MobileFleetTransferCoordinator { _, _ in backend }
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await L10n.withLanguageMode(.english) {
      // Phase 1: omitted / unknown status (fallback .stopped, hasStatusEvidence = false).
      await coordinator.refreshAll()
      #expect(coordinator.filterCounts[.paused] == 0)
      #expect(coordinator.visibleRows.first?.hasStatusEvidence == false)
      #expect(coordinator.visibleRows.first?.stateLabel == "—")

      coordinator.setFilter(.paused)
      #expect(coordinator.visibleRows.isEmpty)

      // Phase 2: daemon now reports genuine .stopped (status enum unchanged).
      await backend.setTorrents([
        Self.makeTorrent(
          hash: hash,
          name: "Toggle Task",
          status: .stopped,
          hasStatusEvidence: true
        )
      ])
      await coordinator.refreshAll()
      #expect(coordinator.filterCounts[.paused] == 1)
      #expect(coordinator.visibleRows.count == 1)
      #expect(coordinator.visibleRows.first?.hasStatusEvidence == true)
      #expect(coordinator.visibleRows.first?.stateLabel == "Paused")
      #expect(coordinator.visibleRows.first?.stateSymbolName == TorrentStatus.stopped.symbolName)

      // Phase 3: daemon drops status again (fallback .stopped, hasStatusEvidence = false).
      await backend.setTorrents([
        Self.makeTorrent(
          hash: hash,
          name: "Toggle Task",
          status: .stopped,
          hasStatusEvidence: false
        )
      ])
      await coordinator.refreshAll()
      #expect(coordinator.filterCounts[.paused] == 0)
      #expect(coordinator.visibleRows.isEmpty)

      coordinator.setFilter(.all)
      #expect(coordinator.visibleRows.count == 1)
      #expect(coordinator.visibleRows.first?.hasStatusEvidence == false)
      #expect(coordinator.visibleRows.first?.stateLabel == "—")
      #expect(coordinator.visibleRows.first?.stateSymbolName == "questionmark.circle")
    }
  }
}
