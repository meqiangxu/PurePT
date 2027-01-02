import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@testable import PurePT

private actor Issue684MutableMockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private var sessionConfig: SessionConfig
  private var downloadSpeedOverride: Int64?
  private var shouldFail: Bool
  private(set) var getTorrentsCallCount = 0
  private(set) var getSessionCallCount = 0
  private(set) var getSessionStatsCallCount = 0

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    downloadSpeedOverride: Int64? = nil,
    shouldFail: Bool = false
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.downloadSpeedOverride = downloadSpeedOverride
    self.shouldFail = shouldFail
  }

  func setTorrents(_ newTorrents: [Torrent]) {
    torrents = newTorrents
  }

  func setSessionConfig(_ newConfig: SessionConfig) {
    sessionConfig = newConfig
  }

  func setDownloadSpeedOverride(_ speed: Int64?) {
    downloadSpeedOverride = speed
  }

  func setShouldFail(_ fail: Bool) {
    shouldFail = fail
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(
      sessionID: "issue684-\(profile.id.uuidString)",
      rotationCount: 0
    )
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    getSessionCallCount += 1
    if shouldFail { throw URLError(.cannotConnectToHost) }
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}

  func getSessionStats() async throws -> SessionStats {
    getSessionStatsCallCount += 1
    if shouldFail { throw URLError(.cannotConnectToHost) }
    let downSpeed =
      downloadSpeedOverride ?? torrents.reduce(0) { $0 + $1.rateDownload }
    return SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: downSpeed,
      pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
      torrentCount: torrents.count,
      uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
    )
  }

  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    try await getSessionStats()
  }

  func getFleetTorrentSummaries(
    timeout: TimeInterval
  ) async throws -> [FleetTorrentSummary] {
    []
  }

  func getFleetTelemetry(
    timeout: TimeInterval
  ) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: SessionStats(), summaries: [])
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
    getTorrentsCallCount += 1
    if shouldFail { throw URLError(.cannotConnectToHost) }
    guard let ids else { return torrents }
    let idSet = Set(ids)
    return torrents.filter { idSet.contains($0.id) }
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

  func getTorrentFileLists(
    ids: [TorrentID]
  ) async throws -> [TorrentID: [TorrentFile]] {
    [:]
  }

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
  func setFilesWanted(
    torrentID: TorrentID,
    fileIndices: [Int],
    wanted: Bool
  ) async throws {}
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
  func setLocation(
    ids: [TorrentID],
    location: String,
    move: Bool
  ) async throws {}
  func setTorrentBandwidth(
    ids: [TorrentID],
    update: TorrentBandwidthUpdate
  ) async throws {}
  func moveTorrentQueue(
    ids: [TorrentID],
    action: TorrentQueueAction
  ) async throws {}
  func setTorrentTrackers(
    ids: [TorrentID],
    update: TorrentTrackerUpdate
  ) async throws {}
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {}
}

private struct Issue684MockModel: AskPurePTLocalModelProtocol {
  let modelName = "mock-local"
  let availability: AskPurePTLocalModelAvailability = .available

  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    AskPurePTLocalFallbackPlanner.plan(
      question: question,
      previousContext: previousContext,
      scope: scope,
      locale: locale
    )
  }

  func explain(
    input: AskPurePTModelInput,
    locale: String
  ) async throws -> String {
    "Summary: \(input.matchedCount)"
  }
}

private final class Issue684Clock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ start: Date) {
    self.current = start
  }

  func advance(by interval: TimeInterval) {
    lock.withLock { current = current.addingTimeInterval(interval) }
  }

  func now() -> Date {
    lock.withLock { current }
  }
}

@MainActor
@Suite("Issue #684 Ask PurePT turn cache expiry")
struct Issue684AskPurePTTurnCacheExpiryTests {
  private static let hashA = String(repeating: "a", count: 40)

  private func makeProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: "Primary",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      engine: .transmission
    )
  }

  private func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      transmissionID: 1,
      name: name,
      status: status,
      percentDone: status == .seed ? 1.0 : 0.4,
      totalSize: 1_024 * 1_024 * 500,
      leftUntilDone: status == .seed ? 0 : 1_024 * 1_024 * 300,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.1,
      uploadedEver: 100,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://tracker.example.org/announce",
          host: "tracker.example.org",
          lastAnnounceSucceeded: true,
          lastAnnounceResult: ""
        )
      ],
      isPrivate: true
    )
  }

  private func makeHarness(
    scope: String,
    profile: ServerProfile,
    backend: Issue684MutableMockBackend,
    clock: Issue684Clock
  ) throws -> (AppState, UserDefaults, String, AskPurePTStore) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.profiles = [profile]
    state.selectedProfileID = profile.id
    try state.profileStore.saveProfiles([profile])
    let store = AskPurePTStore(
      userDefaults: defaults,
      profileStore: state.profileStore,
      authorizedProfilesProvider: { [weak state] in state?.profiles ?? [] },
      activeProfileIDProvider: { [weak state] in
        state?.selectedProfileID ?? UUID()
      },
      backendFactory: { _ in backend },
      modelProvider: { Issue684MockModel() },
      nowProvider: { clock.now() }
    )
    state.configureAskPurePTForTesting(store)
    return (state, defaults, suiteName, store)
  }

  @Test("Same-scope turns fetch fresh inventory when task state changes")
  func sameScopeTurnsFetchFreshInventory() async throws {
    let profile = makeProfile()
    let activeDownload = makeTorrent(
      hash: Self.hashA,
      name: "Active.Download",
      status: .download
    )
    let backend = Issue684MutableMockBackend(
      profile: profile,
      torrents: [activeDownload]
    )
    let clock = Issue684Clock(Date(timeIntervalSince1970: 1_750_000_000))
    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue684-inventory",
      profile: profile,
      backend: backend,
      clock: clock
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    let firstTurn = try #require(store.turns.last)
    #expect(firstTurn.taskTargets.count == 1)
    #expect(firstTurn.taskTargets[0].displayTitle == "Active.Download")
    #expect(await backend.getTorrentsCallCount == 1)

    // Pause the torrent outside Ask PurePT without changing scope.
    let pausedDownload = makeTorrent(
      hash: Self.hashA,
      name: "Active.Download",
      status: .stopped
    )
    await backend.setTorrents([pausedDownload])
    clock.advance(by: 30)

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    let secondTurn = try #require(store.turns.last)
    #expect(store.turns.count == 2)
    #expect(secondTurn.taskTargets.isEmpty)
    #expect(await backend.getTorrentsCallCount == 2)
  }

  @Test("Same-scope turns refresh PT Safe Mode flags and session stats")
  func sameScopeTurnsRefreshSessionAndStats() async throws {
    let profile = makeProfile()
    let torrent = makeTorrent(
      hash: Self.hashA,
      name: "Live.Item",
      status: .download
    )
    let backend = Issue684MutableMockBackend(
      profile: profile,
      torrents: [torrent],
      sessionConfig: SessionConfig(
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      ),
      downloadSpeedOverride: 100
    )
    let clock = Issue684Clock(Date(timeIntervalSince1970: 1_750_000_000))
    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue684-session-stats",
      profile: profile,
      backend: backend,
      clock: clock
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Show live status and PT Safe Mode")
    await store.waitForActiveQuery()
    let firstTurn = try #require(store.turns.last)
    guard case .liveStatus(let firstStatuses) = firstTurn.localDetail else {
      Issue.record("Expected liveStatus local detail on first turn.")
      return
    }
    let firstStatus = try #require(firstStatuses.first)
    #expect(firstStatus.ptSafetyStatus == .verifiedSafe)
    #expect(firstStatus.downloadSpeedBytesPerSecond == 100)
    #expect(await backend.getSessionCallCount == 1)
    #expect(await backend.getTorrentsCallCount == 1)

    await backend.setSessionConfig(
      SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    )
    await backend.setDownloadSpeedOverride(500)
    clock.advance(by: 30)

    store.submitQuestion("Show live status and PT Safe Mode")
    await store.waitForActiveQuery()
    let secondTurn = try #require(store.turns.last)
    guard case .liveStatus(let secondStatuses) = secondTurn.localDetail else {
      Issue.record("Expected liveStatus local detail on second turn.")
      return
    }
    let secondStatus = try #require(secondStatuses.first)
    #expect(secondStatus.ptSafetyStatus == .unsafe)
    #expect(secondStatus.unsafeProtocols.contains("DHT"))
    #expect(secondStatus.downloadSpeedBytesPerSecond == 500)
    #expect(await backend.getSessionCallCount == 2)
    #expect(await backend.getTorrentsCallCount == 2)
  }

  @Test("Same-scope live status recovers after a failed turn without stale errors")
  func sameScopeTurnRecoversAfterFailure() async throws {
    let profile = makeProfile()
    let torrent = makeTorrent(
      hash: Self.hashA,
      name: "Recovered.Item",
      status: .download
    )
    let backend = Issue684MutableMockBackend(
      profile: profile,
      torrents: [torrent],
      shouldFail: true
    )
    let clock = Issue684Clock(Date(timeIntervalSince1970: 1_750_000_000))
    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue684-recovery",
      profile: profile,
      backend: backend,
      clock: clock
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Show live status and PT Safe Mode")
    await store.waitForActiveQuery()
    let firstTurn = try #require(store.turns.last)
    #expect(firstTurn.serverFailures.count == 1)
    #expect(firstTurn.serverFailures[0].serverID == profile.id)
    #expect(await backend.getSessionCallCount == 1)
    #expect(await backend.getTorrentsCallCount == 0)

    await backend.setShouldFail(false)
    clock.advance(by: 30)

    store.submitQuestion("Show live status and PT Safe Mode")
    await store.waitForActiveQuery()
    let secondTurn = try #require(store.turns.last)
    #expect(secondTurn.serverFailures.isEmpty)
    guard case .liveStatus(let statuses) = secondTurn.localDetail else {
      Issue.record("Expected liveStatus local detail after recovery.")
      return
    }
    let status = try #require(statuses.first)
    #expect(status.availability == .live)
    #expect(status.ptSafetyStatus == .verifiedSafe)
    #expect(status.totalTaskCount == 1)
    #expect(await backend.getSessionCallCount == 2)
    #expect(await backend.getTorrentsCallCount == 1)
  }

  @Test("Same-scope task query recovers after inventory failure without stale error")
  func sameScopeTaskQueryRecoversAfterFailure() async throws {
    let profile = makeProfile()
    let torrent = makeTorrent(
      hash: Self.hashA,
      name: "Recovered.Download",
      status: .download
    )
    let backend = Issue684MutableMockBackend(
      profile: profile,
      torrents: [torrent],
      shouldFail: true
    )
    let clock = Issue684Clock(Date(timeIntervalSince1970: 1_750_000_000))
    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue684-task-recovery",
      profile: profile,
      backend: backend,
      clock: clock
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    let firstTurn = try #require(store.turns.last)
    #expect(firstTurn.serverFailures.count == 1)
    #expect(firstTurn.serverFailures[0].serverID == profile.id)
    #expect(firstTurn.taskTargets.isEmpty)
    #expect(await backend.getTorrentsCallCount == 1)

    await backend.setShouldFail(false)
    clock.advance(by: 30)

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    let secondTurn = try #require(store.turns.last)
    #expect(secondTurn.serverFailures.isEmpty)
    #expect(secondTurn.taskTargets.count == 1)
    #expect(secondTurn.taskTargets[0].displayTitle == "Recovered.Download")
    #expect(await backend.getTorrentsCallCount == 2)
  }
}
