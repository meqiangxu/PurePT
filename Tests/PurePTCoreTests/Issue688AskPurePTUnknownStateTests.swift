import Foundation
import Testing

@testable import PurePTCore

private final class Issue688CredentialBox: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var passwords: [UUID: String] = [:]

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.withLock { passwords[profileID] }
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.withLock { passwords[profileID] = password }
  }

  func deletePassword(for profileID: UUID) throws {
    lock.withLock { passwords[profileID] = nil }
  }
}

private actor Issue688StubBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private let torrents: [Torrent]

  init(profile: ServerProfile, torrents: [Torrent]) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue688-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
  }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }
  func setSession(_ updates: SessionUpdate) async throws { throw CancellationError() }
  func enforcePTSafeMode() async throws { throw CancellationError() }
  func getSessionStats() async throws -> SessionStats {
    SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
      pausedTorrentCount: torrents.filter { $0.telemetry.status && $0.status.isPaused }.count,
      torrentCount: torrents.count,
      uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
    )
  }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    try await getSessionStats()
  }
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: SessionStats(), summaries: [])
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
    guard let ids else { return torrents }
    let wanted = Set(ids)
    return torrents.filter { wanted.contains($0.id) }
  }
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult { throw CancellationError() }
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult { throw CancellationError() }
  func startTorrents(ids: [TorrentID]?) async throws { throw CancellationError() }
  func stopTorrents(ids: [TorrentID]?) async throws { throw CancellationError() }
  func verifyTorrents(ids: [TorrentID]) async throws { throw CancellationError() }
  func reannounceTorrents(ids: [TorrentID]) async throws { throw CancellationError() }
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    throw CancellationError()
  }
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    throw CancellationError()
  }
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    throw CancellationError()
  }
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    throw CancellationError()
  }
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    throw CancellationError()
  }
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    throw CancellationError()
  }
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    throw CancellationError()
  }
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    throw CancellationError()
  }
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    throw CancellationError()
  }
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    throw CancellationError()
  }
  func testConnection() async throws -> String { "Stub 1.0" }
}

@Suite("Issue #688 Ask PurePT Unknown Daemon States")
struct Issue688AskPurePTUnknownStateTests {
  private static let now = Date(timeIntervalSince1970: 1_750_000_000)

  private static func activePolicy() -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 24,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: false,
      trackerOverrides: []
    )
  }

  private static func makeStore(
    scope: String,
    engine: EngineKind
  ) throws -> (PurePTStore, ServerProfile, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue688CredentialBox())
    let profile = ServerProfile(
      id: UUID(),
      name: engine == .transmission ? "Tx Test" : "qB Test",
      host: "127.0.0.1",
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "",
      password: "secret",
      engine: engine
    )
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)
    try store.saveHitAndRunPolicy(activePolicy())
    return (store, profile, defaults, suiteName)
  }

  private static func decodeTransmissionTorrent(
    hash: String,
    id: Int,
    name: String,
    statusJSON: String?,
    rateDownload: Int64 = 0,
    error: Int = 0
  ) throws -> Torrent {
    let ts = Int64(now.timeIntervalSince1970)
    var fields: [String] = [
      "\"id\": \(id)",
      "\"hashString\": \"\(hash)\"",
      "\"name\": \"\(name)\"",
      "\"percentDone\": 1.0",
      "\"totalSize\": 1073741824",
      "\"sizeWhenDone\": 1073741824",
      "\"leftUntilDone\": 0",
      "\"rateDownload\": \(rateDownload)",
      "\"rateUpload\": 0",
      "\"uploadRatio\": 1.5",
      "\"uploadedEver\": 1610612736",
      "\"downloadedEver\": 1073741824",
      "\"eta\": -1",
      "\"error\": \(error)",
      "\"errorString\": \"\(error > 0 ? "tracker error" : "")\"",
      "\"downloadDir\": \"/downloads\"",
      "\"addedDate\": \(ts - 7200)",
      "\"doneDate\": \(ts - 3600)",
      "\"secondsSeeding\": 3600",
      "\"peersConnected\": 0",
      "\"isPrivate\": true",
      "\"labels\": []",
      "\"trackerStats\": [{\"id\": 1, \"announce\": \"https://tracker.example.com/a\","
        + " \"host\": \"tracker.example.com\"}]",
    ]
    if let statusJSON {
      fields.append("\"status\": \(statusJSON)")
    }
    let json = "{\(fields.joined(separator: ", "))}"
    return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
  }

  private static func decodeQBittorrentTorrent(
    hash: String,
    name: String,
    state: String,
    dlspeed: Int64 = 0
  ) throws -> Torrent {
    let ts = Int64(now.timeIntervalSince1970)
    let fields: [String] = [
      "\"hash\": \"\(hash)\"",
      "\"name\": \"\(name)\"",
      "\"state\": \"\(state)\"",
      "\"progress\": 1.0",
      "\"size\": 1073741824",
      "\"total_size\": 1073741824",
      "\"amount_left\": 0",
      "\"dlspeed\": \(dlspeed)",
      "\"upspeed\": 0",
      "\"ratio\": 1.5",
      "\"uploaded\": 1610612736",
      "\"downloaded\": 1073741824",
      "\"eta\": 8640000",
      "\"save_path\": \"/downloads\"",
      "\"added_on\": \(ts - 7200)",
      "\"completion_on\": \(ts - 3600)",
      "\"last_activity\": \(ts)",
      "\"seeding_time\": 3600",
      "\"num_seeds\": 0",
      "\"num_leechs\": 0",
      "\"category\": \"\"",
      "\"tags\": \"\"",
      "\"tracker\": \"https://tracker.example.com/announce\"",
    ]
    let json = "{\(fields.joined(separator: ", "))}"
    let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: Data(json.utf8))
    let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
    let tracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.com/announce",
      host: "tracker.example.com"
    )
    return snapshot.toTorrent(cachedTrackers: [tracker])
  }

  @Test("Transmission missing and unrecognized status excluded from paused and marked unknown")
  func testTransmissionUnknownAndStoppedStates() async throws {
    let (store, _, defaults, suiteName) = try Self.makeStore(
      scope: "issue688-tx",
      engine: .transmission
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let missingStatus = try Self.decodeTransmissionTorrent(
      hash: "1111111111111111111111111111111111111111",
      id: 1,
      name: "Tx Missing Status",
      statusJSON: nil
    )
    let unrecognizedStatus = try Self.decodeTransmissionTorrent(
      hash: "2222222222222222222222222222222222222222",
      id: 2,
      name: "Tx Unrecognized Status",
      statusJSON: "99"
    )
    let stoppedTorrent = try Self.decodeTransmissionTorrent(
      hash: "3333333333333333333333333333333333333333",
      id: 3,
      name: "Tx Genuine Stopped",
      statusJSON: "0"
    )

    #expect(missingStatus.telemetry.status == false)
    #expect(unrecognizedStatus.telemetry.status == false)
    #expect(stoppedTorrent.telemetry.status == true)
    #expect(stoppedTorrent.status == .stopped)

    let mixedService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue688StubBackend(
          profile: $0,
          torrents: [missingStatus, unrecognizedStatus, stoppedTorrent]
        )
      },
      nowProvider: { Self.now }
    )

    let paused = try await mixedService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(paused.matchedCount == 1)
    #expect(paused.returnedCount == 1)
    #expect(paused.payload.map(\.name) == ["Tx Genuine Stopped"])
    #expect(paused.payload.first?.status == "paused")
    #expect(paused.availability == .unknown)
    #expect(paused.coverage == .incomplete)

    let unfiltered = try await mixedService.queryTasks(scope: .active)
    #expect(unfiltered.matchedCount == 3)
    #expect(unfiltered.availability == .unknown)
    #expect(unfiltered.coverage == .incomplete)
    let statusesByName = Dictionary(
      uniqueKeysWithValues: unfiltered.payload.map { ($0.name, $0.status) })
    #expect(statusesByName["Tx Missing Status"] == "unknown")
    #expect(statusesByName["Tx Unrecognized Status"] == "unknown")
    #expect(statusesByName["Tx Genuine Stopped"] == "paused")

    let unknownOnlyService = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue688StubBackend(profile: $0, torrents: [missingStatus]) },
      nowProvider: { Self.now }
    )
    let unknownOnlyPaused = try await unknownOnlyService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(unknownOnlyPaused.matchedCount == 0)
    #expect(unknownOnlyPaused.payload.isEmpty)
    #expect(unknownOnlyPaused.availability == .unknown)
    #expect(unknownOnlyPaused.coverage == .incomplete)

    let stoppedOnlyService = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue688StubBackend(profile: $0, torrents: [stoppedTorrent]) },
      nowProvider: { Self.now }
    )
    let stoppedOnlyPaused = try await stoppedOnlyService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(stoppedOnlyPaused.matchedCount == 1)
    #expect(stoppedOnlyPaused.payload.first?.status == "paused")
    #expect(stoppedOnlyPaused.availability == .live)
    #expect(stoppedOnlyPaused.coverage == .complete)
  }

  @Test("qBittorrent unrecognized state excluded from paused and marked unknown")
  func testQBittorrentUnknownAndStoppedStates() async throws {
    let (store, _, defaults, suiteName) = try Self.makeStore(
      scope: "issue688-qb",
      engine: .qbittorrent
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let unknownState = try Self.decodeQBittorrentTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "qB Unknown State",
      state: "mysteryFutureState"
    )
    let stoppedTorrent = try Self.decodeQBittorrentTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "qB Genuine Stopped",
      state: "stoppedDL"
    )

    #expect(unknownState.telemetry.status == false)
    #expect(stoppedTorrent.telemetry.status == true)
    #expect(stoppedTorrent.status == .stopped)

    let mixedService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue688StubBackend(profile: $0, torrents: [unknownState, stoppedTorrent])
      },
      nowProvider: { Self.now }
    )

    let paused = try await mixedService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(paused.matchedCount == 1)
    #expect(paused.payload.map(\.name) == ["qB Genuine Stopped"])
    #expect(paused.payload.first?.status == "paused")
    #expect(paused.availability == .unknown)
    #expect(paused.coverage == .incomplete)

    let unfiltered = try await mixedService.queryTasks(scope: .active)
    #expect(unfiltered.matchedCount == 2)
    #expect(unfiltered.availability == .unknown)
    #expect(unfiltered.coverage == .incomplete)
    let statusesByName = Dictionary(
      uniqueKeysWithValues: unfiltered.payload.map { ($0.name, $0.status) })
    #expect(statusesByName["qB Unknown State"] == "unknown")
    #expect(statusesByName["qB Genuine Stopped"] == "paused")

    let stoppedOnlyService = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue688StubBackend(profile: $0, torrents: [stoppedTorrent]) },
      nowProvider: { Self.now }
    )
    let stoppedOnlyPaused = try await stoppedOnlyService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(stoppedOnlyPaused.matchedCount == 1)
    #expect(stoppedOnlyPaused.payload.first?.status == "paused")
    #expect(stoppedOnlyPaused.availability == .live)
    #expect(stoppedOnlyPaused.coverage == .complete)
  }

  @Test("Status-sensitive filters reject unknown status while non-status filters remain usable")
  func testStatusSensitiveVsNonStatusFilters() throws {
    let unknownActiveError = try Self.decodeTransmissionTorrent(
      hash: "cccccccccccccccccccccccccccccccccccccccc",
      id: 10,
      name: "Unknown Active Error",
      statusJSON: nil,
      rateDownload: 1024,
      error: 2
    )
    #expect(unknownActiveError.telemetry.status == false)

    #expect(
      PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .paused) == false)
    #expect(
      PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .downloading) == false
    )
    #expect(
      PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .seeding) == false)
    #expect(
      PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .verifying) == false
    )
    #expect(PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .all) == true)
    #expect(
      PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .active) == true)
    #expect(PurePTAutomationService.matchesStatusFilter(unknownActiveError, filter: .error) == true)

    let summary = PurePTAutomationService.makeTorrentSummary(
      unknownActiveError,
      evaluation: HitAndRunEvaluation.notApplicable(for: unknownActiveError)
    )
    #expect(summary.status == "unknown")
  }

  @Test("Multi-server query with unknown status and missing server reports incomplete")
  func testMultiServerUnknownStatusWithMissingServerReportsIncomplete() async throws {
    let (store, profile, defaults, suiteName) = try Self.makeStore(
      scope: "issue688-multiserver-missing",
      engine: .transmission
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let missingStatus = try Self.decodeTransmissionTorrent(
      hash: "dddddddddddddddddddddddddddddddddddddddd",
      id: 20,
      name: "Tx Missing Status Multi",
      statusJSON: nil
    )
    let missingServerID = UUID()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue688StubBackend(profile: $0, torrents: [missingStatus]) },
      nowProvider: { Self.now }
    )

    let paused = try await service.queryTasks(
      scope: .servers([profile.id, missingServerID]),
      filter: AskPurePTTaskFilter(status: "paused")
    )
    #expect(paused.matchedCount == 0)
    #expect(paused.payload.isEmpty)
    #expect(paused.serverFailures.count == 1)
    #expect(paused.serverFailures.first?.serverID == missingServerID)
    #expect(paused.availability == .unknown)
    #expect(paused.coverage == .incomplete)

    let unfiltered = try await service.queryTasks(
      scope: .servers([profile.id, missingServerID])
    )
    #expect(unfiltered.matchedCount == 1)
    #expect(unfiltered.payload.first?.status == "unknown")
    #expect(unfiltered.payload.first?.hitAndRunRuleStatus == .configured)
    #expect(unfiltered.serverFailures.count == 1)
    #expect(unfiltered.availability == .unknown)
    #expect(unfiltered.coverage == .incomplete)
  }
}
