import Foundation
import Testing

@testable import PurePTCore

private final class Issue394CredentialBox: CredentialStoring, @unchecked Sendable {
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

private final class Issue394ClockBox: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  func tick() -> Date {
    lock.withLock {
      let result = current
      return result
    }
  }

  func nowAdvancingAfterCalls(_ callIndex: Int, by seconds: TimeInterval) -> Date {
    lock.withLock {
      calls += 1
      let value = current
      if calls >= callIndex {
        current = current.addingTimeInterval(seconds)
      }
      return value
    }
  }

  private var calls = 0

  func now() -> Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock { current = current.addingTimeInterval(seconds) }
  }
}

private final class Issue394CallRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var reads = 0
  private var mutations = 0

  func recordRead() {
    lock.withLock { reads += 1 }
  }

  func recordMutation() {
    lock.withLock { mutations += 1 }
  }

  var readCount: Int {
    lock.withLock { reads }
  }

  var mutationCount: Int {
    lock.withLock { mutations }
  }
}

private actor Issue394MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private var sessionConfig: SessionConfig
  private var shouldFailOffline: Bool
  private var onRead: (@Sendable () async throws -> Void)?
  private let recorder: Issue394CallRecorder

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    shouldFailOffline: Bool = false,
    onRead: (@Sendable () async throws -> Void)? = nil,
    recorder: Issue394CallRecorder
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.shouldFailOffline = shouldFailOffline
    self.onRead = onRead
    self.recorder = recorder
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue394-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    recorder.recordRead()
    if let onRead { try await onRead() }
    if shouldFailOffline { throw URLError(.cannotConnectToHost) }
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws { recorder.recordMutation() }
  func enforcePTSafeMode() async throws { recorder.recordMutation() }

  func getSessionStats() async throws -> SessionStats {
    recorder.recordRead()
    if shouldFailOffline { throw URLError(.cannotConnectToHost) }
    return SessionStats(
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

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    recorder.recordRead()
    return []
  }

  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    recorder.recordRead()
    return FleetPollTelemetry(stats: SessionStats(), summaries: [])
  }

  func portTest() async throws -> Bool {
    recorder.recordRead()
    return true
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    recorder.recordRead()
    return FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    recorder.recordRead()
    if shouldFailOffline { throw URLError(.cannotConnectToHost) }
    guard let ids else { return torrents }
    let set = Set(ids)
    return torrents.filter { set.contains($0.id) }
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    recorder.recordRead()
    if shouldFailOffline { throw URLError(.cannotConnectToHost) }
    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    recorder.recordRead()
    if shouldFailOffline { throw URLError(.cannotConnectToHost) }
    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    recorder.recordRead()
    return [:]
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.recordMutation()
    throw CancellationError()
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.recordMutation()
    throw CancellationError()
  }

  func startTorrents(ids: [TorrentID]?) async throws { recorder.recordMutation() }
  func stopTorrents(ids: [TorrentID]?) async throws { recorder.recordMutation() }
  func verifyTorrents(ids: [TorrentID]) async throws { recorder.recordMutation() }
  func reannounceTorrents(ids: [TorrentID]) async throws { recorder.recordMutation() }
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    recorder.recordMutation()
  }
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    recorder.recordMutation()
  }
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    recorder.recordMutation()
  }
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    recorder.recordMutation()
  }
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    recorder.recordMutation()
  }
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    recorder.recordMutation()
  }
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    recorder.recordMutation()
  }
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    recorder.recordMutation()
  }
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    recorder.recordMutation()
  }
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    recorder.recordMutation()
  }
}

@Suite("Issue #394 Ask PurePT shared read-only queries")
struct Issue394AskPurePTQueryServiceTests {
  private static let sharedHash = "0123456789abcdef0123456789abcdef01234567"

  private static func makeStore(
    scope: String,
    profiles: [ServerProfile],
    selectedID: UUID?,
    policy: HitAndRunPolicy? = nil
  ) throws -> (PurePTStore, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue394CredentialBox())
    for var profile in profiles {
      profile.password = "pw"
      try store.upsertProfile(profile, credentialUpdate: .set)
    }
    if let selectedID {
      store.setSelectedProfileID(selectedID)
    }
    if let policy {
      try store.saveHitAndRunPolicy(policy)
    }
    return (store, defaults, suiteName)
  }

  private static func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    totalSize: Int64 = 10 * 1_073_741_824,
    rateUpload: Int64 = 0,
    secondsSeeding: Int64 = 3_600,
    uploadRatio: Double = 2.0,
    activityAgeDays: Double = 45,
    error: Int = 0,
    errorString: String = "",
    trackerHost: String = "tracker.example.com",
    seederCount: Int = 20,
    now: Date = Date()
  ) -> Torrent {
    let announce = "https://\(trackerHost)/passkey=secretpasskey123456/announce"
    return Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: status.isSeedingGroup ? 1.0 : 0.5,
      totalSize: totalSize,
      leftUntilDone: status.isSeedingGroup ? 0 : totalSize / 2,
      rateDownload: 0,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: totalSize,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: now.timeIntervalSince1970 - 86_400 * 60,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: announce,
          host: trackerHost,
          tier: 0,
          lastAnnounceSucceeded: error == 0,
          lastAnnounceResult: errorString,
          seederCount: seederCount,
          hasAnnounced: true
        )
      ],
      labels: ["linux"],
      isPrivate: true,
      secondsSeeding: secondsSeeding,
      doneDate: now.timeIntervalSince1970 - 86_400 * activityAgeDays,
      activityDate: now.timeIntervalSince1970 - 86_400 * activityAgeDays
    )
  }

  private static func activeHNRPolicy(hours: Double = 72) -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: hours,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      trackerOverrides: []
    )
  }

  @Test("Validation rejects invalid limits, scopes, and filters before backend calls")
  func testValidationRejectsBeforeFetch() async throws {
    let profile = ServerProfile(
      id: UUID(),
      name: "Primary",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let otherID = UUID()
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-validation",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(profile: $0, torrents: [], recorder: recorder)
      },
      authorizedServerIDs: [profile.id]
    )

    #expect(throws: AskPurePTQueryError.invalidLimit(0)) {
      _ = try service.listAuthorizedServers(limit: 0)
    }
    await #expect(throws: AskPurePTQueryError.invalidLimit(501)) {
      _ = try await service.getLiveStatus(limit: 501)
    }
    await #expect(throws: AskPurePTQueryError.unauthorizedServer(otherID)) {
      _ = try await service.queryTasks(scope: .server(otherID))
    }
    await #expect(throws: AskPurePTQueryError.self) {
      _ = try await service.queryTasks(scope: .servers([]))
    }
    await #expect(throws: AskPurePTQueryError.self) {
      _ = try await service.queryTasks(
        filter: AskPurePTTaskFilter(minSizeBytes: 500, maxSizeBytes: 100)
      )
    }
    await #expect(throws: AskPurePTQueryError.self) {
      _ = try await service.queryTasks(filter: AskPurePTTaskFilter(status: "bogus"))
    }
    await #expect(throws: AskPurePTQueryError.self) {
      _ = try await service.queryTasks(filter: AskPurePTTaskFilter(hitAndRunStatus: "bogus"))
    }
    #expect(recorder.readCount == 0)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Colliding task IDs across Transmission and qBittorrent stay distinct and bounded")
  func testCollidingTaskIDsAndTruncation() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let txProfile = ServerProfile(
      id: UUID(),
      name: "TX Box",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB Box",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-collision",
      profiles: [txProfile, qbProfile],
      selectedID: txProfile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let txTorrent = Self.makeTorrent(hash: Self.sharedHash, name: "Shared TX", now: now)
    let qbTorrent = Self.makeTorrent(hash: Self.sharedHash, name: "Shared qB", now: now)
    let extraHash = "fedcba9876543210fedcba9876543210fedcba98"
    let qbExtra = Self.makeTorrent(hash: extraHash, name: "Extra qB", now: now)

    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        let list = profile.id == txProfile.id ? [txTorrent] : [qbTorrent, qbExtra]
        return Issue394MockBackend(profile: profile, torrents: list, recorder: recorder)
      },
      nowProvider: { now }
    )

    let allResult = try await service.queryTasks(
      scope: .allAuthorized,
      filter: AskPurePTTaskFilter(limit: 10)
    )
    #expect(allResult.availability == .live)
    #expect(allResult.coverage == .complete)
    #expect(allResult.matchedCount == 3)
    #expect(allResult.returnedCount == 3)
    #expect(allResult.truncated == false)
    let colliding = allResult.payload.filter { $0.torrentID == Self.sharedHash }
    #expect(colliding.count == 2)
    #expect(colliding[0].compositeTaskKey != colliding[1].compositeTaskKey)
    #expect(colliding[0].navigationRef.token != colliding[1].navigationRef.token)

    let truncatedResult = try await service.queryTasks(
      scope: .allAuthorized,
      filter: AskPurePTTaskFilter(limit: 2)
    )
    #expect(truncatedResult.matchedCount == 3)
    #expect(truncatedResult.returnedCount == 2)
    #expect(truncatedResult.truncated == true)
    #expect(truncatedResult.coverage == .partial)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Empty server, missing H&R rules, and unknown PT safety never infer safety")
  func testEmptyServerAndMissingRulesFailClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "Empty Box",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let disabledPolicy = HitAndRunPolicy(isEnabled: false)
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-empty-missing-rules",
      profiles: [profile],
      selectedID: profile.id,
      policy: disabledPolicy
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(profile: $0, torrents: [], recorder: recorder)
      },
      nowProvider: { now }
    )

    let diagResult = try await service.getGroupedDiagnostics(scope: .active)
    #expect(diagResult.availability == .empty)
    #expect(diagResult.coverage == .empty)
    #expect(diagResult.matchedCount == 0)

    let tasksResult = try await service.queryTasks(scope: .active)
    #expect(tasksResult.availability == .unknown)
    #expect(tasksResult.coverage == .incomplete)

    let reclaimResult = try await service.getReclaimCandidates(scope: .active)
    #expect(reclaimResult.availability == .unknown)
    #expect(reclaimResult.coverage == .incomplete)
    #expect(reclaimResult.payload.hitAndRunRuleStatus == .unknown)
    #expect(reclaimResult.payload.candidates.isEmpty)
    #expect(reclaimResult.payload.totalReclaimableBytes == nil)

    let statusResult = try await service.getLiveStatus(scope: .active)
    #expect(statusResult.availability == .unknown)
    #expect(statusResult.coverage == .incomplete)
    #expect(statusResult.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(statusResult.payload.first?.protectedHitAndRunCount == nil)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Offline server is reported accurately for single and multi-server queries")
  func testOfflineServerHandling() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let online = ServerProfile(
      id: UUID(),
      name: "Online TX",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let offline = ServerProfile(
      id: UUID(),
      name: "Offline qB",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-offline",
      profiles: [online, offline],
      selectedID: online.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let sample = Self.makeTorrent(
      hash: Self.sharedHash,
      name: "Healthy Seed",
      now: now
    )
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue394MockBackend(
          profile: profile,
          torrents: profile.id == online.id ? [sample] : [],
          shouldFailOffline: profile.id == offline.id,
          recorder: recorder
        )
      },
      nowProvider: { now }
    )

    let singleOffline = try await service.getLiveStatus(scope: .server(offline.id))
    #expect(singleOffline.availability == .offline)
    #expect(singleOffline.coverage == .unavailable)
    #expect(singleOffline.serverFailures.count == 1)

    let partial = try await service.getLiveStatus(scope: .allAuthorized)
    #expect(partial.availability == .live)
    #expect(partial.coverage == .partial)
    #expect(partial.payload.count == 1)
    #expect(partial.serverFailures.count == 1)
    #expect(partial.serverFailures.first?.serverID == offline.id)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Grouped diagnostics redact passkeys and reclaim excludes H&R protected tasks")
  func testGroupedDiagnosticsAndReclaimCandidates() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "Main TX",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-diag-reclaim",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy(hours: 72)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let protectedTorrent = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Protected Seed",
      secondsSeeding: 3_600,
      uploadRatio: 0.2,
      activityAgeDays: 45,
      error: 2,
      errorString: "Unregistered torrent passkey=supersecret123456",
      now: now
    )
    let erroredExtra = Self.makeTorrent(
      hash: "3333333333333333333333333333333333333333",
      name: "Errored Extra",
      totalSize: 1_000_000,
      secondsSeeding: 100 * 3_600,
      uploadRatio: 2.0,
      activityAgeDays: 60,
      error: 2,
      errorString: "Unregistered torrent passkey=supersecret123456",
      now: now
    )
    let eligibleTorrent = Self.makeTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "Eligible Seed",
      secondsSeeding: 100 * 3_600,
      uploadRatio: 3.0,
      activityAgeDays: 60,
      error: 0,
      errorString: "",
      now: now
    )
    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(
          profile: $0,
          torrents: [protectedTorrent, erroredExtra, eligibleTorrent],
          recorder: recorder
        )
      },
      nowProvider: { now }
    )

    let diag = try await service.getGroupedDiagnostics(scope: .active, locale: "en")
    #expect(diag.availability == .live)
    let firstGroup = try #require(diag.payload.first)
    #expect(diag.payload.count == 1)
    #expect(firstGroup.affectedTaskCount == 2)
    for sample in firstGroup.sampleTasks {
      #expect(!sample.redactedErrorMessage.contains("supersecret123456"))
    }

    let reclaim = try await service.getReclaimCandidates(scope: .active)
    #expect(reclaim.availability == .live)
    #expect(reclaim.coverage == .complete)
    #expect(reclaim.payload.hitAndRunRuleStatus == .configured)
    let firstCandidate = try #require(reclaim.payload.candidates.first)
    #expect(reclaim.payload.candidates.count == 1)
    #expect(firstCandidate.torrentID == eligibleTorrent.id.rawValue)
    #expect(reclaim.payload.lockedHitAndRunCount == 1)
    #expect(recorder.mutationCount == 0)
  }

  @Test("PurePTCore contains zero StoreKit or FoundationModels imports")
  func testAskPurePTCoreHasNoForbiddenModelOrStoreKitImports() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let coreDir = repoRoot.appendingPathComponent("Sources/PurePTCore", isDirectory: true)
    let enumerator = try #require(
      FileManager.default.enumerator(
        at: coreDir,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    )
    let forbidden = ["import StoreKit", "import FoundationModels"]
    while let url = enumerator.nextObject() as? URL {
      guard url.pathExtension == "swift" else { continue }
      let text = try String(contentsOf: url, encoding: .utf8)
      for line in text.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for item in forbidden {
          #expect(!trimmed.hasPrefix(item), "Unexpected \(item) in \(url.path)")
        }
      }
    }
  }

  @Test("Missing seedingTime telemetry fails closed for duration-constrained H&R rules")
  func testMissingSeedingTimeTelemetryFailsClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "Old qB",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-missing-seeding-time",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy(hours: 72)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var missingTime = Self.makeTorrent(
      hash: Self.sharedHash,
      name: "No Seeding Time",
      secondsSeeding: 0,
      uploadRatio: 0.2,
      now: now
    )
    missingTime.telemetry.seedingTime = false
    let frozenMissingTime = missingTime

    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(profile: $0, torrents: [frozenMissingTime], recorder: recorder)
      },
      nowProvider: { now }
    )

    let status = try await service.getLiveStatus(scope: .active)
    #expect(status.availability == .unknown)
    #expect(status.coverage == .incomplete)
    #expect(status.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(status.payload.first?.protectedHitAndRunCount == nil)

    let tasks = try await service.queryTasks(scope: .active)
    #expect(tasks.coverage == .incomplete)
    #expect(tasks.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(tasks.payload.first?.isHitAndRunProtected == nil)

    let reclaim = try await service.getReclaimCandidates(scope: .active)
    #expect(reclaim.availability == .unknown)
    #expect(reclaim.coverage == .incomplete)
    #expect(reclaim.payload.candidates.isEmpty)
    #expect(recorder.mutationCount == 0)
  }

  @Test("PT Safe status and unsafeProtocols stay consistent for unsafe and unavailable flags")
  func testPTSafeStatusConsistency() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "Safety TX",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-pt-safety",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let unsafeSession = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    let recorder = Issue394CallRecorder()
    let unsafeService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(
          profile: $0,
          torrents: [],
          sessionConfig: unsafeSession,
          recorder: recorder
        )
      },
      nowProvider: { now }
    )
    let unsafeResult = try await unsafeService.getLiveStatus(scope: .active)
    let unsafeRow = try #require(unsafeResult.payload.first)
    #expect(unsafeRow.ptSafetyStatus == .unsafe)
    #expect(unsafeRow.unsafeProtocols == ["DHT"])
    #expect(unsafeRow.dhtState == .enabled)

    let unknownSession = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    let unknownJSON = """
      {"dht-enabled":false,"pex-enabled":false}
      """
    let decodedUnknown = try JSONDecoder().decode(
      SessionConfig.self,
      from: Data(unknownJSON.utf8)
    )
    let unknownService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(
          profile: $0,
          torrents: [],
          sessionConfig: decodedUnknown,
          recorder: recorder
        )
      },
      nowProvider: { now }
    )
    _ = unknownSession
    let unknownResult = try await unknownService.getLiveStatus(scope: .active)
    let unknownRow = try #require(unknownResult.payload.first)
    #expect(unknownRow.ptSafetyStatus == .unavailable)
    #expect(unknownRow.lpdState == .unknown)
    #expect(unknownRow.unsafeProtocols.isEmpty)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Corrupt H&R policy JSON reports incomplete instead of offline")
  func testCorruptPolicyReportsIncomplete() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: "Corrupt Policy qB",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-corrupt-policy",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(Data("{not-json".utf8), forKey: AppPersistenceKeys.hitAndRunPolicy)
    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue394MockBackend(profile: $0, torrents: [], recorder: recorder)
      },
      nowProvider: { now }
    )

    let status = try await service.getLiveStatus(scope: .active)
    #expect(status.availability == .unknown)
    #expect(status.coverage == .incomplete)
    #expect(status.serverFailures.isEmpty)
    #expect(status.payload.first?.hitAndRunRuleStatus == .unknown)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Multi-server reclaim sorts globally by size before truncating")
  func testMultiServerReclaimGlobalSorting() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-reclaim-sort",
      profiles: [serverA, serverB],
      selectedID: serverA.id,
      policy: Self.activeHNRPolicy(hours: 24)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let smallA = Self.makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Small A",
      totalSize: 10 * 1_073_741_824,
      secondsSeeding: 100 * 3_600,
      uploadRatio: 2.0,
      activityAgeDays: 45,
      now: now
    )
    let hugeB = Self.makeTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "Huge B",
      totalSize: 100 * 1_073_741_824,
      secondsSeeding: 100 * 3_600,
      uploadRatio: 2.0,
      activityAgeDays: 45,
      now: now
    )
    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        let list = profile.id == serverA.id ? [smallA] : [hugeB]
        return Issue394MockBackend(profile: profile, torrents: list, recorder: recorder)
      },
      nowProvider: { now }
    )

    let reclaim = try await service.getReclaimCandidates(
      scope: .allAuthorized,
      sortBy: .size,
      ascending: false,
      limit: 1
    )
    #expect(reclaim.matchedCount == 2)
    #expect(reclaim.returnedCount == 1)
    #expect(reclaim.truncated == true)
    let top = try #require(reclaim.payload.candidates.first)
    #expect(top.serverID == serverB.id)
    #expect(top.torrentID == hugeB.id.rawValue)
    #expect(recorder.mutationCount == 0)
  }

  @Test("listAuthorizedServers isActive, missing explicit IDs, and stale observations")
  func testActiveFlagMissingIDsAndStaleObservations() async throws {
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let clock = Issue394ClockBox(start)
    let serverA = ServerProfile(
      id: UUID(),
      name: "Active A",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Inactive B",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let missingID = UUID()
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-active-missing-stale",
      profiles: [serverA, serverB],
      selectedID: serverA.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue394MockBackend(
          profile: profile,
          torrents: [],
          onRead: { clock.advance(by: 45) },
          recorder: recorder
        )
      },
      staleThreshold: 30,
      nowProvider: { clock.now() }
    )

    let singleB = try service.listAuthorizedServers(scope: .server(serverB.id))
    let summaryB = try #require(singleB.payload.first)
    #expect(summaryB.isActive == false)

    let withMissing = try service.listAuthorizedServers(scope: .servers([serverA.id, missingID]))
    #expect(withMissing.coverage == .partial)
    #expect(withMissing.serverFailures.count == 1)
    #expect(withMissing.serverFailures.first?.serverID == missingID)

    let staleClock = Issue394ClockBox(start)
    let advanceHook: @Sendable () async throws -> Void = {
      staleClock.advance(by: 45)
    }
    let staleService = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue394MockBackend(
          profile: profile,
          torrents: [],
          shouldFailOffline: profile.id == serverB.id,
          onRead: profile.id == serverB.id ? advanceHook : nil,
          recorder: recorder
        )
      },
      staleThreshold: 30,
      nowProvider: { staleClock.now() }
    )

    let staleMulti = try await staleService.getLiveStatus(scope: .allAuthorized)
    #expect(staleMulti.availability == .stale)
    #expect(staleMulti.coverage == .stale)
    #expect(staleMulti.serverFailures.count == 1)
    #expect(staleMulti.observedAt == start)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Parent task cancellation propagates out of multi-server query loops")
  func testCancellationPropagates() async throws {
    let serverA = ServerProfile(
      id: UUID(),
      name: "First",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Second",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeStore(
      scope: "issue394-cancel",
      profiles: [serverA, serverB],
      selectedID: serverA.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue394CallRecorder()
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue394MockBackend(
          profile: profile,
          torrents: [],
          onRead: { throw CancellationError() },
          recorder: recorder
        )
      }
    )

    await #expect(throws: CancellationError.self) {
      _ = try await service.getLiveStatus(scope: .allAuthorized)
    }
    #expect(recorder.readCount == 1)
    #expect(recorder.mutationCount == 0)
  }
}
