import Foundation
import Testing

@testable import PurePTCore

private final class Issue694CredentialBox: CredentialStoring, @unchecked Sendable {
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

private actor Issue694StubBackend: TorrentBackend {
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
    BackendSessionSyncState(sessionID: "issue694-session", rotationCount: 0)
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
      downloadSpeed: 0,
      pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
      torrentCount: torrents.count,
      uploadSpeed: 0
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
  ) async throws { throw CancellationError() }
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

@Suite("Issue 694 Ask PurePT unknown torrent privacy")
struct Issue694AskPurePTUnknownPrivacyTests {
  private static let now = Date(timeIntervalSince1970: 1_750_000_000)

  private static func makeFixture(
    scope: String,
    engine: EngineKind,
    policy: HitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0),
      privateTorrentsOnly: true
    )
  ) throws -> (PurePTStore, ServerProfile, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let credentials = Issue694CredentialBox()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let profile = ServerProfile(
      id: UUID(),
      name: "Server-\(engine.rawValue)",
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
    try store.saveHitAndRunPolicy(policy)
    return (store, profile, defaults, suiteName)
  }

  private static func decodeTransmissionTorrent(
    hash: String,
    id: Int,
    name: String,
    isPrivateJSON: String?
  ) throws -> Torrent {
    let ts = Int64(now.timeIntervalSince1970)
    var fields: [String] = [
      "\"id\": \(id)",
      "\"hashString\": \"\(hash)\"",
      "\"name\": \"\(name)\"",
      "\"status\": 6",
      "\"percentDone\": 1.0",
      "\"totalSize\": 1073741824",
      "\"sizeWhenDone\": 1073741824",
      "\"leftUntilDone\": 0",
      "\"rateDownload\": 0",
      "\"rateUpload\": 0",
      "\"uploadRatio\": 0.5",
      "\"uploadedEver\": 536870912",
      "\"downloadedEver\": 1073741824",
      "\"eta\": -1",
      "\"error\": 0",
      "\"errorString\": \"\"",
      "\"downloadDir\": \"/downloads\"",
      "\"addedDate\": \(ts - 7200)",
      "\"doneDate\": \(ts - 3600)",
      "\"secondsSeeding\": 3600",
      "\"peersConnected\": 0",
      "\"labels\": []",
      "\"trackerStats\": [{\"id\": 1, \"announce\": \"https://tracker.example.com/a\","
        + " \"host\": \"tracker.example.com\"}]",
    ]
    if let isPrivateJSON {
      fields.append("\"isPrivate\": \(isPrivateJSON)")
    }
    let json = "{\(fields.joined(separator: ", "))}"
    return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
  }

  private static func decodeQBittorrentTorrent(
    hash: String,
    name: String,
    isPrivateJSON: String?
  ) throws -> Torrent {
    let ts = Int64(now.timeIntervalSince1970)
    var fields: [String] = [
      "\"hash\": \"\(hash)\"",
      "\"name\": \"\(name)\"",
      "\"state\": \"uploading\"",
      "\"progress\": 1.0",
      "\"size\": 1073741824",
      "\"total_size\": 1073741824",
      "\"amount_left\": 0",
      "\"dlspeed\": 0",
      "\"upspeed\": 0",
      "\"ratio\": 0.5",
      "\"uploaded\": 536870912",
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
    if let isPrivateJSON {
      fields.append("\"is_private\": \(isPrivateJSON)")
    }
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

  private static func assertPrivacyTriplet(
    engine: EngineKind,
    unknown: Torrent,
    explicitPublic: Torrent,
    explicitPrivate: Torrent,
    scope: String
  ) async throws {
    let (store, profile, defaults, suiteName) = try makeFixture(scope: scope, engine: engine)
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let policy = store.loadHitAndRunPolicy()
    #expect(unknown.isPrivate == false)
    #expect(unknown.isPrivateUnknown == true)
    #expect(explicitPublic.isPrivate == false)
    #expect(explicitPublic.isPrivateUnknown == false)
    #expect(explicitPrivate.isPrivate == true)
    #expect(explicitPrivate.isPrivateUnknown == false)

    // Native policy treats unknown privacy conservatively (never public).
    #expect(policy.applicableRules(for: unknown, trackerProfiles: []).count == 1)
    #expect(policy.applicableRules(for: explicitPublic, trackerProfiles: []).isEmpty)
    #expect(policy.applicableRules(for: explicitPrivate, trackerProfiles: []).count == 1)

    let torrents = [unknown, explicitPublic, explicitPrivate]
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue694StubBackend(profile: $0, torrents: torrents) },
      nowProvider: { now }
    )
    let result = try await queryService.queryTasks(
      scope: .server(profile.id),
      filter: AskPurePTTaskFilter(limit: 10)
    )
    let byID = Dictionary(uniqueKeysWithValues: result.payload.map { ($0.torrentID, $0) })
    let unknownItem = try #require(byID[unknown.id.rawValue])
    let publicItem = try #require(byID[explicitPublic.id.rawValue])
    let privateItem = try #require(byID[explicitPrivate.id.rawValue])

    #expect(unknownItem.isPrivate == false)
    #expect(unknownItem.isPrivateUnknown == true)
    #expect(publicItem.isPrivate == false)
    #expect(publicItem.isPrivateUnknown == false)
    #expect(privateItem.isPrivate == true)
    #expect(privateItem.isPrivateUnknown == false)

    // Unknown task stays distinguishable from confirmed public task in JSON too.
    let taskEncoder = JSONEncoder()
    taskEncoder.outputFormatting = [.sortedKeys]
    let unknownJSON = try #require(String(data: taskEncoder.encode(unknownItem), encoding: .utf8))
    let publicJSON = try #require(String(data: taskEncoder.encode(publicItem), encoding: .utf8))
    #expect(unknownJSON.contains("\"isPrivateUnknown\":true"))
    #expect(publicJSON.contains("\"isPrivateUnknown\":false"))
    #expect(unknownItem.isHitAndRunProtected == true)
    #expect(publicItem.isHitAndRunProtected == false)
    #expect(privateItem.isHitAndRunProtected == true)

    // Guarded model input preserves isPrivateUnknown on every row.
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id]),
      nowProvider: { now }
    )
    let bundle = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(
        operation: "query_tasks",
        filter: AskPurePTTaskFilter(limit: 10)
      ),
      question: "Summarize task privacy and H&R status."
    )
    guard case .tasks(let modelRows) = bundle.input.payload else {
      Issue.record("Expected tasks payload in prepared model input")
      return
    }
    #expect(modelRows.count == 3)
    let unknownRows = modelRows.filter { $0.isPrivateUnknown }
    let publicRows = modelRows.filter { !$0.isPrivateUnknown && !$0.isPrivate }
    let privateRows = modelRows.filter { !$0.isPrivateUnknown && $0.isPrivate }
    #expect(unknownRows.count == 1)
    #expect(publicRows.count == 1)
    #expect(privateRows.count == 1)
    #expect(unknownRows[0].isPrivate == false)
    #expect(unknownRows[0].isHitAndRunProtected == true)
    #expect(publicRows[0].isHitAndRunProtected == false)
    #expect(privateRows[0].isHitAndRunProtected == true)

    let modelEncoder = JSONEncoder()
    modelEncoder.outputFormatting = [.sortedKeys]
    modelEncoder.dateEncodingStrategy = .iso8601
    let modelDecoder = JSONDecoder()
    modelDecoder.dateDecodingStrategy = .iso8601
    let decodedModelInput = try modelDecoder.decode(
      AskPurePTModelInput.self,
      from: modelEncoder.encode(bundle.input)
    )
    #expect(decodedModelInput == bundle.input)
  }

  @Test("Transmission preserves unknown, public, and private flags in Ask PurePT")
  func testTransmissionPrivacyTriplet() async throws {
    let unknown = try Self.decodeTransmissionTorrent(
      hash: "1111111111111111111111111111111111111111",
      id: 1,
      name: "Tx Unknown",
      isPrivateJSON: nil
    )
    let explicitPublic = try Self.decodeTransmissionTorrent(
      hash: "2222222222222222222222222222222222222222",
      id: 2,
      name: "Tx Public",
      isPrivateJSON: "false"
    )
    let explicitPrivate = try Self.decodeTransmissionTorrent(
      hash: "3333333333333333333333333333333333333333",
      id: 3,
      name: "Tx Private",
      isPrivateJSON: "true"
    )
    try await Self.assertPrivacyTriplet(
      engine: .transmission,
      unknown: unknown,
      explicitPublic: explicitPublic,
      explicitPrivate: explicitPrivate,
      scope: "issue694-tx"
    )
  }

  @Test("qBittorrent preserves unknown, public, and private flags in Ask PurePT")
  func testQBittorrentPrivacyTriplet() async throws {
    let unknown = try Self.decodeQBittorrentTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "QBit Unknown",
      isPrivateJSON: nil
    )
    let explicitPublic = try Self.decodeQBittorrentTorrent(
      hash: "5555555555555555555555555555555555555555",
      name: "QBit Public",
      isPrivateJSON: "false"
    )
    let explicitPrivate = try Self.decodeQBittorrentTorrent(
      hash: "6666666666666666666666666666666666666666",
      name: "QBit Private",
      isPrivateJSON: "true"
    )
    try await Self.assertPrivacyTriplet(
      engine: .qbittorrent,
      unknown: unknown,
      explicitPublic: explicitPublic,
      explicitPrivate: explicitPrivate,
      scope: "issue694-qbit"
    )
  }

  @Test("Contradictory private true with isPrivateUnknown true normalizes to unknown non-private")
  func testContradictoryUnknownPrivacyNormalizesToFalse() async throws {
    let (store, profile, defaults, suiteName) = try Self.makeFixture(
      scope: "issue694-contradictory",
      engine: .qbittorrent
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let contradictory = Torrent(
      id: TorrentID("7777777777777777777777777777777777777777"),
      name: "Contradictory",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 500_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: Self.now.timeIntervalSince1970 - 7200,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      isPrivateUnknown: true,
      secondsSeeding: 3600,
      doneDate: Self.now.timeIntervalSince1970 - 3600,
      activityDate: Self.now.timeIntervalSince1970
    )
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue694StubBackend(profile: $0, torrents: [contradictory]) },
      nowProvider: { Self.now }
    )
    let result = try await queryService.queryTasks(
      scope: .server(profile.id),
      filter: AskPurePTTaskFilter(limit: 10)
    )
    let item = try #require(result.payload.first)
    #expect(item.isPrivate == false)
    #expect(item.isPrivateUnknown == true)

    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id]),
      nowProvider: { Self.now }
    )
    let bundle = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(
        operation: "query_tasks",
        filter: AskPurePTTaskFilter(limit: 10)
      ),
      question: "Check privacy state."
    )
    guard case .tasks(let rows) = bundle.input.payload, let row = rows.first else {
      Issue.record("Expected single model task row")
      return
    }
    #expect(row.isPrivate == false)
    #expect(row.isPrivateUnknown == true)
  }
}
