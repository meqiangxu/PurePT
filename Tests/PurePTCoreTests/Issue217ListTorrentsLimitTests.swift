import Foundation
import Testing

@testable import PurePTCore

private final class InvocationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = 0

  func increment() {
    lock.withLock { storage += 1 }
  }

  var value: Int {
    lock.withLock { storage }
  }
}

private final class Issue217CredentialBox: CredentialStoring, @unchecked Sendable {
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

private actor Issue217MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]

  init(profile: ServerProfile, torrents: [Torrent]) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue217-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
  }

  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}
  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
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
    let set = Set(ids)
    return torrents.filter { set.contains($0.id) }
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

@Suite("Issue #217 listTorrents bounded summary construction")
struct Issue217ListTorrentsLimitTests {
  private static func hexHash(for index: Int) -> String {
    let hex = String(index, radix: 16)
    return String(repeating: "0", count: max(0, 40 - hex.count)) + hex
  }

  private static func makePublicSeeds(count: Int, now: Date) -> [Torrent] {
    let added = now.timeIntervalSince1970 - 3_600
    var result: [Torrent] = []
    result.reserveCapacity(count)
    for index in 0..<count {
      result.append(
        Torrent(
          id: TorrentID(hexHash(for: index)),
          name: "Public.Release.\(index)",
          status: .seed,
          percentDone: 1.0,
          totalSize: 1_000_000_000,
          leftUntilDone: 0,
          rateDownload: 0,
          rateUpload: 100,
          uploadRatio: 1.0,
          uploadedEver: 1_000_000_000,
          downloadedEver: 1_000_000_000,
          eta: -1,
          error: 0,
          errorString: "",
          downloadDir: "/downloads",
          addedDate: added,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://public.example.org/announce",
              host: "public.example.org",
              tier: 0,
              lastAnnounceSucceeded: true,
              seederCount: 10,
              hasAnnounced: true
            )
          ],
          labels: ["Movies", "HD"],
          isPrivate: false,
          secondsSeeding: 3_600,
          doneDate: added
        )
      )
    }
    return result
  }

  private func makeService(
    torrents: [Torrent],
    now: Date = Date(timeIntervalSince1970: 1_760_000_000)
  ) throws -> (service: PurePTAutomationService, defaults: UserDefaults, suiteName: String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue217")
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue217CredentialBox())
    let profileID = UUID()
    let profile = ServerProfile(
      id: profileID,
      name: "Seedbox-217",
      host: "seedbox.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "ptadmin",
      password: "secret",
      fleetMonitoringEnabled: false,
      engine: .transmission
    )
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profileID)
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: .defaultPTRule,
        privateTorrentsOnly: true
      )
    )
    let backend = Issue217MockBackend(profile: profile, torrents: torrents)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend },
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 100),
      nowProvider: { now }
    )
    return (service, defaults, suiteName)
  }

  @Test("Unfiltered 10,000-row list builds summaries only for requested limit")
  func unfilteredBuildsOnlyWithinLimit() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = Self.makePublicSeeds(count: 10_000, now: now)
    let env = try makeService(torrents: torrents, now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    for limit in [1, 100, 500] {
      let hnrCounter = InvocationCounter()
      let summaryCounter = InvocationCounter()
      let report = try await env.service.listTorrents(
        filter: TorrentListFilter(limit: limit),
        onEvaluateHitAndRun: { hnrCounter.increment() },
        onBuildSummary: { summaryCounter.increment() }
      )

      #expect(report.totalMatchingCount == 10_000)
      #expect(report.returnedCount == limit)
      #expect(report.truncated)
      #expect(summaryCounter.value == limit)
      #expect(hnrCounter.value == limit)
      #expect(report.torrents.map(\.id) == torrents.prefix(limit).map(\.id.rawValue))
    }
  }

  @Test("H&R filter skips rows failing cheap predicates and does not evaluate twice")
  func hitAndRunFilterShortCircuitsAndReusesEvaluation() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let oldDate = now.timeIntervalSince1970 - (45 * 86_400)
    var torrents: [Torrent] = []
    var expectedProtectedIDs: [String] = []

    for index in 0..<200 {
      let isSeeding = index % 2 == 0
      let isLarge = index >= 100
      let isPrivate = index % 4 == 0
      let id = Self.hexHash(for: index)
      if isSeeding && isLarge && isPrivate {
        expectedProtectedIDs.append(id)
      }
      torrents.append(
        Torrent(
          id: TorrentID(id),
          name: "Row.\(index)",
          status: isSeeding ? .seed : .stopped,
          percentDone: 1.0,
          totalSize: isLarge ? 10_000_000_000 : 100_000,
          leftUntilDone: 0,
          rateDownload: 0,
          rateUpload: isSeeding ? 100 : 0,
          uploadRatio: 0.2,
          uploadedEver: 2_000_000_000,
          downloadedEver: 10_000_000_000,
          eta: -1,
          error: 0,
          errorString: "",
          downloadDir: "/downloads",
          addedDate: oldDate,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://tracker.private.org/announce?passkey=secret",
              host: "tracker.private.org",
              tier: 0,
              lastAnnounceSucceeded: true,
              seederCount: 5,
              hasAnnounced: true
            )
          ],
          labels: ["TV"],
          isPrivate: isPrivate,
          secondsSeeding: 3_600,
          doneDate: oldDate
        )
      )
    }

    let env = try makeService(torrents: torrents, now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    // 50 rows pass status=.seeding && minSizeBytes=5GB (even indices in 100..<200).
    // 25 of those are private & protected (indices divisible by 4 in 100..<200).
    let hnrCounter = InvocationCounter()
    let summaryCounter = InvocationCounter()
    let report = try await env.service.listTorrents(
      filter: TorrentListFilter(
        status: "seeding",
        hitAndRunStatus: "protected",
        minSizeBytes: 5_000_000_000,
        limit: 5
      ),
      onEvaluateHitAndRun: { hnrCounter.increment() },
      onBuildSummary: { summaryCounter.increment() }
    )

    #expect(expectedProtectedIDs.count == 25)
    #expect(report.totalMatchingCount == 25)
    #expect(report.returnedCount == 5)
    #expect(report.truncated)
    #expect(hnrCounter.value == 50)
    #expect(summaryCounter.value == 5)
    #expect(report.torrents.map(\.id) == Array(expectedProtectedIDs.prefix(5)))
  }

  @Test("Zero matches builds no summaries and skips H&R evaluation")
  func zeroMatchesBuildsNoSummaries() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = Self.makePublicSeeds(count: 10_000, now: now)
    let env = try makeService(torrents: torrents, now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let hnrCounter = InvocationCounter()
    let summaryCounter = InvocationCounter()
    let report = try await env.service.listTorrents(
      filter: TorrentListFilter(search: "no-such-torrent-xyz", limit: 50),
      onEvaluateHitAndRun: { hnrCounter.increment() },
      onBuildSummary: { summaryCounter.increment() }
    )

    #expect(report.totalMatchingCount == 0)
    #expect(report.returnedCount == 0)
    #expect(!report.truncated)
    #expect(summaryCounter.value == 0)
    #expect(hnrCounter.value == 0)
  }

  @Test("Late matches preserve exact count, truncation, and input order")
  func lateMatchesPreserveOrderAndCounts() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    var torrents = Self.makePublicSeeds(count: 10_000, now: now)
    let lateIndices = [9_995, 9_996, 9_997, 9_998, 9_999]
    let added = now.timeIntervalSince1970 - 3_600
    for idx in lateIndices {
      torrents[idx] = Torrent(
        id: TorrentID(Self.hexHash(for: idx)),
        name: "Late.Match.\(idx)",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000_000,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 100,
        uploadRatio: 1.0,
        uploadedEver: 1_000_000_000,
        downloadedEver: 1_000_000_000,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: added,
        trackerStats: [
          TrackerStat(
            id: 0,
            announce: "https://public.example.org/announce",
            host: "public.example.org",
            tier: 0,
            lastAnnounceSucceeded: true,
            seederCount: 10,
            hasAnnounced: true
          )
        ],
        labels: ["LateMatch"],
        isPrivate: false,
        secondsSeeding: 3_600,
        doneDate: added
      )
    }

    let env = try makeService(torrents: torrents, now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let hnrCounter = InvocationCounter()
    let summaryCounter = InvocationCounter()
    let report = try await env.service.listTorrents(
      filter: TorrentListFilter(search: "LateMatch", limit: 3),
      onEvaluateHitAndRun: { hnrCounter.increment() },
      onBuildSummary: { summaryCounter.increment() }
    )

    #expect(report.totalMatchingCount == 5)
    #expect(report.returnedCount == 3)
    #expect(report.truncated)
    #expect(summaryCounter.value == 3)
    #expect(hnrCounter.value == 3)
    #expect(report.torrents.map(\.id) == [9_995, 9_996, 9_997].map { Self.hexHash(for: $0) })
  }

  @Test("Match count equal to limit sets truncated to false")
  func matchCountEqualToLimitNotTruncated() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    var torrents = Self.makePublicSeeds(count: 10_000, now: now)
    let added = now.timeIntervalSince1970 - 3_600
    for idx in 0..<100 {
      let target = idx * 100
      torrents[target] = Torrent(
        id: TorrentID(Self.hexHash(for: target)),
        name: "Exact.Boundary.\(target)",
        status: .seed,
        percentDone: 1.0,
        totalSize: 5_000_000_000,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 100,
        uploadRatio: 1.0,
        uploadedEver: 5_000_000_000,
        downloadedEver: 5_000_000_000,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: added,
        trackerStats: [
          TrackerStat(
            id: 0,
            announce: "https://public.example.org/announce",
            host: "public.example.org",
            tier: 0,
            lastAnnounceSucceeded: true,
            seederCount: 10,
            hasAnnounced: true
          )
        ],
        labels: ["Boundary"],
        isPrivate: false,
        secondsSeeding: 3_600,
        doneDate: added
      )
    }

    let env = try makeService(torrents: torrents, now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let summaryCounter = InvocationCounter()
    let report = try await env.service.listTorrents(
      filter: TorrentListFilter(minSizeBytes: 5_000_000_000, limit: 100),
      onBuildSummary: { summaryCounter.increment() }
    )

    #expect(report.totalMatchingCount == 100)
    #expect(report.returnedCount == 100)
    #expect(!report.truncated)
    #expect(summaryCounter.value == 100)
  }

  @Test("Redaction and H&R summary fields remain accurate")
  func redactionAndHNRFieldsRemainAccurate() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let oldDate = now.timeIntervalSince1970 - (45 * 86_400)
    let torrent = Torrent(
      id: TorrentID(Self.hexHash(for: 42)),
      name: "Leak https://tracker.alpha.org/announce?passkey=secretname123",
      status: .seed,
      percentDone: 1.0,
      totalSize: 10_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 256_000,
      uploadRatio: 0.25,
      uploadedEver: 2_500_000_000,
      downloadedEver: 10_000_000_000,
      eta: -1,
      error: 2,
      errorString: "Failed at https://tracker.alpha.org/announce?passkey=secreterr456",
      downloadDir: "/downloads",
      addedDate: oldDate,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://tracker.alpha.org/announce?passkey=secrettrkr789",
          host: "tracker.alpha.org",
          tier: 0,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Tracker error passkey=secrettrkr789",
          seederCount: 5,
          hasAnnounced: true
        )
      ],
      labels: ["TV", "https://tracker.alpha.org/announce?passkey=secretlabel000"],
      isPrivate: true,
      secondsSeeding: 3_600,
      doneDate: oldDate
    )

    let env = try makeService(torrents: [torrent], now: now)
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let report = try await env.service.listTorrents(filter: TorrentListFilter(limit: 10))
    #expect(report.returnedCount == 1)
    let summary = try #require(report.torrents.first)
    #expect(!summary.name.contains("secretname123"))
    #expect(!summary.labels.joined(separator: " ").contains("secretlabel000"))
    #expect(!(summary.errorMessage ?? "").contains("secreterr456"))
    #expect(!(summary.errorMessage ?? "").contains("secrettrkr789"))
    #expect(summary.hitAndRunStatus == "protected")
    #expect(summary.isHitAndRunProtected)
    #expect(!summary.hitAndRunRemainingSummary.isEmpty)
  }
}
