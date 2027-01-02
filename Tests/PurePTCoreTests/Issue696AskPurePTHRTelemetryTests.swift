import Foundation
import Testing

@testable import PurePTCore

private final class Issue696CredentialBox: CredentialStoring, @unchecked Sendable {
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

private actor Issue696MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private let torrents: [Torrent]
  private let sessionConfig: SessionConfig

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue696-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
  func setSession(_ updates: SessionUpdate) async throws {
    throw CancellationError()
  }
  func enforcePTSafeMode() async throws {
    throw CancellationError()
  }
  func getSessionStats() async throws -> SessionStats {
    SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
      pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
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
  ) async throws -> AddTorrentResult {
    throw CancellationError()
  }
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    throw CancellationError()
  }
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
}

@Suite("Issue #696 Ask PurePT H&R Telemetry")
struct Issue696AskPurePTHRTelemetryTests {
  private static let sharedHash = "0123456789abcdef0123456789abcdef01234567"

  private static func ratioOnlyPolicy(targetRatio: Double = 1.0) -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: nil,
        targetRatio: targetRatio,
        conditionMode: .either
      ),
      privateTorrentsOnly: false,
      trackerOverrides: []
    )
  }

  private static func makeStore(
    scope: String,
    profile: ServerProfile,
    policy: HitAndRunPolicy
  ) throws -> (PurePTStore, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue696CredentialBox())
    var storedProfile = profile
    storedProfile.password = "secret"
    try store.upsertProfile(storedProfile, credentialUpdate: .set)
    store.setSelectedProfileID(storedProfile.id)
    try store.saveHitAndRunPolicy(policy)
    return (store, defaults, suiteName)
  }

  private static func decodeQBittorrentTorrent(
    ratioJSON: String?,
    seedingTimeJSON: String? = "7200",
    progressJSON: String? = "1.0",
    amountLeftJSON: String? = "0",
    now: Date
  ) throws -> Torrent {
    let doneOn = Int64(now.addingTimeInterval(-7200).timeIntervalSince1970)
    var fields: [String] = [
      "\"hash\": \"\(sharedHash)\"",
      "\"name\": \"Ratio Only Task\"",
      "\"state\": \"stalledUP\"",
      "\"size\": 1073741824",
      "\"total_size\": 1073741824",
      "\"completion_on\": \(doneOn)",
      "\"added_on\": \(doneOn - 600)",
      "\"last_activity\": \(Int64(now.timeIntervalSince1970))",
      "\"save_path\": \"/downloads\"",
      "\"tracker\": \"https://tracker.example.com/announce\"",
    ]
    if let progressJSON {
      fields.append("\"progress\": \(progressJSON)")
    }
    if let amountLeftJSON {
      fields.append("\"amount_left\": \(amountLeftJSON)")
    }
    if let ratioJSON {
      fields.append("\"ratio\": \(ratioJSON)")
    }
    if let seedingTimeJSON {
      fields.append("\"seeding_time\": \(seedingTimeJSON)")
    }
    let json = "{\(fields.joined(separator: ", "))}"
    let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: Data(json.utf8))
    let snapshot = QBittorrentTorrentSnapshot(hash: sharedHash, patch: patch)
    let tracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.com/announce",
      host: "tracker.example.com"
    )
    return snapshot.toTorrent(cachedTrackers: [tracker])
  }

  @Test("Missing ratio fails closed for ratio-only H&R across live, filtered tasks, and reclaim")
  func testMissingRatioTelemetryFailsClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "qB Missing Ratio",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue696-missing-ratio",
      profile: profile,
      policy: Self.ratioOnlyPolicy(targetRatio: 1.0)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let torrent = try Self.decodeQBittorrentTorrent(
      ratioJSON: nil,
      seedingTimeJSON: "7200",
      now: now
    )
    #expect(torrent.uploadRatio == 0)
    #expect(torrent.telemetry.ratio == false)
    #expect(torrent.telemetry.seedingTime == true)
    #expect(torrent.isCompleted == true)

    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue696MockBackend(profile: $0, torrents: [torrent]) },
      nowProvider: { now }
    )

    let liveStatus = try await service.getLiveStatus(scope: .active)
    #expect(liveStatus.availability == .unknown)
    #expect(liveStatus.coverage == .incomplete)
    #expect(liveStatus.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(liveStatus.payload.first?.protectedHitAndRunCount == nil)

    let allTasks = try await service.queryTasks(scope: .active)
    #expect(allTasks.coverage == .incomplete)
    #expect(allTasks.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(allTasks.payload.first?.isHitAndRunProtected == nil)

    let protectedTasks = try await service.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(hitAndRunStatus: "protected")
    )
    #expect(protectedTasks.coverage == .incomplete)
    #expect(protectedTasks.matchedCount == 0)
    #expect(protectedTasks.payload.isEmpty)

    let reclaim = try await service.getReclaimCandidates(scope: .active)
    #expect(reclaim.availability == .unknown)
    #expect(reclaim.coverage == .incomplete)
    #expect(reclaim.payload.hitAndRunRuleStatus == .unknown)
    #expect(reclaim.payload.totalReclaimableBytes == nil)
    #expect(reclaim.payload.lockedHitAndRunCount == nil)
    #expect(reclaim.payload.lockedHitAndRunBytes == nil)
    #expect(reclaim.payload.candidates.isEmpty)
  }

  @Test("Explicit zero ratio evaluates ratio-only H&R protection across all Ask PurePT queries")
  func testExplicitZeroRatioReportsProtected() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "qB Explicit Zero Ratio",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue696-explicit-zero-ratio",
      profile: profile,
      policy: Self.ratioOnlyPolicy(targetRatio: 1.0)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let torrent = try Self.decodeQBittorrentTorrent(
      ratioJSON: "0.0",
      seedingTimeJSON: nil,
      now: now
    )
    #expect(torrent.uploadRatio == 0)
    #expect(torrent.telemetry.ratio == true)
    #expect(torrent.telemetry.seedingTime == false)
    #expect(torrent.isCompleted == true)

    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { Issue696MockBackend(profile: $0, torrents: [torrent]) },
      nowProvider: { now }
    )

    let liveStatus = try await service.getLiveStatus(scope: .active)
    #expect(liveStatus.availability == .live)
    #expect(liveStatus.coverage == .complete)
    #expect(liveStatus.payload.first?.hitAndRunRuleStatus == .configured)
    #expect(liveStatus.payload.first?.protectedHitAndRunCount == 1)

    let allTasks = try await service.queryTasks(scope: .active)
    #expect(allTasks.coverage == .complete)
    #expect(allTasks.payload.first?.hitAndRunRuleStatus == .configured)
    #expect(allTasks.payload.first?.isHitAndRunProtected == true)

    let protectedTasks = try await service.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(hitAndRunStatus: "protected")
    )
    #expect(protectedTasks.coverage == .complete)
    #expect(protectedTasks.matchedCount == 1)
    #expect(protectedTasks.payload.first?.isHitAndRunProtected == true)

    let reclaim = try await service.getReclaimCandidates(scope: .active)
    #expect(reclaim.availability == .empty)
    #expect(reclaim.coverage == .empty)
    #expect(reclaim.payload.hitAndRunRuleStatus == .configured)
    #expect(reclaim.payload.lockedHitAndRunCount == 1)
    #expect(reclaim.payload.lockedHitAndRunBytes == torrent.totalSize)
    #expect(reclaim.payload.candidates.isEmpty)
  }

  @Test("Missing completion or progress telemetry fails closed for active H&R rules")
  func testMissingCompletionOrProgressTelemetryFailsClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "qB Missing Completion",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue696-missing-completion-progress",
      profile: profile,
      policy: Self.ratioOnlyPolicy(targetRatio: 1.0)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let missingCompletion = try Self.decodeQBittorrentTorrent(
      ratioJSON: "0.0",
      amountLeftJSON: nil,
      now: now
    )
    #expect(missingCompletion.telemetry.completion == false)

    let missingProgress = try Self.decodeQBittorrentTorrent(
      ratioJSON: "0.0",
      progressJSON: nil,
      now: now
    )
    #expect(missingProgress.telemetry.progress == false)

    for torrent in [missingCompletion, missingProgress] {
      let service = AskPurePTQueryService(
        store: store,
        backendFactory: { Issue696MockBackend(profile: $0, torrents: [torrent]) },
        nowProvider: { now }
      )

      let liveStatus = try await service.getLiveStatus(scope: .active)
      #expect(liveStatus.availability == .unknown)
      #expect(liveStatus.coverage == .incomplete)
      #expect(liveStatus.payload.first?.protectedHitAndRunCount == nil)

      let tasks = try await service.queryTasks(
        scope: .active,
        filter: AskPurePTTaskFilter(hitAndRunStatus: "protected")
      )
      #expect(tasks.coverage == .incomplete)
      #expect(tasks.matchedCount == 0)

      let reclaim = try await service.getReclaimCandidates(scope: .active)
      #expect(reclaim.availability == .unknown)
      #expect(reclaim.coverage == .incomplete)
      #expect(reclaim.payload.lockedHitAndRunCount == nil)
    }
  }
}
