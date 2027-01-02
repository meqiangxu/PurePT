import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@testable import PurePT

private actor Issue397MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private let sessionConfig: SessionConfig
  private let shouldFail: Bool
  private let onRead: (@Sendable () async throws -> Void)?
  private(set) var mutationCount = 0
  private(set) var getTorrentsCallCount = 0

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    shouldFail: Bool = false,
    onRead: (@Sendable () async throws -> Void)? = nil
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.shouldFail = shouldFail
    self.onRead = onRead
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue397-\(profile.id.uuidString)", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    if let onRead { try await onRead() }
    if shouldFail { throw URLError(.cannotConnectToHost) }
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws { mutationCount += 1 }
  func enforcePTSafeMode() async throws { mutationCount += 1 }

  func getSessionStats() async throws -> SessionStats {
    if shouldFail { throw URLError(.cannotConnectToHost) }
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

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }

  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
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
    if let onRead { try await onRead() }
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

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutationCount += 1
    throw CancellationError()
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutationCount += 1
    throw CancellationError()
  }

  func startTorrents(ids: [TorrentID]?) async throws { mutationCount += 1 }
  func stopTorrents(ids: [TorrentID]?) async throws { mutationCount += 1 }
  func verifyTorrents(ids: [TorrentID]) async throws { mutationCount += 1 }
  func reannounceTorrents(ids: [TorrentID]) async throws { mutationCount += 1 }
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws { mutationCount += 1 }
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    mutationCount += 1
  }
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    mutationCount += 1
  }
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    mutationCount += 1
  }
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws { mutationCount += 1 }
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    mutationCount += 1
  }
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    mutationCount += 1
  }
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    mutationCount += 1
  }
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    mutationCount += 1
  }
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    mutationCount += 1
  }
}

private struct Issue397MockModel: AskPurePTLocalModelProtocol {
  let modelName: String
  let availability: AskPurePTLocalModelAvailability

  init(
    modelName: String = "mock-local",
    availability: AskPurePTLocalModelAvailability = .available
  ) {
    self.modelName = modelName
    self.availability = availability
  }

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

  func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
    "Model summary for \(input.matchedCount) items."
  }
}

@MainActor
@Suite("Issue #397 Ask PurePT Mac")
struct Issue397AskPurePTMacTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)
  private static let hashC = String(repeating: "c", count: 40)

  private func makeProfile(
    name: String,
    engine: EngineKind,
    port: Int
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: "127.0.0.1",
      port: port,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      useHTTPS: false,
      username: "",
      engine: engine
    )
  }

  private func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus,
    error: Int = 0,
    errorString: String = "",
    announce: String = "https://tracker.example.org/announce?passkey=SECRET12345"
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
      uploadRatio: status == .seed ? 1.2 : 0.1,
      uploadedEver: 100,
      downloadedEver: 1_000,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: announce,
          host: "tracker.example.org",
          lastAnnounceSucceeded: error == 0,
          lastAnnounceResult: errorString
        )
      ],
      isPrivate: true
    )
  }

  private func makeHarness(
    scope: String,
    profiles: [ServerProfile],
    backends: [UUID: Issue397MockBackend],
    model: any AskPurePTLocalModelProtocol = Issue397MockModel(),
    now: Date = Date(timeIntervalSince1970: 1_750_000_000)
  ) throws -> (AppState, UserDefaults, String, AskPurePTStore) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.profiles = profiles
    if let first = profiles.first {
      state.selectedProfileID = first.id
    }
    try state.profileStore.saveProfiles(profiles)
    let store = AskPurePTStore(
      userDefaults: defaults,
      profileStore: state.profileStore,
      authorizedProfilesProvider: { [weak state] in state?.profiles ?? [] },
      activeProfileIDProvider: { [weak state] in state?.selectedProfileID ?? UUID() },
      backendFactory: { profile in
        backends[profile.id]
          ?? Issue397MockBackend(profile: profile, torrents: [], shouldFail: true)
      },
      modelProvider: { model },
      nowProvider: { now }
    )
    state.configureAskPurePTForTesting(store)
    return (state, defaults, suiteName, store)
  }

  @Test("Both daemon engines and duplicate names remain distinct across servers")
  func dualEnginesDuplicateNamesDistinctRefs() async throws {
    let txProfile = makeProfile(name: "TX Box", engine: .transmission, port: 9091)
    let qbProfile = makeProfile(name: "QB Box", engine: .qbittorrent, port: 8080)
    let txTorrent = makeTorrent(hash: Self.hashA, name: "Duplicate.Release", status: .download)
    let qbTorrent = makeTorrent(hash: Self.hashB, name: "Duplicate.Release", status: .download)

    let txBackend = Issue397MockBackend(profile: txProfile, torrents: [txTorrent])
    let qbBackend = Issue397MockBackend(profile: qbProfile, torrents: [qbTorrent])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-dual-engine",
      profiles: [txProfile, qbProfile],
      backends: [txProfile.id: txBackend, qbProfile.id: qbBackend]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.setScopeChoice(.allAuthorized)
    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    #expect(turn.taskTargets.count == 2)
    let refs = Set(turn.taskTargets.map(\.opaqueRef))
    #expect(refs.count == 2)
    let serverIDs = Set(turn.taskTargets.map(\.serverID))
    #expect(serverIDs == Set([txProfile.id, qbProfile.id]))
    #expect(await txBackend.mutationCount == 0)
    #expect(await qbBackend.mutationCount == 0)
  }

  @Test("Follow-up refines previous query and scope change resets conversation")
  func followUpAndScopeReset() async throws {
    let txProfile = makeProfile(name: "Primary", engine: .transmission, port: 9091)
    let qbProfile = makeProfile(name: "Secondary", engine: .qbittorrent, port: 8080)
    let healthyDownload = makeTorrent(
      hash: Self.hashA,
      name: "Healthy.DL",
      status: .download
    )
    let errorDownload = makeTorrent(
      hash: Self.hashB,
      name: "Error.DL",
      status: .download,
      error: 2,
      errorString: "Tracker unregistered torrent passkey=SECRET12345"
    )

    let txBackend = Issue397MockBackend(
      profile: txProfile,
      torrents: [healthyDownload, errorDownload]
    )
    let qbBackend = Issue397MockBackend(profile: qbProfile, torrents: [])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-followup",
      profiles: [txProfile, qbProfile],
      backends: [txProfile.id: txBackend, qbProfile.id: qbBackend]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    #expect(store.turns.count == 1)
    #expect(store.turns[0].taskTargets.count == 2)

    store.submitQuestion("only the ones with tracker errors")
    await store.waitForActiveQuery()
    #expect(store.turns.count == 2)
    #expect(store.turns[1].taskTargets.count == 1)
    #expect(store.turns[1].taskTargets[0].displayTitle == "Error.DL")
    #expect(!store.turns[1].taskTargets[0].subtitle.contains("SECRET12345"))

    store.setScopeChoice(.allAuthorized)
    #expect(store.turns.isEmpty)
    #expect(store.statusNotice != nil)
  }

  @Test("Unavailable and disabled models fall back to ordinary structured filters")
  func unavailableAndDisabledModelFallback() async throws {
    let profile = makeProfile(name: "Local TX", engine: .transmission, port: 9091)
    let torrent = makeTorrent(
      hash: Self.hashA,
      name: "Stalled.Movie",
      status: .download,
      error: 2,
      errorString: "Connection timed out"
    )
    let backend = Issue397MockBackend(profile: profile, torrents: [torrent])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-fallback",
      profiles: [profile],
      backends: [profile.id: backend],
      model: Issue397MockModel(
        availability: .unavailable(.appleIntelligenceNotEnabled)
      )
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    #expect(!store.modelAvailability.isAvailable)
    let filter = try #require(store.fallbackFilters().first(where: { $0.id == "tracker_errors" }))
    store.applyFallbackFilter(filter)
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    #expect(turn.response.generatedExplanation == nil)
    #expect(turn.taskTargets.count == 1)
    #expect(turn.observedAt != nil)

    store.isLocalModelEnabled = false
    store.submitQuestion("Show tasks with tracker errors")
    await store.waitForActiveQuery()
    let second = try #require(store.turns.last)
    if case .fallbackStructured(reason: .modelDisabled) = second.response.source {
      #expect(true)
    } else {
      Issue.record("Expected modelDisabled fallback reason.")
    }
  }

  @Test("Offline server marks partial coverage and records failure details")
  func offlineServerPartialCoverage() async throws {
    let online = makeProfile(name: "Online", engine: .transmission, port: 9091)
    let offline = makeProfile(name: "Offline", engine: .qbittorrent, port: 8080)
    let t1 = makeTorrent(hash: Self.hashA, name: "Live.Item", status: .download)
    let onlineBackend = Issue397MockBackend(profile: online, torrents: [t1])
    let offlineBackend = Issue397MockBackend(profile: offline, torrents: [], shouldFail: true)

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-offline",
      profiles: [online, offline],
      backends: [
        online.id: onlineBackend,
        offline.id: offlineBackend,
      ]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.setScopeChoice(.allAuthorized)
    store.submitQuestion("Show live status and PT Safe Mode")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    #expect(turn.isPartialOrLimited)
    #expect(turn.serverFailures.count == 1)
    #expect(turn.serverFailures[0].serverID == offline.id)
    #expect(turn.observedAt != nil)
    #expect(await offlineBackend.getTorrentsCallCount <= 1)
    #expect(await onlineBackend.getTorrentsCallCount == 1)
  }

  @Test("Missing task link never selects a different row")
  func missingTaskDoesNotSelectDifferentRow() async throws {
    let profile = makeProfile(name: "Server", engine: .transmission, port: 9091)
    let t1 = makeTorrent(hash: Self.hashA, name: "Existing", status: .download)
    let t2 = makeTorrent(hash: Self.hashB, name: "Disappeared", status: .download)
    let backend = Issue397MockBackend(profile: profile, torrents: [t1, t2])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-missing",
      profiles: [profile],
      backends: [profile.id: backend]
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    state.torrents = [t1, t2]
    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    let goneTarget = try #require(
      turn.taskTargets.first(where: { $0.displayTitle == "Disappeared" }))

    // Remove the task locally before clicking the link.
    state.torrents = [t1]
    state.selectedTorrentIDs = [t1.id]
    state.lastInspectedTorrentID = t1.id

    let opened = await state.openAskPurePTLink(goneTarget)
    #expect(!opened)
    #expect(state.selectedTorrentIDs == [t1.id])
    #expect(state.lastInspectedTorrentID == t1.id)
    #expect(store.statusNotice != nil)
  }

  @Test("Filtered table maps exact IDs and Back restores previous view")
  func filteredTableAndBackNavigation() async throws {
    let profile = makeProfile(name: "Server", engine: .transmission, port: 9091)
    let t1 = makeTorrent(hash: Self.hashA, name: "Match.One", status: .download)
    let t2 = makeTorrent(hash: Self.hashB, name: "Other.Seed", status: .seed)
    let t3 = makeTorrent(hash: Self.hashC, name: "Match.Two", status: .download)
    let backend = Issue397MockBackend(profile: profile, torrents: [t1, t2, t3])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-backnav",
      profiles: [profile],
      backends: [profile.id: backend]
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    state.torrents = [t1, t2, t3]
    state.torrentViewMode = .cards
    state.sidebarFilter = .status(.seeding)
    state.searchQuery = "Other"

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    let applied = await state.openAskPurePTFilteredTable(for: turn)
    #expect(applied)
    #expect(state.torrentViewMode == .compactTable)
    #expect(Set(state.filteredTorrents.map(\.id)) == Set([t1.id, t3.id]))
    #expect(state.askPurePTFilterState != nil)

    state.restorePreviousViewFromAskPurePT()
    #expect(state.askPurePTFilterState == nil)
    #expect(state.torrentViewMode == .cards)
    #expect(state.sidebarFilter == .status(.seeding))
    #expect(state.searchQuery == "Other")
  }

  @Test("Cancel stops in-flight query and Clear empties turns")
  func cancelAndClearBehavior() async throws {
    let profile = makeProfile(name: "Slow", engine: .transmission, port: 9091)
    let backend = Issue397MockBackend(
      profile: profile,
      torrents: [],
      onRead: {
        try await Task.sleep(for: .milliseconds(250))
      }
    )
    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-cancel",
      profiles: [profile],
      backends: [profile.id: backend]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Show live status and PT Safe Mode")
    #expect(store.isQueryInFlight)
    store.cancelActiveQuery()
    #expect(!store.isQueryInFlight)
    #expect(store.turns.isEmpty)
    #expect(store.statusNotice != nil)

    store.clearConversation()
    #expect(store.turns.isEmpty)
    #expect(store.draftQuestion.isEmpty)
  }

  @Test("Supported Mac localizations return translated suggestions and valid catalog entries")
  func supportedLocalizations() throws {
    let url = try #require(L10n.catalogURL(), "Localizable.xcstrings must be discoverable")
    let raw = try Data(contentsOf: url)
    let json = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
    let topKeys = Set(json.keys)
    #expect(topKeys == Set(["sourceLanguage", "strings", "version"]))
    let strings = try #require(json["strings"] as? [String: Any])
    #expect(strings["Ask PurePT"] != nil)
    #expect(strings["H&R rules unverified or unavailable for this server."] != nil)
    #expect(strings["Showing current server only; excluded: %@"] != nil)

    L10n.withLanguageMode(.english) {
      #expect(AskPurePTSuggestedQuestion.defaults(locale: "en").count == 5)
      #expect(L10n.string("Ask PurePT") == "Ask PurePT")
    }
    L10n.withLanguageMode(.spanish) {
      #expect(AskPurePTSuggestedQuestion.defaults(locale: "es").count == 5)
      #expect(L10n.string("Ask PurePT") == "Preguntar a PurePT")
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(AskPurePTSuggestedQuestion.defaults(locale: "zh-Hans").count == 5)
      #expect(L10n.string("Ask PurePT") == "询问 PurePT")
    }
  }

  @Test("Single RPC observation per turn and no revokeAll race on rapid scope change")
  func singleObservationAndRapidScopeChange() async throws {
    let txProfile = makeProfile(name: "TX", engine: .transmission, port: 9091)
    let qbProfile = makeProfile(name: "QB", engine: .qbittorrent, port: 8080)
    let t1 = makeTorrent(hash: Self.hashA, name: "Item.A", status: .download)
    let txBackend = Issue397MockBackend(profile: txProfile, torrents: [t1])
    let qbBackend = Issue397MockBackend(profile: qbProfile, torrents: [t1])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-single-obs",
      profiles: [txProfile, qbProfile],
      backends: [txProfile.id: txBackend, qbProfile.id: qbBackend]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    #expect(await txBackend.getTorrentsCallCount == 1)

    // Rapid scope switch immediately followed by a new query must keep the new turn's refs valid.
    store.setScopeChoice(.allAuthorized)
    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()
    let turn = try #require(store.turns.last)
    #expect(turn.taskTargets.count == 2)
    let resolved = try await store.resolveTaskReference(turn.taskTargets[0].opaqueRef)
    #expect(resolved.torrentID != nil)
  }

  @Test("Cross-server link and Back restore wait for post-sync resolution")
  func crossServerDeferredNavigationAndRestore() async throws {
    let serverA = makeProfile(name: "Server A", engine: .transmission, port: 9091)
    let serverB = makeProfile(name: "Server B", engine: .qbittorrent, port: 8080)
    let tA = makeTorrent(hash: Self.hashA, name: "Task.A", status: .seed)
    let tB = makeTorrent(hash: Self.hashB, name: "Task.B", status: .download)
    let backendA = Issue397MockBackend(profile: serverA, torrents: [tA])
    let backendB = Issue397MockBackend(profile: serverB, torrents: [tB])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-cross-server",
      profiles: [serverA, serverB],
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    state.torrents = [tA]
    state.selectedTorrentIDs = [tA.id]
    state.lastInspectedTorrentID = tA.id
    state.sidebarFilter = .status(.seeding)
    store.setScopeChoice(.server(serverB.id))
    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    let targetB = try #require(turn.taskTargets.first)
    let started = await state.openAskPurePTLink(targetB)
    #expect(started)
    #expect(state.selectedProfileID == serverB.id)
    #expect(state.pendingAskPurePTNavigation != nil)

    // Simulate Server B completing sync with tB present.
    state.torrents = [tB]
    state.hasCompletedFullTorrentSync = true
    state.consumePendingAskPurePTNavigationIfReady()
    #expect(state.pendingAskPurePTNavigation == nil)
    #expect(state.selectedTorrentIDs == [tB.id])
    #expect(state.isInspectorPresented)

    // Navigate back to Server A and simulate Server A completing sync.
    state.restorePreviousViewFromAskPurePT()
    #expect(state.selectedProfileID == serverA.id)
    #expect(state.pendingAskPurePTNavigation != nil)
    state.torrents = [tA]
    state.hasCompletedFullTorrentSync = true
    state.consumePendingAskPurePTNavigationIfReady()
    #expect(state.selectedTorrentIDs == [tA.id])
    #expect(state.sidebarFilter == .status(.seeding))
  }

  @Test("Review sheet transitions queue via PendingMainWindowSheet")
  func reviewSheetTransitionsQueued() throws {
    let profile = makeProfile(name: "Local", engine: .transmission, port: 9091)
    let backend = Issue397MockBackend(profile: profile, torrents: [])
    let (state, defaults, suite, _) = try makeHarness(
      scope: "issue397-sheet-queue",
      profiles: [profile],
      backends: [profile.id: backend]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    state.openAskPurePTSheet()
    state.openTrackerFailureGroupsFromAskPurePT()
    #expect(!state.isAskPurePTSheetPresented)
    #expect(state.pendingMainWindowSheet == .trackerFailureGroups)
    state.handleModalSheetDismissed()
    #expect(state.isTrackerFailureGroupsSheetPresented)
    state.dismissTrackerFailureGroupsSheet()

    state.openAskPurePTSheet()
    state.openHitAndRunForecastFromAskPurePT()
    #expect(!state.isAskPurePTSheetPresented)
    #expect(state.pendingMainWindowSheet == .hitAndRunForecast)
    state.handleModalSheetDismissed()
    #expect(state.isHitAndRunForecastPresented)
  }

  @Test("Multi-server filtered table shows exclusion notice for other servers")
  func multiServerFilteredTableExclusionNotice() async throws {
    let serverA = makeProfile(name: "Server A", engine: .transmission, port: 9091)
    let serverB = makeProfile(name: "Server B", engine: .qbittorrent, port: 8080)
    let tA = makeTorrent(hash: Self.hashA, name: "Task.A", status: .download)
    let tB = makeTorrent(hash: Self.hashB, name: "Task.B", status: .download)
    let backendA = Issue397MockBackend(profile: serverA, torrents: [tA])
    let backendB = Issue397MockBackend(profile: serverB, torrents: [tB])

    let (state, defaults, suite, store) = try makeHarness(
      scope: "issue397-multi-filter",
      profiles: [serverA, serverB],
      backends: [serverA.id: backendA, serverB.id: backendB]
    )
    defer {
      withExtendedLifetime(state) {}
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suite)
    }

    state.torrents = [tA]
    store.setScopeChoice(.allAuthorized)
    store.submitQuestion("Which downloads are stalled on this server?")
    await store.waitForActiveQuery()

    let turn = try #require(store.turns.last)
    let applied = await state.openAskPurePTFilteredTable(for: turn)
    #expect(applied)
    #expect(Set(state.filteredTorrents.map(\.id)) == Set([tA.id]))
    #expect(state.actionNotice?.message.contains("Server B") == true)
  }
}
