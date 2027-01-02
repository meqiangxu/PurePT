import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels

private final class Issue693CredentialBox: CredentialStoring, @unchecked Sendable {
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

private actor Issue693Gate {
  private var didEnter = false
  private var enterWaiter: CheckedContinuation<Void, Never>?
  private var releaseWaiter: CheckedContinuation<Void, Never>?

  func markEnteredAndWait() async {
    didEnter = true
    enterWaiter?.resume()
    enterWaiter = nil
    await withCheckedContinuation { continuation in
      releaseWaiter = continuation
    }
  }

  func waitUntilEntered() async {
    if didEnter { return }
    await withCheckedContinuation { continuation in
      enterWaiter = continuation
    }
  }

  func release() {
    releaseWaiter?.resume()
    releaseWaiter = nil
  }
}

private actor Issue693MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private let torrents: [Torrent]
  private let sessionConfig: SessionConfig
  private let onRead: (@Sendable () async throws -> Void)?
  private var didInvokeReadHook = false

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    onRead: (@Sendable () async throws -> Void)? = nil
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    self.onRead = onRead
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue693-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}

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

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    []
  }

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
    if let onRead, !didInvokeReadHook {
      didInvokeReadHook = true
      try await onRead()
    }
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

private actor Issue693MockLocalModel: AskPurePTLocalModelProtocol {
  nonisolated let modelName: String
  nonisolated let availability: AskPurePTLocalModelAvailability

  private let planOperation: AskPurePTQueryType
  private let explainHandler: @Sendable (AskPurePTModelInput, String) async throws -> String
  private var explainCallCount = 0

  init(
    modelName: String = "mock-foundation-local",
    availability: AskPurePTLocalModelAvailability = .available,
    planOperation: AskPurePTQueryType = .queryTasks,
    explainHandler:
      @escaping @Sendable (AskPurePTModelInput, String) async throws -> String = { _, _ in
        "Mock local explanation."
      }
  ) {
    self.modelName = modelName
    self.availability = availability
    self.planOperation = planOperation
    self.explainHandler = explainHandler
  }

  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    .execute(
      AskPurePTQueryRequest(
        operation: planOperation.rawValue,
        scope: scope.serverScope
      )
    )
  }

  func explain(
    input: AskPurePTModelInput,
    locale: String
  ) async throws -> String {
    explainCallCount += 1
    return try await explainHandler(input, locale)
  }

  func explainCalls() -> Int { explainCallCount }
}

@Suite("Issue #693 Honor model toggle while Ask PurePT waits for daemon data")
struct Issue693ModelToggleDuringFetchTests {
  private static func makeProfile(name: String, host: String) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: 9091,
      useHTTPS: false,
      username: "admin",
      password: "secret-password",
      engine: .transmission
    )
  }

  private static func makeTorrent(hash: String, name: String) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.5,
      uploadedEver: 3_000_000_000,
      downloadedEver: 2_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_759_000_000,
      trackerStats: [],
      isPrivate: true
    )
  }

  private static func makeSessionSetup(
    scopeName: String,
    profile: ServerProfile,
    torrents: [Torrent],
    model: any AskPurePTLocalModelProtocol,
    onRead: (@Sendable () async throws -> Void)? = nil
  ) throws -> (
    session: AskPurePTLocalSession,
    defaults: UserDefaults,
    suiteName: String
  ) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scopeName)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue693CredentialBox())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let approvedIDs: Set<UUID> = [profile.id]
    let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { backendProfile in
        Issue693MockBackend(
          profile: backendProfile,
          torrents: torrents,
          onRead: onRead
        )
      },
      authorizedServerIDs: approvedIDs,
      nowProvider: { fixedDate }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: service,
      store: store,
      authorization: .fixed(approvedServerIDs: approvedIDs, externalSharingAllowed: false),
      nowProvider: { fixedDate }
    )
    let initialScope = AskPurePTConversationScope(
      serverScope: .server(profile.id),
      authorizedServerIDs: approvedIDs,
      label: profile.name
    )
    let session = AskPurePTLocalSession(
      dispatcher: dispatcher,
      initialScope: initialScope,
      model: model,
      isLocalModelEnabled: true,
      nowProvider: { fixedDate }
    )
    return (session, defaults, suiteName)
  }

  @Test("Disabling model during gated backend fetch skips explain and keeps structured data")
  func disableDuringBackendFetchSkipsExplainAndPreservesData() async throws {
    let profile = Self.makeProfile(name: "NAS-FetchGate", host: "192.0.2.93")
    let task = Self.makeTorrent(
      hash: "9393939393939393939393939393939393939393",
      name: "Sample.Archive"
    )
    let fetchGate = Issue693Gate()
    let model = Issue693MockLocalModel(planOperation: .queryTasks)
    let setup = try Self.makeSessionSetup(
      scopeName: "issue693-disable-during-fetch",
      profile: profile,
      torrents: [task],
      model: model,
      onRead: { await fetchGate.markEnteredAndWait() }
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let session = setup.session
    let askTask = Task { await session.ask("List active tasks", locale: "en") }
    await fetchGate.waitUntilEntered()
    await session.setLocalModelEnabled(false)
    await fetchGate.release()

    let response = await askTask.value
    #expect(response.source == .fallbackStructured(reason: .modelDisabled))
    #expect(response.generatedExplanation == nil)
    #expect(response.matchedCount == 1)
    #expect(response.returnedCount == 1)
    #expect(!response.authoritativeFacts.isEmpty)
    #expect(response.authoritativeResult != nil)
    #expect(response.authoritativeResult?.untrustedNarrative.isEmpty == true)
    #expect(response.authoritativeResult?.destination == .local(modelName: "structured-fallback"))
    #expect(await session.currentResponse() == response)
    #expect(await model.explainCalls() == 0)
  }

  @Test("Disabling model while explain is in flight suppresses explanation and marks disabled")
  func disableDuringExplainSuppressesResult() async throws {
    let profile = Self.makeProfile(name: "NAS-ExplainGate", host: "192.0.2.94")
    let task = Self.makeTorrent(
      hash: "9494949494949494949494949494949494949494",
      name: "Sample.Explain"
    )
    let explainGate = Issue693Gate()
    let model = Issue693MockLocalModel(
      planOperation: .queryTasks,
      explainHandler: { _, _ in
        await explainGate.markEnteredAndWait()
        return "Stale local summary."
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue693-disable-during-explain",
      profile: profile,
      torrents: [task],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let session = setup.session
    let askTask = Task { await session.ask("Summarize tasks", locale: "en") }
    await explainGate.waitUntilEntered()
    await session.setLocalModelEnabled(false)
    await explainGate.release()

    let response = await askTask.value
    #expect(response.source == .fallbackStructured(reason: .modelDisabled))
    #expect(response.generatedExplanation == nil)
    #expect(response.matchedCount == 1)
    #expect(response.returnedCount == 1)
    #expect(!response.authoritativeFacts.isEmpty)
    #expect(response.authoritativeResult != nil)
    #expect(response.authoritativeResult?.untrustedNarrative.isEmpty == true)
    #expect(response.authoritativeResult?.destination == .local(modelName: "structured-fallback"))
    #expect(await session.currentResponse() == response)
    #expect(await model.explainCalls() == 1)
  }
}
