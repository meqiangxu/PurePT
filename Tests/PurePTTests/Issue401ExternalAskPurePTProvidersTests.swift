import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels

// MARK: - Test Doubles

private final class Issue401Recorder: @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [AskPurePTExternalHTTPRequest] = []
  private var backendReads = 0
  private var backendMutations = 0

  func record(_ request: AskPurePTExternalHTTPRequest) {
    lock.withLock { requests.append(request) }
  }

  func recordRead() { lock.withLock { backendReads += 1 } }
  func recordMutation() { lock.withLock { backendMutations += 1 } }

  var recordedRequests: [AskPurePTExternalHTTPRequest] {
    lock.withLock { requests }
  }

  var readCount: Int { lock.withLock { backendReads } }
  var mutationCount: Int { lock.withLock { backendMutations } }
}

private final class Issue401MockHTTPTransport: AskPurePTExternalHTTPTransport, @unchecked Sendable {
  private let recorder: Issue401Recorder
  private let handler:
    @Sendable (AskPurePTExternalHTTPRequest) async throws -> AskPurePTExternalHTTPResponse

  init(
    recorder: Issue401Recorder,
    handler:
      @escaping @Sendable (AskPurePTExternalHTTPRequest) async throws ->
      AskPurePTExternalHTTPResponse
  ) {
    self.recorder = recorder
    self.handler = handler
  }

  func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse {
    recorder.record(request)
    return try await handler(request)
  }
}

private actor Issue401MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private let torrents: [Torrent]
  private let sessionConfig: SessionConfig
  private let recorder: Issue401Recorder

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    recorder: Issue401Recorder
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.torrents = torrents
    self.sessionConfig = sessionConfig
    self.recorder = recorder
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue401-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    recorder.recordRead()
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

private struct Issue401FailingLocalModel: AskPurePTLocalModelProtocol {
  let modelName = "failing-local-mock"
  let availability: AskPurePTLocalModelAvailability = .available

  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    throw AskPurePTGuardError.localModelFailedNoFallback(reason: "Simulated local failure.")
  }

  func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
    throw AskPurePTGuardError.localModelFailedNoFallback(reason: "Simulated local failure.")
  }
}

// MARK: - Fixture Helper

private struct Issue401Fixture {
  static let secretTaskName = "SecretLinuxISO-2026-1080p-PRIVATE"
  static let secretInfoHash = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
  static let secretTrackerHost = "tracker.secret-pt.example"
  static let secretPasskey = "pk998877665544332211"
  static let secretRPCPassword = "rpc-synth-password-401"
  static let secretAPIKey = "sk-synth-openai-401-never-leak"
  static let secretOllamaKey = "ollama-synth-key-401-never-leak"
  static let secretServerHost = "nas.private-lan.example"
  static let secretServerName = "HomeSeedboxPrivate"

  let defaults: UserDefaults
  let suiteName: String
  let profile: ServerProfile
  let recorder: Issue401Recorder
  let store: PurePTStore
  let dispatcher: AskPurePTGuardedDispatcher
  let scope: AskPurePTConversationScope
  let credentialBox: InMemoryCredentialStore
  let credentialStore: AskPurePTExternalProviderCredentialStore
  let configStore: AskPurePTExternalProviderConfigStore
  let fixedDate: Date

  init(externalSharingAllowed: Bool = true) throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue401")
    self.defaults = defaults
    self.suiteName = suite
    self.fixedDate = Date(timeIntervalSince1970: 1_750_000_000)

    let profileID = UUID()
    let profile = ServerProfile(
      id: profileID,
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      useHTTPS: true,
      username: "admin",
      password: Self.secretRPCPassword,
      engine: .transmission
    )
    self.profile = profile

    let rpcCreds = InMemoryCredentialStore(
      initialPasswords: [profileID: Self.secretRPCPassword]
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: rpcCreds)
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profileID)
    self.store = store

    let recorder = Issue401Recorder()
    self.recorder = recorder

    let trackerURL =
      "https://\(Self.secretTrackerHost)/\(Self.secretPasskey)/announce"
    let errorMessage = "Tracker \(trackerURL) returned unregistered torrent"
    let sampleTorrent = Torrent(
      id: TorrentID(Self.secretInfoHash),
      name: Self.secretTaskName,
      status: .download,
      percentDone: 0.42,
      totalSize: 8_589_934_592,
      leftUntilDone: 4_982_162_063,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.25,
      uploadedEver: 1_000_000_000,
      downloadedEver: 3_600_000_000,
      eta: -1,
      error: 2,
      errorString: errorMessage,
      downloadDir: "/downloads",
      addedDate: 1_749_000_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: trackerURL,
          host: Self.secretTrackerHost,
          tier: 0,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: errorMessage,
          seederCount: 0,
          leecherCount: 0
        )
      ],
      isPrivate: true
    )
    let backend = Issue401MockBackend(
      profile: profile,
      torrents: [sampleTorrent],
      recorder: recorder
    )

    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: { _ in backend },
      authorizedServerIDs: [profileID],
      nowProvider: { Date(timeIntervalSince1970: 1_750_000_000) }
    )
    let policy = AskPurePTAuthorizationPolicy.fixed(
      approvedServerIDs: [profileID],
      externalSharingAllowed: externalSharingAllowed
    )
    self.dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: policy,
      nowProvider: { Date(timeIntervalSince1970: 1_750_000_000) }
    )
    self.scope = AskPurePTConversationScope(
      serverScope: .server(profileID),
      authorizedServerIDs: [profileID],
      label: "Active server"
    )
    self.credentialBox = InMemoryCredentialStore()
    self.credentialStore = AskPurePTExternalProviderCredentialStore(
      secretStore: credentialBox
    )
    self.configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
  }

  func makeCoordinator(
    httpTransport: any AskPurePTExternalHTTPTransport
  ) -> AskPurePTExternalProviderCoordinator {
    let now = fixedDate
    return AskPurePTExternalProviderCoordinator(
      dispatcher: dispatcher,
      credentialStore: credentialStore,
      configStore: configStore,
      httpTransport: httpTransport,
      nowProvider: { now }
    )
  }

  func cleanup() {
    TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
  }

  func makeQueryRequest() -> AskPurePTQueryRequest {
    AskPurePTQueryRequest(
      operation: AskPurePTQueryType.queryTasks.rawValue,
      scope: .server(profile.id),
      limit: 10,
      filter: AskPurePTTaskFilter(hasError: true, limit: 10)
    )
  }

  func assertNoSecretLeak(in text: String) {
    let forbidden = [
      Self.secretTaskName,
      Self.secretInfoHash,
      Self.secretTrackerHost,
      Self.secretPasskey,
      Self.secretRPCPassword,
      Self.secretAPIKey,
      Self.secretOllamaKey,
      Self.secretServerHost,
      Self.secretServerName,
    ]
    for secret in forbidden {
      #expect(!text.contains(secret), "Unexpected leak of sensitive value: \(secret)")
    }
  }
}

// MARK: - Tests

@Suite("Issue 401 Opt-In External Ask PurePT Providers")
struct Issue401ExternalAskPurePTProvidersTests {
  @Test("Default configuration is disabled and local failures never auto-route externally")
  func defaultOffAndNoAutoRoutingOnLocalFailure() async throws {
    let fixture = try Issue401Fixture(externalSharingAllowed: false)
    defer { fixture.cleanup() }

    let loaded = fixture.configStore.loadConfiguration()
    #expect(!loaded.isEnabled)
    #expect(loaded.endpointURLString.isEmpty)

    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      Issue.record("External HTTP transport must never be called on local failure.")
      throw AskPurePTExternalProviderError.providerDisabled
    }
    let coordinator = fixture.makeCoordinator(httpTransport: httpTransport)

    // Attempting to prepare while disabled fails closed with zero HTTP calls.
    await #expect(throws: AskPurePTExternalProviderError.providerDisabled) {
      try await coordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "Why is my download failing?",
        scope: fixture.scope,
        configuration: loaded
      )
    }
    #expect(fixture.recorder.recordedRequests.isEmpty)

    // Local session failure falls back strictly to local structured results.
    let fixedDate = fixture.fixedDate
    let localSession = AskPurePTLocalSession(
      dispatcher: fixture.dispatcher,
      initialScope: fixture.scope,
      model: Issue401FailingLocalModel(),
      nowProvider: { fixedDate }
    )
    let localResponse = await localSession.ask("Which tasks have tracker errors?")
    #expect(!localResponse.isExternalProviderUsed)
    #expect(localResponse.source == .fallbackStructured(reason: .modelFailed))
    #expect(fixture.recorder.recordedRequests.isEmpty)
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("Ollama adapter sends minimized redacted payload and parses reply")
  func ollamaMinimizedRequestAndResponse() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "https://ollama.local:11434",
      modelName: "llama3.2"
    )
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretOllamaKey,
      for: .ollama,
      endpointOrigin: config.normalizedOrigin
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      let body =
        #"{"message":{"role":"assistant","content":"1 task reports an error."},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let coordinator = fixture.makeCoordinator(httpTransport: httpTransport)

    let dirtyQuestion =
      "Check \(Issue401Fixture.secretTaskName) hash \(Issue401Fixture.secretInfoHash) "
      + "with key \(Issue401Fixture.secretOllamaKey) at \(Issue401Fixture.secretTrackerHost)"
    let pending = try await coordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question: dirtyQuestion,
      followUps: [
        "Also check https://\(Issue401Fixture.secretTrackerHost)/"
          + "\(Issue401Fixture.secretPasskey)/announce"
      ],
      scope: fixture.scope,
      configuration: config
    )
    fixture.assertNoSecretLeak(in: pending.preview.sanitizedPayloadJSON)

    let outcome = await coordinator.approveAndSend(
      pending: pending,
      currentConfiguration: config
    )
    guard case .succeeded(let response) = outcome else {
      Issue.record("Expected .succeeded outcome, got \(outcome)")
      return
    }
    #expect(response.isExternalProviderUsed)
    #expect(response.source == .externalProvider(providerID: "ollama", modelName: "llama3.2"))
    #expect(response.generatedExplanation == "1 task reports an error.")

    #expect(fixture.recorder.recordedRequests.count == 1)
    let sent = fixture.recorder.recordedRequests[0]
    #expect(sent.url.absoluteString == "https://ollama.local:11434/api/chat")
    #expect(sent.headers["Authorization"] == "Bearer \(Issue401Fixture.secretOllamaKey)")
    let bodyString = String(decoding: sent.body, as: UTF8.self)
    fixture.assertNoSecretLeak(in: bodyString)
    #expect(bodyString.contains(#""stream":false"#))
    #expect(bodyString.contains(#""model":"llama3.2""#))
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("OpenAI-compatible adapter sends minimized payload and enforces Authorization header")
  func openAICompatibleRequestAndResponse() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: config.normalizedOrigin
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      let body =
        #"{"choices":[{"message":{"content":"Summary: 1 task error."},"finish_reason":"stop"}]}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let coordinator = fixture.makeCoordinator(httpTransport: httpTransport)

    let pending = try await coordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question:
        "Why failed on \(Issue401Fixture.secretServerName)? Key \(Issue401Fixture.secretAPIKey)",
      scope: fixture.scope,
      configuration: config
    )
    let outcome = await coordinator.approveAndSend(pending: pending, currentConfiguration: config)
    guard case .succeeded(let response) = outcome else {
      Issue.record("Expected .succeeded outcome, got \(outcome)")
      return
    }
    #expect(response.isExternalProviderUsed)
    #expect(response.generatedExplanation == "Summary: 1 task error.")

    let sent = fixture.recorder.recordedRequests[0]
    #expect(sent.url.absoluteString == "https://api.example-llm.invalid/v1/chat/completions")
    #expect(sent.headers["Authorization"] == "Bearer \(Issue401Fixture.secretAPIKey)")
    let bodyString = String(decoding: sent.body, as: UTF8.self)
    fixture.assertNoSecretLeak(in: bodyString)
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("Declined sharing returns native results with zero HTTP calls")
  func declinedSharingZeroNetworkCalls() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://localhost:11434",
      modelName: "llama3.2"
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      Issue.record("HTTP transport must not be called when user declines sharing.")
      throw AskPurePTExternalProviderError.cancelled
    }
    let coordinator = fixture.makeCoordinator(httpTransport: httpTransport)

    let pending = try await coordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question: "Show error tasks",
      scope: fixture.scope,
      configuration: config
    )
    let outcome = await coordinator.declineShare(pending: pending)
    guard case .declined(let nativeResponse) = outcome else {
      Issue.record("Expected .declined outcome, got \(outcome)")
      return
    }
    #expect(!nativeResponse.isExternalProviderUsed)
    #expect(nativeResponse.matchedCount == 1)
    #expect(!nativeResponse.authoritativeFacts.isEmpty)
    #expect(fixture.recorder.recordedRequests.isEmpty)
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("Offline, invalid key, rate limit, timeout, and interrupted replies return native facts")
  func errorHandlingAndNativeFallback() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: config.normalizedOrigin
    )

    let scenarios:
      [(
        @Sendable (AskPurePTExternalHTTPRequest) async throws -> AskPurePTExternalHTTPResponse,
        AskPurePTExternalProviderError
      )] = [
        (
          { _ in throw URLError(.notConnectedToInternet) },
          .endpointUnavailable(statusCode: nil)
        ),
        (
          { _ in AskPurePTExternalHTTPResponse(statusCode: 401, body: Data()) },
          .invalidAPIKey
        ),
        (
          { _ in
            AskPurePTExternalHTTPResponse(
              statusCode: 429,
              headers: ["Retry-After": "15"],
              body: Data()
            )
          },
          .rateLimited(retryAfterSeconds: 15)
        ),
        (
          { _ in throw URLError(.timedOut) },
          .timedOut
        ),
        (
          { _ in
            let partial = #"{"choices":[{"message":{"content":"half"},"finish_reason":"length"}]}"#
            return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(partial.utf8))
          },
          .interruptedReply
        ),
        (
          { _ in AskPurePTExternalHTTPResponse(statusCode: 200, body: Data("{bad json".utf8)) },
          .interruptedReply
        ),
      ]

    for (index, scenario) in scenarios.enumerated() {
      let (handler, expectedError) = scenario
      let transport = Issue401MockHTTPTransport(recorder: fixture.recorder, handler: handler)
      let coordinator = fixture.makeCoordinator(httpTransport: transport)
      let pending = try await coordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "List error tasks scenario \(index)",
        scope: fixture.scope,
        configuration: config
      )
      let outcome = await coordinator.approveAndSend(pending: pending, currentConfiguration: config)
      guard case .failed(let error, let nativeResponse) = outcome else {
        Issue.record("Expected .failed(\(expectedError)), got \(outcome)")
        continue
      }
      #expect(error == expectedError)
      fixture.assertNoSecretLeak(in: error.errorDescription ?? "")
      #expect(!nativeResponse.isExternalProviderUsed)
      #expect(nativeResponse.matchedCount == 1)
    }
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("Changed endpoint or model after preview rejects send with zero HTTP calls")
  func changedEndpointMismatchRejected() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let originalConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://ollama-a.local:11434",
      modelName: "llama3.2"
    )
    let changedConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://ollama-b.local:11434",
      modelName: "llama3.2"
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      Issue.record("Must never transmit when endpoint changed after preview.")
      throw AskPurePTExternalProviderError.configurationMismatch
    }
    let coordinator = fixture.makeCoordinator(httpTransport: httpTransport)

    let pending = try await coordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question: "List error tasks",
      scope: fixture.scope,
      configuration: originalConfig
    )
    let outcome = await coordinator.approveAndSend(
      pending: pending,
      currentConfiguration: changedConfig
    )
    guard case .failed(let error, let nativeResponse) = outcome else {
      Issue.record("Expected .failed(.configurationMismatch), got \(outcome)")
      return
    }
    #expect(error == .configurationMismatch)
    #expect(!nativeResponse.isExternalProviderUsed)
    #expect(fixture.recorder.recordedRequests.isEmpty)
  }

  @Test("Credential lifecycle: save, replace, remove, and disconnect clear secrets")
  func credentialLifecycleAndConfigSeparation() throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }

    try fixture.credentialStore.saveAPIKey(Issue401Fixture.secretAPIKey, for: .openAICompatible)
    #expect(fixture.credentialStore.hasAPIKey(for: .openAICompatible))
    #expect(
      try fixture.credentialStore.loadAPIKey(for: .openAICompatible)
        == Issue401Fixture.secretAPIKey
    )

    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    fixture.configStore.saveConfiguration(config)
    let encodedConfig = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
    #expect(!encodedConfig.contains(Issue401Fixture.secretAPIKey))

    let replacement = "sk-synth-replaced-401"
    try fixture.credentialStore.replaceAPIKey(replacement, for: .openAICompatible)
    #expect(try fixture.credentialStore.loadAPIKey(for: .openAICompatible) == replacement)

    let resetConfig = try fixture.configStore.disconnect(credentialStore: fixture.credentialStore)
    #expect(!resetConfig.isEnabled)
    #expect(resetConfig.endpointURLString.isEmpty)
    #expect(!fixture.credentialStore.hasAPIKey(for: .openAICompatible))
  }

  @Test("Synthetic connection test sends only synthetic input and validates missing keys")
  func syntheticConnectionTestAndMissingKey() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: false,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      let body = #"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }

    // Without Keychain API key, OpenAI-compatible test fails closed with zero HTTP calls.
    await #expect(throws: AskPurePTExternalProviderError.missingAPIKey) {
      try await AskPurePTExternalProviderAdapter.testConnection(
        configuration: config,
        credentialStore: fixture.credentialStore,
        transport: httpTransport
      )
    }
    #expect(fixture.recorder.recordedRequests.isEmpty)

    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: config.normalizedOrigin
    )
    let result = try await AskPurePTExternalProviderAdapter.testConnection(
      configuration: config,
      credentialStore: fixture.credentialStore,
      transport: httpTransport
    )
    #expect(result.usedSyntheticInputOnly)
    #expect(result.endpointHost == "api.example-llm.invalid")
    #expect(fixture.recorder.recordedRequests.count == 1)
    let bodyString = String(decoding: fixture.recorder.recordedRequests[0].body, as: UTF8.self)
    #expect(bodyString.contains("Synthetic connection test"))
    fixture.assertNoSecretLeak(in: bodyString)
    #expect(fixture.recorder.readCount == 0)
    #expect(fixture.recorder.mutationCount == 0)
  }

  @Test("Redirect responses are blocked without contacting the redirect target")
  func urlSessionBlocksRedirects() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [Issue401RedirectURLProtocol.self]
    Issue401RedirectURLProtocol.reset()
    let transport = URLSessionExternalHTTPTransport(sessionConfiguration: config)
    let originURL = try #require(
      URL(string: "https://provider.example.invalid/v1/chat/completions"))
    let request = AskPurePTExternalHTTPRequest(
      url: originURL,
      headers: [
        "Authorization": "Bearer \(Issue401Fixture.secretAPIKey)",
        "Content-Type": "application/json",
      ],
      body: Data("{}".utf8),
      timeoutSeconds: 10
    )

    let response = try await transport.perform(request)
    #expect(response.statusCode == 302)
    #expect(Issue401RedirectURLProtocol.requestedURLs == [originURL])
    #expect(!Issue401RedirectURLProtocol.didContactRedirectTarget)
  }

  @Test("API keys are origin-bound and refused over plaintext HTTP to non-loopback hosts")
  func originBoundKeysAndPlaintextHTTPRefusal() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }

    let httpsA = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://host-a.example.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    let httpsB = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://host-b.example.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: httpsA.normalizedOrigin
    )
    #expect(
      fixture.credentialStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: httpsA.normalizedOrigin
      )
    )
    #expect(
      !fixture.credentialStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: httpsB.normalizedOrigin
      )
    )

    // Plaintext non-loopback HTTP must refuse sending an API key.
    let insecureConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "http://remote-host.example.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: insecureConfig.normalizedOrigin
    )
    let httpTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      Issue.record("Must never send an API key over plaintext non-loopback HTTP.")
      throw AskPurePTExternalProviderError.cancelled
    }
    await #expect {
      try await AskPurePTExternalProviderAdapter.testConnection(
        configuration: insecureConfig,
        credentialStore: fixture.credentialStore,
        transport: httpTransport
      )
    } throws: { error in
      if case .invalidEndpoint = error as? AskPurePTExternalProviderError {
        return true
      }
      return false
    }
    #expect(fixture.recorder.recordedRequests.isEmpty)

    // Removing the key clears it cleanly.
    try fixture.credentialStore.removeAPIKey(
      for: .openAICompatible,
      endpointOrigin: httpsA.normalizedOrigin
    )
    #expect(
      !fixture.credentialStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: httpsA.normalizedOrigin
      )
    )
  }

  @Test("Path-segment boundaries and redacted endpoint labels stay accurate")
  func endpointPathBoundariesAndRedactedLabels() throws {
    let proxyV1 = try #require(URL(string: "https://example.invalid/proxy-v1"))
    #expect(
      AskPurePTExternalProviderAdapter.resolveChatEndpointURL(
        kind: .openAICompatible,
        baseURL: proxyV1
      ).absoluteString == "https://example.invalid/proxy-v1/v1/chat/completions"
    )

    let myAPIChat = try #require(URL(string: "https://example.invalid/my-api/chat"))
    #expect(
      AskPurePTExternalProviderAdapter.resolveChatEndpointURL(
        kind: .ollama,
        baseURL: myAPIChat
      ).absoluteString == "https://example.invalid/my-api/chat/api/chat"
    )

    let exactV1 = try #require(URL(string: "https://example.invalid/v1"))
    #expect(
      AskPurePTExternalProviderAdapter.resolveChatEndpointURL(
        kind: .openAICompatible,
        baseURL: exactV1
      ).absoluteString == "https://example.invalid/v1/chat/completions"
    )

    let httpConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: false,
      kind: .ollama,
      endpointURLString: "http://ollama.local:11434/api/chat"
    )
    #expect(httpConfig.redactedEndpointLabel == "http://ollama.local:11434/api/chat")

    let pathSecretConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: false,
      kind: .openAICompatible,
      endpointURLString: "https://proxy.example.invalid/passkey/secret123456/v1"
    )
    #expect(pathSecretConfig.redactedEndpointLabel.hasPrefix("https://proxy.example.invalid/"))
    #expect(!pathSecretConfig.redactedEndpointLabel.contains("secret123456"))

    #expect(
      AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
        "https://user:pass@example.invalid/v1"
      )
    )
    #expect(
      AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
        "https://example.invalid/v1?api_key=abc"
      )
    )
  }

  @Test("Coordinator enforces scope, fails closed on Keychain errors, and redacts cross-keys")
  func scopeEnforcementAndCrossProviderRedaction() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://localhost:11434",
      modelName: "llama3.2"
    )
    // Save an OpenAI-compatible key while querying Ollama.
    try fixture.credentialStore.saveAPIKey(
      Issue401Fixture.secretAPIKey,
      for: .openAICompatible,
      endpointOrigin: "https://api.example-llm.invalid"
    )
    let transport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      let body = #"{"message":{"role":"assistant","content":"Done."},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let coordinator = fixture.makeCoordinator(httpTransport: transport)

    // Empty scope must fail closed.
    let emptyScope = AskPurePTConversationScope(
      serverScope: .allAuthorized,
      authorizedServerIDs: [],
      label: "Empty"
    )
    await #expect(throws: AskPurePTGuardError.emptyAuthorizedScope) {
      try await coordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "List tasks",
        scope: emptyScope,
        configuration: config
      )
    }

    // Foreign server ID outside conversation scope must fail closed.
    let foreignScope = AskPurePTConversationScope(
      serverScope: .server(UUID()),
      authorizedServerIDs: [fixture.profile.id],
      label: "Scoped"
    )
    await #expect {
      try await coordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "List tasks",
        scope: foreignScope,
        configuration: config
      )
    } throws: { error in
      if case .unauthorizedServer = error as? AskPurePTGuardError {
        return true
      }
      return false
    }

    // Cross-provider key pasted into prompt must be redacted from preview.
    let pending = try await coordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question: "Check with \(Issue401Fixture.secretAPIKey)",
      scope: fixture.scope,
      configuration: config
    )
    fixture.assertNoSecretLeak(in: pending.preview.sanitizedPayloadJSON)

    // Keychain read failure must fail closed rather than silently disabling redaction.
    let failingCreds = InMemoryCredentialStore(
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(-25308)
    )
    let failingStore = AskPurePTExternalProviderCredentialStore(secretStore: failingCreds)
    let failingCoordinator = AskPurePTExternalProviderCoordinator(
      dispatcher: fixture.dispatcher,
      credentialStore: failingStore,
      configStore: fixture.configStore,
      httpTransport: transport
    )
    await #expect {
      try await failingCoordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "Check tasks",
        scope: fixture.scope,
        configuration: config
      )
    } throws: { error in
      if case .credentialStoreFailure = error as? AskPurePTExternalProviderError {
        return true
      }
      return false
    }
  }

  @Test("Ollama incomplete replies, HTTP 403, cancellation, replay, and disconnect")
  func ollamaIncompleteRepliesCancellationReplayAndDisconnect() async throws {
    let fixture = try Issue401Fixture()
    defer { fixture.cleanup() }
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://localhost:11434",
      modelName: "llama3.2"
    )
    let scenarios:
      [(
        @Sendable (AskPurePTExternalHTTPRequest) async throws -> AskPurePTExternalHTTPResponse,
        AskPurePTExternalProviderError
      )] = [
        (
          { _ in AskPurePTExternalHTTPResponse(statusCode: 403, body: Data()) },
          .invalidAPIKey
        ),
        (
          { _ in
            let body = #"{"message":{"role":"assistant","content":"hi"},"done":false}"#
            return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
          },
          .interruptedReply
        ),
        (
          { _ in
            let body = #"{"message":{"role":"assistant","content":"hi"}}"#
            return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
          },
          .interruptedReply
        ),
        (
          { _ in
            let body =
              #"{"message":{"role":"assistant","content":"cut"},"#
              + #""done":true,"done_reason":"length"}"#
            return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
          },
          .interruptedReply
        ),
        (
          { _ in throw URLError(.cancelled) },
          .cancelled
        ),
      ]

    for (index, scenario) in scenarios.enumerated() {
      let (handler, expectedError) = scenario
      let transport = Issue401MockHTTPTransport(recorder: fixture.recorder, handler: handler)
      let coordinator = fixture.makeCoordinator(httpTransport: transport)
      let pending = try await coordinator.prepareExternalShare(
        request: fixture.makeQueryRequest(),
        question: "Ollama edge case \(index)",
        scope: fixture.scope,
        configuration: config
      )
      let outcome = await coordinator.approveAndSend(pending: pending, currentConfiguration: config)
      guard case .failed(let error, let nativeResponse) = outcome else {
        Issue.record("Expected .failed(\(expectedError)), got \(outcome)")
        continue
      }
      #expect(error == expectedError)
      if expectedError == .cancelled {
        #expect(nativeResponse.source == .fallbackStructured(reason: .cancelled))
      }
    }

    // Replayed approval maps explicitly to .approvalAlreadyUsed.
    let okTransport = Issue401MockHTTPTransport(recorder: fixture.recorder) { _ in
      let body = #"{"message":{"role":"assistant","content":"ok"},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let replayCoordinator = fixture.makeCoordinator(httpTransport: okTransport)
    let pending = try await replayCoordinator.prepareExternalShare(
      request: fixture.makeQueryRequest(),
      question: "Replay check",
      scope: fixture.scope,
      configuration: config
    )
    _ = await replayCoordinator.approveAndSend(pending: pending, currentConfiguration: config)
    let replayOutcome = await replayCoordinator.approveAndSend(
      pending: pending,
      currentConfiguration: config
    )
    guard case .failed(let replayError, _) = replayOutcome else {
      Issue.record("Expected .failed(.approvalAlreadyUsed), got \(replayOutcome)")
      return
    }
    #expect(replayError == .approvalAlreadyUsed)

    // coordinator.disconnect() disables config and wipes stored keys.
    let disconnected = try await replayCoordinator.disconnect()
    #expect(!disconnected.isEnabled)
    #expect(disconnected.endpointURLString.isEmpty)
    #expect(try fixture.credentialStore.loadAllAPIKeys().isEmpty)
  }
}

private final class Issue401RedirectState: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []
  private var contactedRedirectTarget = false

  func reset() {
    lock.withLock {
      urls = []
      contactedRedirectTarget = false
    }
  }

  func record(_ url: URL, redirectHost: String?) {
    lock.withLock {
      urls.append(url)
      if url.host == redirectHost {
        contactedRedirectTarget = true
      }
    }
  }

  var requestedURLs: [URL] { lock.withLock { urls } }
  var didContactRedirectTarget: Bool { lock.withLock { contactedRedirectTarget } }
}

private final class Issue401RedirectURLProtocol: URLProtocol, @unchecked Sendable {
  private static let state = Issue401RedirectState()
  private static let redirectTarget = URL(string: "http://evil-redirect.example.invalid/steal")

  static var requestedURLs: [URL] { state.requestedURLs }
  static var didContactRedirectTarget: Bool { state.didContactRedirectTarget }

  static func reset() {
    state.reset()
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    if let url = request.url, let redirectTarget = Self.redirectTarget {
      Self.state.record(url, redirectHost: redirectTarget.host)
      if let response = HTTPURLResponse(
        url: url,
        statusCode: 302,
        httpVersion: "HTTP/1.1",
        headerFields: ["Location": redirectTarget.absoluteString]
      ) {
        client?.urlProtocol(
          self,
          wasRedirectedTo: URLRequest(url: redirectTarget),
          redirectResponse: response
        )
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
        return
      }
    }
    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
  }

  override func stopLoading() {}
}
