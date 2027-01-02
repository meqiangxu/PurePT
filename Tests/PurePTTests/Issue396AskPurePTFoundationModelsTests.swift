import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels

private final class Issue396CredentialBox: CredentialStoring, @unchecked Sendable {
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

private final class Issue396BackendRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var reads = 0
  private var mutations = 0

  func recordRead() { lock.withLock { reads += 1 } }
  func recordMutation() { lock.withLock { mutations += 1 } }

  var readCount: Int { lock.withLock { reads } }
  var mutationCount: Int { lock.withLock { mutations } }
}

private actor Issue396MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private let sessionConfig: SessionConfig
  private let recorder: Issue396BackendRecorder
  private var onRead: (@Sendable () async throws -> Void)?

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    recorder: Issue396BackendRecorder,
    onRead: (@Sendable () async throws -> Void)? = nil
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.recorder = recorder
    self.onRead = onRead
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue396-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    recorder.recordRead()
    if let onRead { try await onRead() }
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws { recorder.recordMutation() }
  func enforcePTSafeMode() async throws { recorder.recordMutation() }

  func getSessionStats() async throws -> SessionStats {
    recorder.recordRead()
    return SessionStats(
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
    return FreeSpaceResult(path: path, sizeBytes: 1_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    recorder.recordRead()
    if let onRead { try await onRead() }
    guard let ids else { return torrents }
    let set = Set(ids)
    return torrents.filter { set.contains($0.id) }
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    recorder.recordRead()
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

private actor Issue396MockLocalModel: AskPurePTLocalModelProtocol {
  nonisolated let modelName: String
  nonisolated let availability: AskPurePTLocalModelAvailability

  private var planHandler:
    @Sendable (
      String,
      AskPurePTFollowUpContext?,
      AskPurePTConversationScope,
      String
    ) async throws -> AskPurePTLocalToolPlan
  private var explainHandler: @Sendable (AskPurePTModelInput, String) async throws -> String
  private var receivedContexts: [AskPurePTFollowUpContext?] = []
  private var receivedQuestions: [String] = []
  private var explainCallCount = 0

  init(
    modelName: String = "mock-foundation-local",
    availability: AskPurePTLocalModelAvailability = .available,
    planHandler:
      @escaping @Sendable (
        String,
        AskPurePTFollowUpContext?,
        AskPurePTConversationScope,
        String
      ) async throws -> AskPurePTLocalToolPlan,
    explainHandler:
      @escaping @Sendable (AskPurePTModelInput, String) async throws -> String = { _, _ in
        "Mock local explanation."
      }
  ) {
    self.modelName = modelName
    self.availability = availability
    self.planHandler = planHandler
    self.explainHandler = explainHandler
  }

  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    receivedQuestions.append(question)
    receivedContexts.append(previousContext)
    return try await planHandler(question, previousContext, scope, locale)
  }

  func explain(
    input: AskPurePTModelInput,
    locale: String
  ) async throws -> String {
    explainCallCount += 1
    return try await explainHandler(input, locale)
  }

  func callCount() -> Int { receivedQuestions.count }
  func explainCalls() -> Int { explainCallCount }
  func lastContext() -> AskPurePTFollowUpContext? { receivedContexts.last ?? nil }
}

private actor Issue396Gate {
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

private struct Issue396SimulatedError: LocalizedError {
  var errorDescription: String? { "Simulated local model error." }
}

@Suite("Issue #396 Apple Foundation Models local Ask PurePT adapter")
struct Issue396AskPurePTFoundationModelsTests {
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

  private static func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus,
    errorString: String = "",
    error: Int = 0
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: status == .seed ? 1.0 : 0.4,
      totalSize: 2_000_000_000,
      leftUntilDone: status == .seed ? 0 : 1_200_000_000,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 1_000_000_000,
      downloadedEver: 2_000_000_000,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 1_759_000_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce?passkey=pk12345",
          host: "tracker.example.org",
          tier: 0,
          lastAnnounceSucceeded: error == 0,
          lastAnnounceResult: errorString,
          seederCount: 0,
          leecherCount: 0
        )
      ],
      isPrivate: true
    )
  }

  private static func makeSessionSetup(
    scopeName: String,
    profiles: [ServerProfile],
    torrentsByServer: [UUID: [Torrent]],
    model: any AskPurePTLocalModelProtocol,
    hitAndRunPolicy: HitAndRunPolicy? = nil,
    fixedDate: Date = Date(timeIntervalSince1970: 1_760_000_000)
  ) throws -> (
    session: AskPurePTLocalSession,
    recorder: Issue396BackendRecorder,
    defaults: UserDefaults,
    suiteName: String
  ) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scopeName)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue396CredentialBox())
    for profile in profiles {
      try store.upsertProfile(profile, credentialUpdate: .set)
    }
    if let first = profiles.first {
      store.setSelectedProfileID(first.id)
    }
    if let hitAndRunPolicy {
      try store.saveHitAndRunPolicy(hitAndRunPolicy)
    }
    let recorder = Issue396BackendRecorder()
    let approvedIDs = Set(profiles.map(\.id))
    let service = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue396MockBackend(
          profile: profile,
          torrents: torrentsByServer[profile.id] ?? [],
          recorder: recorder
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
    let firstID = profiles.first?.id
    let serverScope: AskPurePTServerScope = firstID.map { .server($0) } ?? .active
    let initialScope = AskPurePTConversationScope(
      serverScope: serverScope,
      authorizedServerIDs: approvedIDs,
      label: profiles.first?.name ?? "None"
    )
    let session = AskPurePTLocalSession(
      dispatcher: dispatcher,
      initialScope: initialScope,
      model: model,
      nowProvider: { fixedDate }
    )
    return (session, recorder, defaults, suiteName)
  }

  @Test("English stalled query and follow-up separate authoritative facts from explanation")
  func englishQuestionAndFollowUp() async throws {
    let serverA = Self.makeProfile(name: "NAS-A", host: "192.0.2.10")
    let stalledError = Self.makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Stalled.With.Error",
      status: .download,
      errorString: "Unregistered torrent",
      error: 2
    )
    let stalledClean = Self.makeTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "Stalled.Clean",
      status: .download
    )
    let model = Issue396MockLocalModel(
      planHandler: { question, previous, scope, _ in
        let lower = question.lowercased()
        if lower.contains("only"), let previous, previous.previousQueryType == .queryTasks {
          let prior = previous.previousRequest.filter ?? AskPurePTTaskFilter()
          let refined = AskPurePTTaskFilter(
            status: prior.status,
            hasError: true,
            limit: prior.limit
          )
          return .execute(
            AskPurePTQueryRequest(
              operation: AskPurePTQueryType.queryTasks.rawValue,
              scope: scope.serverScope,
              filter: refined
            )
          )
        }
        return .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.queryTasks.rawValue,
            scope: scope.serverScope,
            filter: AskPurePTTaskFilter(status: "downloading")
          )
        )
      },
      explainHandler: { input, _ in
        "Generated note: matched \(input.matchedCount) task(s) on local model."
      }
    )

    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-en-followup",
      profiles: [serverA],
      torrentsByServer: [serverA.id: [stalledError, stalledClean]],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let first = await L10n.withLanguageMode(.english) {
      await setup.session.ask("Which tasks are stalled?", locale: "en")
    }
    #expect(first.source == .localModel(modelName: "mock-foundation-local"))
    #expect(first.isExternalProviderUsed == false)
    #expect(first.generatedExplanation?.contains("Generated note:") == true)
    #expect(first.observedAt != nil)
    #expect(first.authoritativeFacts.contains { $0.key == "observed_at" })
    #expect(first.authoritativeFacts.contains { $0.key == "availability" })
    #expect(first.matchedCount == 2)
    #expect(setup.recorder.mutationCount == 0)

    let second = await L10n.withLanguageMode(.english) {
      await setup.session.ask("Only the ones with tracker errors", locale: "en")
    }
    let receivedPrior = await model.lastContext()
    #expect(receivedPrior?.previousRequest.filter?.status == "downloading")
    #expect(second.matchedCount == 1)
    #expect(second.returnedCount == 1)
    #expect(second.isExternalProviderUsed == false)
    #expect(setup.recorder.mutationCount == 0)
  }

  @Test("Simplified Chinese query and follow-up work via fallback planner")
  func simplifiedChineseFallbackAndFollowUp() async throws {
    let serverA = Self.makeProfile(name: "NAS-CN", host: "192.0.2.20")
    let stalledError = Self.makeTorrent(
      hash: "cccccccccccccccccccccccccccccccccccccccc",
      name: "CN.Stalled.Error",
      status: .download,
      errorString: "Tracker timeout",
      error: 2
    )
    let stalledClean = Self.makeTorrent(
      hash: "dddddddddddddddddddddddddddddddddddddddd",
      name: "CN.Stalled.Clean",
      status: .download
    )
    let unavailable = AskPurePTUnavailableLocalModel(reason: .appleIntelligenceNotEnabled)
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-zh-fallback",
      profiles: [serverA],
      torrentsByServer: [serverA.id: [stalledError, stalledClean]],
      model: unavailable
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let first = await L10n.withLanguageMode(.simplifiedChinese) {
      await setup.session.ask("哪些任务卡住了？", locale: "zh-Hans")
    }
    #expect(
      first.source
        == .fallbackStructured(reason: .modelUnavailable(.appleIntelligenceNotEnabled))
    )
    #expect(first.generatedExplanation == nil)
    #expect(first.isExternalProviderUsed == false)
    #expect(!first.fallbackFilters.isEmpty)
    #expect(first.authoritativeFacts.contains { $0.label == "观测时间" })
    #expect(first.matchedCount == 2)

    let followUp = await L10n.withLanguageMode(.simplifiedChinese) {
      await setup.session.ask("只看 tracker 报错的", locale: "zh-Hans")
    }
    #expect(followUp.matchedCount == 1)
    #expect(followUp.isExternalProviderUsed == false)
    #expect(setup.recorder.mutationCount == 0)
  }

  @Test("Unsupported mutating requests are rejected without backend mutations")
  func unsupportedMutatingRequest() async throws {
    let serverA = Self.makeProfile(name: "NAS-RO", host: "192.0.2.30")
    let model = Issue396MockLocalModel(
      planHandler: { _, _, _, _ in
        .unsupported(reason: "PurePT Ask is strictly read-only.")
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-unsupported",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let response = await setup.session.ask("Delete all stalled torrents", locale: "en")
    #expect(response.source == .fallbackStructured(reason: .unsupportedRequest))
    #expect(response.unsupportedReason?.isEmpty == false)
    #expect(response.isExternalProviderUsed == false)
    #expect(setup.recorder.mutationCount == 0)
    #expect(setup.recorder.readCount == 0)

    let zhPlan = AskPurePTLocalFallbackPlanner.plan(
      question: "删除所有任务",
      previousContext: nil,
      scope: AskPurePTConversationScope(
        serverScope: .server(serverA.id),
        authorizedServerIDs: [serverA.id],
        label: "NAS-RO"
      ),
      locale: "zh-Hans"
    )
    if case .unsupported(let reason) = zhPlan {
      #expect(reason.contains("只读"))
    } else {
      Issue.record("Expected unsupported plan for Chinese delete request.")
    }
  }

  @Test("Ambiguous filter requests clarification without running a query")
  func ambiguousFilterClarification() async throws {
    let serverA = Self.makeProfile(name: "NAS-C", host: "192.0.2.35")
    let model = Issue396MockLocalModel(
      planHandler: { _, _, _, _ in
        .clarify(
          prompt: "Which filter should I apply?",
          options: ["Stalled tasks", "Tracker errors"]
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-clarify",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let response = await setup.session.ask("Show me the weird ones", locale: "en")
    #expect(response.clarificationPrompt == "Which filter should I apply?")
    #expect(response.clarificationOptions.count == 2)
    #expect(response.isExternalProviderUsed == false)
    #expect(setup.recorder.readCount == 0)
  }

  @Test("Server switch and endSession discard prior results and follow-up state")
  func serverSwitchAndEndSessionDiscardState() async throws {
    let serverA = Self.makeProfile(name: "NAS-A", host: "192.0.2.40")
    let serverB = Self.makeProfile(name: "NAS-B", host: "192.0.2.41")
    let taskA = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Task.On.A",
      status: .download,
      errorString: "Err A",
      error: 2
    )
    let model = Issue396MockLocalModel(
      planHandler: { _, _, scope, _ in
        .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.queryTasks.rawValue,
            scope: scope.serverScope,
            filter: AskPurePTTaskFilter(status: "downloading")
          )
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-scope-switch",
      profiles: [serverA, serverB],
      torrentsByServer: [serverA.id: [taskA], serverB.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let onA = await setup.session.ask("Which tasks are stalled?", locale: "en")
    #expect(onA.matchedCount == 1)
    #expect(await setup.session.currentFollowUpContext() != nil)

    let scopeB = AskPurePTConversationScope(
      serverScope: .server(serverB.id),
      authorizedServerIDs: [serverA.id, serverB.id],
      label: "NAS-B"
    )
    await setup.session.changeScope(scopeB)
    #expect(await setup.session.currentResponse() == nil)
    #expect(await setup.session.currentFollowUpContext() == nil)

    let onB = await setup.session.ask("Only the ones with tracker errors", locale: "en")
    #expect(await model.lastContext() == nil)
    #expect(onB.scope == scopeB)
    #expect(onB.matchedCount == 0)

    await setup.session.endSession()
    #expect(await setup.session.currentResponse() == nil)
    #expect(await setup.session.currentFollowUpContext() == nil)
  }

  @Test("Cancellation discards stale in-flight response")
  func cancellationDiscardsStaleResult() async throws {
    let serverA = Self.makeProfile(name: "NAS-Cancel", host: "192.0.2.50")
    let gate = Issue396Gate()
    let model = Issue396MockLocalModel(
      planHandler: { _, _, scope, _ in
        await gate.markEnteredAndWait()
        try Task.checkCancellation()
        return .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.liveStatus.rawValue,
            scope: scope.serverScope
          )
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-cancel",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let session = setup.session
    let task = Task {
      await session.ask("Live status?", locale: "en")
    }
    await gate.waitUntilEntered()
    task.cancel()
    await gate.release()
    let response = await task.value

    #expect(response.source == .fallbackStructured(reason: .cancelled))
    #expect(response.isExternalProviderUsed == false)
    #expect(await setup.session.currentResponse() == nil)
    #expect(await setup.session.currentFollowUpContext() == nil)
  }

  @Test("Model failure and disabled state fall back to structured results without external calls")
  func modelFailureAndDisabledFallback() async throws {
    let serverA = Self.makeProfile(name: "NAS-FB", host: "192.0.2.60")
    let taskA = Self.makeTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "Fallback.Task",
      status: .download
    )
    let failingModel = Issue396MockLocalModel(
      planHandler: { _, _, _, _ in
        throw Issue396SimulatedError()
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-fail-fallback",
      profiles: [serverA],
      torrentsByServer: [serverA.id: [taskA]],
      model: failingModel
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let failedResponse = await setup.session.ask("Which tasks are stalled?", locale: "en")
    #expect(failedResponse.source == .fallbackStructured(reason: .modelFailed))
    #expect(failedResponse.matchedCount == 1)
    #expect(failedResponse.generatedExplanation == nil)
    #expect(failedResponse.isExternalProviderUsed == false)

    await setup.session.setLocalModelEnabled(false)
    let disabledResponse = await setup.session.ask("Which tasks are stalled?", locale: "en")
    #expect(disabledResponse.source == .fallbackStructured(reason: .modelDisabled))
    #expect(disabledResponse.matchedCount == 1)
    #expect(disabledResponse.isExternalProviderUsed == false)
    #expect(await failingModel.callCount() == 1)

    let manualFilter = try #require(disabledResponse.fallbackFilters.first)
    let filtered = await setup.session.applyFallbackFilter(manualFilter, locale: "en")
    #expect(filtered.source == .fallbackStructured(reason: .manualFilter))
    #expect(filtered.matchedCount == 1)
    #expect(filtered.isExternalProviderUsed == false)
  }

  @Test("Missing explanation preserves authoritative facts on explain failure")
  func explainFailureKeepsAuthoritativeFacts() async throws {
    let serverA = Self.makeProfile(name: "NAS-EXP", host: "192.0.2.70")
    let model = Issue396MockLocalModel(
      planHandler: { _, _, scope, _ in
        .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.liveStatus.rawValue,
            scope: scope.serverScope
          )
        )
      },
      explainHandler: { _, _ in
        throw Issue396SimulatedError()
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-explain-fail",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let response = await setup.session.ask("Show live status", locale: "en")
    #expect(response.source == .fallbackStructured(reason: .modelFailed))
    #expect(response.generatedExplanation == nil)
    #expect(response.availability != nil)
    #expect(response.coverage != nil)
    #expect(response.authoritativeFacts.contains { $0.key == "coverage" })
    #expect(response.isExternalProviderUsed == false)
    #expect(await model.explainCalls() == 1)
  }

  @Test("Sources/PurePTCore contains zero FoundationModels imports")
  func purePTCoreHasZeroFoundationModelsImports() throws {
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

    var scanned = 0
    while let fileURL = enumerator.nextObject() as? URL {
      guard fileURL.pathExtension == "swift" else { continue }
      scanned += 1
      let text = try String(contentsOf: fileURL, encoding: .utf8)
      #expect(
        !text.contains("FoundationModels"),
        "Unexpected FoundationModels reference in \(fileURL.path)"
      )
    }
    #expect(scanned >= 20)
  }

  @Test("applyFallbackFilter enforces current scope and ignores stale cross-scope filter")
  func applyFallbackFilterEnforcesCurrentScope() async throws {
    let serverA = Self.makeProfile(name: "NAS-A", host: "192.0.2.80")
    let serverB = Self.makeProfile(name: "NAS-B", host: "192.0.2.81")
    let taskOnA = Self.makeTorrent(
      hash: "3333333333333333333333333333333333333333",
      name: "Task.A",
      status: .download
    )
    let model = AskPurePTUnavailableLocalModel(reason: .frameworkUnavailable)
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-stale-filter",
      profiles: [serverA, serverB],
      torrentsByServer: [serverA.id: [taskOnA], serverB.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let staleFilterFromA = try #require(
      AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
        scope: .server(serverA.id),
        locale: "en"
      ).first
    )
    let scopeB = AskPurePTConversationScope(
      serverScope: .server(serverB.id),
      authorizedServerIDs: [serverB.id],
      label: "NAS-B"
    )
    await setup.session.changeScope(scopeB)

    let response = await setup.session.applyFallbackFilter(staleFilterFromA, locale: "en")
    #expect(response.scope == scopeB)
    #expect(response.matchedCount == 0)
    let ctx = await setup.session.currentFollowUpContext()
    #expect(ctx?.previousRequest.scope == .server(serverB.id))
  }

  @Test("Conversation scope authorizedServerIDs narrows allAuthorized queries")
  func conversationScopeNarrowsAllAuthorized() async throws {
    let serverA = Self.makeProfile(name: "NAS-OnlyA", host: "192.0.2.82")
    let serverB = Self.makeProfile(name: "NAS-HiddenB", host: "192.0.2.83")
    let taskA = Self.makeTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "OnlyA.Task",
      status: .download
    )
    let taskB = Self.makeTorrent(
      hash: "5555555555555555555555555555555555555555",
      name: "HiddenB.Task",
      status: .download
    )
    let model = Issue396MockLocalModel(
      planHandler: { _, _, _, _ in
        .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.queryTasks.rawValue,
            scope: .allAuthorized
          )
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-narrow-scope",
      profiles: [serverA, serverB],
      torrentsByServer: [serverA.id: [taskA], serverB.id: [taskB]],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    await setup.session.changeScope(
      AskPurePTConversationScope(
        serverScope: .allAuthorized,
        authorizedServerIDs: [serverA.id],
        label: "NAS-OnlyA"
      )
    )
    let response = await setup.session.ask("Show all tasks", locale: "en")
    #expect(response.matchedCount == 1)
    #expect(response.returnedCount == 1)
  }

  @Test("In-flight changeScope discards stale response and skips saving follow-up")
  func inFlightChangeScopeDiscardsStaleResponse() async throws {
    let serverA = Self.makeProfile(name: "NAS-StaleA", host: "192.0.2.84")
    let serverB = Self.makeProfile(name: "NAS-FreshB", host: "192.0.2.85")
    let gate = Issue396Gate()
    let model = Issue396MockLocalModel(
      planHandler: { _, _, scope, _ in
        await gate.markEnteredAndWait()
        return .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.liveStatus.rawValue,
            scope: scope.serverScope
          )
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-inflight-scope",
      profiles: [serverA, serverB],
      torrentsByServer: [serverA.id: [], serverB.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let session = setup.session
    let task = Task { await session.ask("Live status?", locale: "en") }
    await gate.waitUntilEntered()
    let scopeB = AskPurePTConversationScope(
      serverScope: .server(serverB.id),
      authorizedServerIDs: [serverB.id],
      label: "NAS-FreshB"
    )
    await session.changeScope(scopeB)
    await gate.release()
    let response = await task.value

    #expect(response.source == .fallbackStructured(reason: .cancelled))
    #expect(await session.currentResponse() == nil)
    #expect(await session.currentFollowUpContext() == nil)
    #expect(await session.activeScope() == scopeB)
  }

  @Test("Disabling local model mid-flight skips explain call")
  func disableMidFlightSkipsExplain() async throws {
    let serverA = Self.makeProfile(name: "NAS-Disable", host: "192.0.2.86")
    let gate = Issue396Gate()
    let model = Issue396MockLocalModel(
      planHandler: { _, _, scope, _ in
        await gate.markEnteredAndWait()
        return .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.liveStatus.rawValue,
            scope: scope.serverScope
          )
        )
      }
    )
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-disable-inflight",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let session = setup.session
    let task = Task { await session.ask("Live status?", locale: "en") }
    await gate.waitUntilEntered()
    await session.setLocalModelEnabled(false)
    await gate.release()
    let response = await task.value

    #expect(response.source == .fallbackStructured(reason: .modelDisabled))
    #expect(response.generatedExplanation == nil)
    #expect(await model.explainCalls() == 0)
  }

  @Test("Fallback planner routes diagnostic presets and clarifies orphan follow-ups")
  func fallbackPlannerDiagnosticsAndOrphanFollowUp() {
    let scope = AskPurePTConversationScope(
      serverScope: .active,
      authorizedServerIDs: [UUID()],
      label: "NAS"
    )
    let zhDiag = AskPurePTLocalFallbackPlanner.plan(
      question: "错误诊断分组",
      previousContext: nil,
      scope: scope,
      locale: "zh-Hans"
    )
    if case .execute(let request) = zhDiag {
      #expect(request.operation == AskPurePTQueryType.groupedDiagnostics.rawValue)
    } else {
      Issue.record("Expected grouped_diagnostics for Chinese diagnostic preset title.")
    }

    let enDiag = AskPurePTLocalFallbackPlanner.plan(
      question: "Show error diagnostics",
      previousContext: nil,
      scope: scope,
      locale: "en"
    )
    if case .execute(let request) = enDiag {
      #expect(request.operation == AskPurePTQueryType.groupedDiagnostics.rawValue)
    } else {
      Issue.record("Expected grouped_diagnostics for English error diagnostics query.")
    }

    let orphanEn = AskPurePTLocalFallbackPlanner.plan(
      question: "Only the ones with tracker errors",
      previousContext: nil,
      scope: scope,
      locale: "en"
    )
    if case .clarify(let prompt, let options) = orphanEn {
      #expect(!prompt.isEmpty)
      #expect(!options.isEmpty)
    } else {
      Issue.record("Expected clarification when follow-up has no prior queryTasks context.")
    }

    let orphanZh = AskPurePTLocalFallbackPlanner.plan(
      question: "只看 tracker 报错的",
      previousContext: nil,
      scope: scope,
      locale: "zh-Hans"
    )
    if case .clarify(let prompt, let options) = orphanZh {
      #expect(!prompt.isEmpty)
      #expect(!options.isEmpty)
    } else {
      Issue.record("Expected clarification for Chinese orphan follow-up.")
    }
  }

  @Test("Missing H&R rules leave protected count unfabricated in authoritative facts")
  func missingHitAndRunRulesDoNotFabricateCounts() async throws {
    let serverA = Self.makeProfile(name: "NAS-MissingHNR", host: "192.0.2.87")
    let model = AskPurePTUnavailableLocalModel(reason: .modelNotReady)
    let setup = try Self.makeSessionSetup(
      scopeName: "issue396-missing-hnr",
      profiles: [serverA],
      torrentsByServer: [serverA.id: []],
      model: model,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )
    defer { TestUserDefaults.cleanup(defaults: setup.defaults, suiteName: setup.suiteName) }

    let response = await setup.session.ask("Live status?", locale: "en")
    #expect(response.coverage == .incomplete || response.coverage == .empty)
    #expect(!response.authoritativeFacts.contains { $0.key == "protected_hnr_count" })
    #expect(response.isExternalProviderUsed == false)
  }

  @Test("Adapter factory and plan decoder validate statuses and isolate scopes")
  func adapterFactoryAndPlanValidation() throws {
    let defaultAdapter = AppleFoundationModelsAdapterFactory.makeDefault()
    #expect(!defaultAdapter.modelName.isEmpty)
    _ = AppleFoundationModelsAdapterFactory.currentAvailability()

    #if canImport(FoundationModels)
      if #available(macOS 26.0, iOS 26.0, *) {
        let serverA = UUID()
        let serverB = UUID()
        let scopeA = AskPurePTConversationScope(
          serverScope: .server(serverA),
          authorizedServerIDs: [serverA],
          label: "Server-A"
        )
        let scopeB = AskPurePTConversationScope(
          serverScope: .server(serverB),
          authorizedServerIDs: [serverB],
          label: "Server-B"
        )

        let stoppedJSON = #"{"action":"execute","operation":"query_tasks","status":"stopped"}"#
        if case .execute(let req) = AppleFoundationModelsAdapter.decodeAndValidatePlan(
          rawText: stoppedJSON,
          scope: scopeA,
          locale: "en"
        ) {
          #expect(req.filter?.status == "paused")
        } else {
          Issue.record("Expected stopped alias to normalize to paused.")
        }

        let unknownJSON = #"{"action":"execute","operation":"query_tasks","status":"slow"}"#
        if case .clarify(let prompt, _) = AppleFoundationModelsAdapter.decodeAndValidatePlan(
          rawText: unknownJSON,
          scope: scopeA,
          locale: "en"
        ) {
          #expect(prompt.contains("slow"))
        } else {
          Issue.record("Expected unrecognized status to clarify instead of broadening.")
        }

        let unknownHNRJSON =
          #"{"action":"execute","operation":"query_tasks","hitAndRunStatus":"maybe"}"#
        if case .clarify(let prompt, _) = AppleFoundationModelsAdapter.decodeAndValidatePlan(
          rawText: unknownHNRJSON,
          scope: scopeA,
          locale: "en"
        ) {
          #expect(prompt.contains("maybe"))
        } else {
          Issue.record("Expected unrecognized hitAndRunStatus to clarify.")
        }

        let deleteJSON = #"{"action":"execute","operation":"delete_torrents"}"#
        if case .unsupported = AppleFoundationModelsAdapter.decodeAndValidatePlan(
          rawText: deleteJSON,
          scope: scopeA,
          locale: "en"
        ) {
          // Expected.
        } else {
          Issue.record("Expected unsupported for mutating operation.")
        }

        let priorA = AskPurePTFollowUpContext(
          scope: scopeA,
          previousRequest: AskPurePTQueryRequest(
            operation: AskPurePTQueryType.queryTasks.rawValue,
            scope: .server(serverA),
            filter: AskPurePTTaskFilter(
              tracker: "secret.tracker.example",
              status: "downloading",
              hasError: true,
              hitAndRunStatus: "protected",
              minSizeBytes: 100,
              maxSizeBytes: 900,
              limit: 25
            )
          ),
          previousQueryType: .queryTasks,
          previousObservedAt: Date(timeIntervalSince1970: 1_760_000_000),
          previousQuestion: "Initial"
        )
        let crossScopePrompt = AppleFoundationModelsAdapter.buildPlannerPrompt(
          question: "Only errors",
          previousContext: priorA,
          scope: scopeB,
          locale: "en"
        )
        #expect(!crossScopePrompt.contains("Previous operation:"))

        let sameScopePrompt = AppleFoundationModelsAdapter.buildPlannerPrompt(
          question: "Only errors",
          previousContext: priorA,
          scope: scopeA,
          locale: "en"
        )
        #expect(sameScopePrompt.contains("Previous hitAndRunStatus filter: protected"))
        #expect(sameScopePrompt.contains("Previous minSizeBytes filter: 100"))
        #expect(sameScopePrompt.contains("Previous maxSizeBytes filter: 900"))
        #expect(sameScopePrompt.contains("Previous limit: 25"))
        #expect(!sameScopePrompt.contains("secret.tracker.example"))
      }
    #endif
  }
}
