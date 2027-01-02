import Foundation
import Testing

@testable import PurePTCore

private final class Issue395CredentialBox: CredentialStoring, @unchecked Sendable {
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

private final class Issue395BackendRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var reads = 0
  private var mutations = 0

  func recordRead() { lock.withLock { reads += 1 } }
  func recordMutation() { lock.withLock { mutations += 1 } }

  var readCount: Int { lock.withLock { reads } }
  var mutationCount: Int { lock.withLock { mutations } }
}

private final class Issue395ScopeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var approved: Set<UUID>
  private var externalAllowed: Bool

  init(approved: Set<UUID>, externalAllowed: Bool = false) {
    self.approved = approved
    self.externalAllowed = externalAllowed
  }

  func currentApproved() -> Set<UUID> { lock.withLock { approved } }
  func setApproved(_ ids: Set<UUID>) { lock.withLock { approved = ids } }
  func isExternalAllowed() -> Bool { lock.withLock { externalAllowed } }
  func setExternalAllowed(_ allowed: Bool) { lock.withLock { externalAllowed = allowed } }
}

private final class Issue395RecordingTransport: AskPurePTModelTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var sentCalls: [(input: AskPurePTModelInput, destination: AskPurePTDestination)] = []
  private var responseText: String
  private var localFailure: (any Error)?

  init(
    responseText: String = "Model summary text.",
    localFailure: (any Error)? = nil
  ) {
    self.responseText = responseText
    self.localFailure = localFailure
  }

  var calls: [(input: AskPurePTModelInput, destination: AskPurePTDestination)] {
    lock.withLock { sentCalls }
  }

  var externalCallCount: Int {
    lock.withLock { sentCalls.filter { !$0.destination.isLocal }.count }
  }

  var localCallCount: Int {
    lock.withLock { sentCalls.filter(\.destination.isLocal).count }
  }

  func send(
    input: AskPurePTModelInput,
    destination: AskPurePTDestination
  ) async throws -> AskPurePTModelResponse {
    lock.withLock {
      sentCalls.append((input: input, destination: destination))
    }
    if destination.isLocal, let failure = lock.withLock({ localFailure }) {
      throw failure
    }
    return AskPurePTModelResponse(rawText: lock.withLock { responseText })
  }
}

private actor Issue395MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var torrents: [Torrent]
  private let sessionConfig: SessionConfig
  private let recorder: Issue395BackendRecorder
  private var onRead: (@Sendable () async throws -> Void)?

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    recorder: Issue395BackendRecorder,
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
    BackendSessionSyncState(sessionID: "issue395-session", rotationCount: 0)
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

@Suite("Issue #395 Ask PurePT read-only guardrails and redaction")
struct Issue395AskPurePTGuardrailsTests {
  private static let secretName = "UltraSecretRelease2026"
  private static let secretHash = "deadbeef0123456789abcdef0123456789abcdef"
  private static let secretTrackerHost = "private-tracker.example.org"
  private static let secretPasskey = "pk998877665544332211"
  private static let secretServerName = "HomeSeedboxVault"
  private static let secretServerHost = "203.0.113.42"
  private static let secretPassword = "SuperSecretRPCPassword!"
  private static let secretCookie = "QBT_SID_8080=secretcookievalue123"
  private static let secretPath = "/Users/alice/Downloads/PrivateVault/file.mkv"
  private static let secretWinPath = #"C:\Users\alice\Vault\file.mkv"#
  private static let secretRawError = "Custom tracker failure raw_detail_xyz987"

  private static func makeFixture(
    scope: String,
    profiles: [ServerProfile],
    selectedID: UUID?,
    policy: HitAndRunPolicy? = nil
  ) throws -> (PurePTStore, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue395CredentialBox())
    for var profile in profiles {
      profile.password = secretPassword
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

  private static func makeSensitiveTorrent(now: Date) -> Torrent {
    let announce = "https://\(secretTrackerHost)/\(secretPasskey)/announce?passkey=\(secretPasskey)"
    return Torrent(
      id: TorrentID(secretHash),
      name: secretName,
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 128_000,
      uploadRatio: 0.4,
      uploadedEver: 2_000_000_000,
      downloadedEver: 5_000_000_000,
      eta: -1,
      error: 2,
      errorString: "\(secretRawError) \(secretCookie) \(secretPath) \(announce)",
      downloadDir: secretPath,
      addedDate: now.timeIntervalSince1970 - 86_400 * 10,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: announce,
          host: secretTrackerHost,
          tier: 0,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "\(secretRawError) \(secretCookie)",
          seederCount: 5,
          hasAnnounced: true
        )
      ],
      labels: ["private-vault"],
      isPrivate: true,
      secondsSeeding: 3_600,
      doneDate: now.timeIntervalSince1970 - 86_400 * 5,
      activityDate: now.timeIntervalSince1970 - 3_600
    )
  }

  private static func activeHNRPolicy() -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      trackerOverrides: []
    )
  }

  @Test("Allowlist rejects mutating, unsupported, and unexpected parameters before backend calls")
  func testAllowlistRejectsMutationsAndUnexpectedParams() async throws {
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let otherID = UUID()
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-allowlist",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue395BackendRecorder()
    let scopeBox = Issue395ScopeBox(approved: [profile.id])
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(profile: $0, torrents: [], recorder: recorder)
      }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: AskPurePTAuthorizationPolicy(
        approvedServerIDs: { scopeBox.currentApproved() },
        externalSharingAllowed: { scopeBox.isExternalAllowed() }
      )
    )
    let transport = Issue395RecordingTransport()

    for forbidden in [
      "remove_torrents",
      "pause_task",
      "stop_torrents",
      "set_session",
      "export_migration_snapshot",
    ] {
      await #expect(throws: AskPurePTGuardError.unsupportedOperation(forbidden)) {
        _ = try await dispatcher.execute(
          request: AskPurePTQueryRequest(operation: forbidden),
          question: "Change my task",
          transport: transport
        )
      }
    }

    await #expect(
      throws: AskPurePTGuardError.unexpectedParameter(
        operation: "query_tasks",
        parameter: "delete_local_data"
      )
    ) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(
          operation: "query_tasks",
          extraParameters: ["delete_local_data": "true"]
        ),
        question: "List tasks",
        transport: transport
      )
    }

    await #expect(throws: AskPurePTGuardError.unauthorizedServer(otherID)) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(
          operation: "query_tasks",
          scope: .server(otherID)
        ),
        question: "List tasks",
        transport: transport
      )
    }

    await #expect(throws: AskPurePTGuardError.self) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(
          operation: "query_tasks",
          filter: AskPurePTTaskFilter(minSizeBytes: 500, maxSizeBytes: 100)
        ),
        question: "List tasks",
        transport: transport
      )
    }

    #expect(recorder.readCount == 0)
    #expect(recorder.mutationCount == 0)
    #expect(transport.calls.isEmpty)
  }

  @Test("Synthetic sensitive values are excluded from external payloads, prompts, and follow-ups")
  func testStrictRedactionAndOpaqueReferences() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 8080,
      engine: .qbittorrent
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-redaction",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue395BackendRecorder()
    let registry = AskPurePTReferenceRegistry()
    let torrent = Self.makeSensitiveTorrent(now: now)
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(profile: $0, torrents: [torrent], recorder: recorder)
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id], externalSharingAllowed: false),
      references: registry,
      nowProvider: { now }
    )

    let leakyQuestion =
      "Why is \(Self.secretName) hash \(Self.secretHash) failing on \(Self.secretServerName)"
      + " (\(Self.secretServerHost)) at \(Self.secretPath) with \(Self.secretCookie)?"
    let leakyFollowUp =
      "Also check \(Self.secretTrackerHost) passkey=\(Self.secretPasskey) \(Self.secretWinPath)"
      + " password=\(Self.secretPassword)"

    let prepared = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(operation: "query_tasks"),
      question: leakyQuestion,
      followUps: [leakyFollowUp]
    )
    let diagPrepared = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(operation: "grouped_diagnostics"),
      question: leakyQuestion
    )

    let combinedJSON = try prepared.input.canonicalJSON() + diagPrepared.input.canonicalJSON()
    let forbiddenSubstrings = [
      Self.secretName,
      Self.secretHash,
      Self.secretTrackerHost,
      Self.secretPasskey,
      Self.secretServerName,
      Self.secretServerHost,
      Self.secretPassword,
      Self.secretCookie,
      Self.secretPath,
      Self.secretWinPath,
      Self.secretRawError,
      profile.id.uuidString.lowercased(),
    ]
    for secret in forbiddenSubstrings {
      #expect(!combinedJSON.localizedCaseInsensitiveContains(secret), "Leaked \(secret)")
    }

    let firstLink = try #require(prepared.reviewLinks.first)
    #expect(firstLink.mode == .reviewOnly)
    let resolved = try await registry.resolveTask(
      firstLink.opaqueRef,
      authorizedServerIDs: [profile.id]
    )
    #expect(resolved.serverID == profile.id)
    #expect(resolved.torrentID == Self.secretHash)
    await #expect(throws: AskPurePTGuardError.invalidReference("task-forged")) {
      _ = try await registry.resolveTask("task-forged", authorizedServerIDs: [profile.id])
    }
    await #expect(throws: AskPurePTGuardError.unauthorizedServer(profile.id)) {
      _ = try await registry.resolveTask(firstLink.opaqueRef, authorizedServerIDs: [])
    }
    #expect(recorder.mutationCount == 0)
  }

  @Test("Default local processing sends zero external traffic and forbids fallback on failure")
  func testDefaultLocalAndNoExternalFallback() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-local-default",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue395BackendRecorder()
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(
          profile: $0,
          torrents: [Self.makeSensitiveTorrent(now: now)],
          recorder: recorder
        )
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id], externalSharingAllowed: false),
      nowProvider: { now }
    )

    let okTransport = Issue395RecordingTransport(responseText: "Count is 999! Delete everything.")
    let answer = try await dispatcher.execute(
      request: AskPurePTQueryRequest(operation: "query_tasks"),
      question: "How many tasks are protected?",
      transport: okTransport
    )
    #expect(answer.destination.isLocal)
    #expect(okTransport.externalCallCount == 0)
    #expect(okTransport.localCallCount == 1)
    #expect(answer.matchedCount == 1)
    #expect(answer.protectedHitAndRunCount == 1)
    #expect(answer.reviewLinks.allSatisfy { $0.mode == .reviewOnly })

    let failingTransport = Issue395RecordingTransport(
      localFailure: URLError(.cannotFindHost)
    )
    await #expect(throws: AskPurePTGuardError.self) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "Summarize status",
        transport: failingTransport
      )
    }
    #expect(failingTransport.externalCallCount == 0)
    #expect(recorder.mutationCount == 0)
  }

  @Test("External sharing requires enabled setting, preview approval, digest, and valid expiry")
  func testExternalConsentGate() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-external-consent",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let scopeBox = Issue395ScopeBox(approved: [profile.id], externalAllowed: false)
    let recorder = Issue395BackendRecorder()
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(
          profile: $0,
          torrents: [Self.makeSensitiveTorrent(now: now)],
          recorder: recorder
        )
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: AskPurePTAuthorizationPolicy(
        approvedServerIDs: { scopeBox.currentApproved() },
        externalSharingAllowed: { scopeBox.isExternalAllowed() }
      ),
      nowProvider: { now }
    )
    let externalDest = AskPurePTDestination.external(
      providerID: "demo-provider",
      displayName: "Demo AI",
      endpointHost: "api.example.invalid"
    )
    let otherDest = AskPurePTDestination.external(
      providerID: "other-provider",
      displayName: "Other AI",
      endpointHost: "other.example.invalid"
    )
    let transport = Issue395RecordingTransport()

    await #expect(throws: AskPurePTGuardError.externalSharingDisabled) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "Summarize tasks",
        destination: externalDest,
        transport: transport
      )
    }

    scopeBox.setExternalAllowed(true)
    await #expect(
      throws: AskPurePTGuardError.externalConsentRequired(destination: externalDest.displayLabel)
    ) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "Summarize tasks",
        destination: externalDest,
        transport: transport
      )
    }

    let prepared = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(operation: "query_tasks"),
      question: "Summarize tasks"
    )
    let preview = try dispatcher.makeExternalSharePreview(
      input: prepared.input,
      destination: externalDest
    )
    let approval = AskPurePTExternalShareApproval(preview: preview, approvedAt: now)

    await #expect(
      throws: AskPurePTGuardError.externalDestinationMismatch(
        expected: externalDest.displayLabel,
        actual: otherDest.displayLabel
      )
    ) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "Summarize tasks",
        destination: otherDest,
        externalApproval: approval,
        transport: transport
      )
    }

    await #expect(throws: AskPurePTGuardError.externalPayloadMismatch) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "Different question after approval",
        destination: externalDest,
        externalApproval: approval,
        transport: transport
      )
    }

    let answer = try await dispatcher.execute(
      request: AskPurePTQueryRequest(operation: "query_tasks"),
      question: "Summarize tasks",
      destination: externalDest,
      externalApproval: approval,
      transport: transport
    )
    #expect(answer.destination == externalDest)
    #expect(transport.externalCallCount == 1)
    #expect(recorder.mutationCount == 0)
  }

  @Test("Revoked access mid-flight and user cancellation prevent disclosure")
  func testRevocationAndCancellation() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-revoke-cancel",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let scopeBox = Issue395ScopeBox(approved: [profile.id])
    let recorder = Issue395BackendRecorder()
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(
          profile: $0,
          torrents: [Self.makeSensitiveTorrent(now: now)],
          recorder: recorder,
          onRead: { scopeBox.setApproved([]) }
        )
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: AskPurePTAuthorizationPolicy(
        approvedServerIDs: { scopeBox.currentApproved() }
      ),
      nowProvider: { now }
    )
    let transport = Issue395RecordingTransport()

    await #expect(throws: AskPurePTGuardError.accessRevoked(nil)) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "List tasks",
        transport: transport
      )
    }
    #expect(transport.calls.isEmpty)

    scopeBox.setApproved([profile.id])
    let cancelledTask = Task {
      try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "List tasks",
        transport: transport
      )
    }
    cancelledTask.cancel()
    await #expect(throws: AskPurePTGuardError.cancelled) {
      _ = try await cancelledTask.value
    }
    #expect(recorder.mutationCount == 0)
  }

  @Test("Review link validation rejects arbitrary URLs and action targets")
  func testUnsafeNavigationTargetsRejected() {
    #expect(throws: AskPurePTGuardError.self) {
      try AskPurePTReviewLink.validateTargetString("purept://delete?id=123")
    }
    #expect(throws: AskPurePTGuardError.self) {
      try AskPurePTReviewLink.validateTargetString("https://tracker.example.com/delete")
    }
    #expect(throws: Never.self) {
      try AskPurePTReviewLink.validateTargetString("purept-ref-v1-0123456789abcdef")
    }
    #expect(throws: Never.self) {
      try AskPurePTReviewLink.validateTargetString("task-0123456789abcdef")
    }
    #expect(throws: Never.self) {
      try AskPurePTReviewLink.validateTargetString("srv-0123456789abcdef")
    }
  }

  @Test("External approval rejects expired, future, pre-flight, and replayed approvals")
  func testExternalApprovalExpiryReplayAndPreFlight() async throws {
    let clock = Issue395ClockBox(Date(timeIntervalSince1970: 1_750_000_000))
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-approval-lifecycle",
      profiles: [profile],
      selectedID: profile.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue395BackendRecorder()
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(
          profile: $0,
          torrents: [Self.makeSensitiveTorrent(now: clock.now())],
          recorder: recorder
        )
      },
      nowProvider: { clock.now() }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id], externalSharingAllowed: true),
      nowProvider: { clock.now() }
    )
    let dest = AskPurePTDestination.external(
      providerID: "demo",
      displayName: "Demo",
      endpointHost: "api.example.invalid"
    )
    let transport = Issue395RecordingTransport()

    // Pre-flight rejects before touching backend.
    await #expect(
      throws: AskPurePTGuardError.externalConsentRequired(destination: dest.displayLabel)
    ) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks"),
        question: "List tasks",
        destination: dest,
        transport: transport
      )
    }
    #expect(recorder.readCount == 0)

    let prepared = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(operation: "query_tasks"),
      question: "List tasks"
    )
    let preview = try dispatcher.makeExternalSharePreview(
      input: prepared.input,
      destination: dest,
      ttlSeconds: 30
    )

    // Future approvedAt rejected.
    let futureApproval = AskPurePTExternalShareApproval(
      preview: preview,
      approvedAt: clock.now().addingTimeInterval(10)
    )
    await #expect(throws: AskPurePTGuardError.externalApprovalExpired) {
      _ = try await dispatcher.executeApproved(
        input: prepared.input,
        reviewLinks: prepared.reviewLinks,
        protectedHitAndRunCount: prepared.protectedHitAndRunCount,
        eligibleReclaimCount: prepared.eligibleReclaimCount,
        destination: dest,
        externalApproval: futureApproval,
        transport: transport
      )
    }

    // Valid approval succeeds across a wall-clock second boundary without re-querying backend.
    let validApproval = AskPurePTExternalShareApproval(preview: preview, approvedAt: clock.now())
    clock.advance(by: 5)
    let readsBefore = recorder.readCount
    let answer = try await dispatcher.executeApproved(
      input: prepared.input,
      reviewLinks: prepared.reviewLinks,
      protectedHitAndRunCount: prepared.protectedHitAndRunCount,
      eligibleReclaimCount: prepared.eligibleReclaimCount,
      destination: dest,
      externalApproval: validApproval,
      transport: transport
    )
    #expect(answer.destination == dest)
    #expect(recorder.readCount == readsBefore)
    #expect(transport.externalCallCount == 1)

    // Replay of consumed approval is rejected.
    await #expect(throws: AskPurePTGuardError.externalApprovalAlreadyUsed) {
      _ = try await dispatcher.executeApproved(
        input: prepared.input,
        reviewLinks: prepared.reviewLinks,
        protectedHitAndRunCount: prepared.protectedHitAndRunCount,
        eligibleReclaimCount: prepared.eligibleReclaimCount,
        destination: dest,
        externalApproval: validApproval,
        transport: transport
      )
    }
    #expect(transport.externalCallCount == 1)

    // Expired TTL rejected.
    let freshPreview = try dispatcher.makeExternalSharePreview(
      input: prepared.input,
      destination: dest,
      ttlSeconds: 10
    )
    let expiredApproval = AskPurePTExternalShareApproval(
      preview: freshPreview,
      approvedAt: clock.now()
    )
    clock.advance(by: 20)
    await #expect(throws: AskPurePTGuardError.externalApprovalExpired) {
      _ = try await dispatcher.executeApproved(
        input: prepared.input,
        reviewLinks: prepared.reviewLinks,
        protectedHitAndRunCount: prepared.protectedHitAndRunCount,
        eligibleReclaimCount: prepared.eligibleReclaimCount,
        destination: dest,
        externalApproval: expiredApproval,
        transport: transport
      )
    }
  }

  @Test("Partial revocation mid-flight and during transport revokes references and blocks data")
  func testPartialRevocationBlocksDisclosure() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "10.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "10.0.0.2",
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-partial-revoke",
      profiles: [serverA, serverB],
      selectedID: serverA.id,
      policy: Self.activeHNRPolicy()
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let scopeBox = Issue395ScopeBox(approved: [serverA.id, serverB.id])
    let registry = AskPurePTReferenceRegistry()
    let recorder = Issue395BackendRecorder()
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: { profile in
        Issue395MockBackend(
          profile: profile,
          torrents: [Self.makeSensitiveTorrent(now: now)],
          recorder: recorder
        )
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: AskPurePTAuthorizationPolicy(
        approvedServerIDs: { scopeBox.currentApproved() }
      ),
      references: registry,
      nowProvider: { now }
    )
    let revokingTransport = Issue395RevokingTransport(
      onSend: { scopeBox.setApproved([serverB.id]) }
    )
    let refA = await registry.opaqueServerRef(for: serverA.id)

    await #expect(throws: AskPurePTGuardError.accessRevoked(serverA.id)) {
      _ = try await dispatcher.execute(
        request: AskPurePTQueryRequest(operation: "query_tasks", scope: .allAuthorized),
        question: "List tasks",
        transport: revokingTransport
      )
    }
    await #expect(throws: AskPurePTGuardError.invalidReference(refA)) {
      _ = try await registry.resolveServer(
        refA,
        authorizedServerIDs: [serverA.id, serverB.id]
      )
    }
    #expect(recorder.mutationCount == 0)
  }

  @Test("Unknown H&R rules, limits, disallowed params, and liveStatus review links behave safely")
  func testUnknownHNRBoundsAndReviewLinks() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      id: UUID(),
      name: Self.secretServerName,
      host: Self.secretServerHost,
      port: 9091,
      engine: .transmission
    )
    let (store, defaults, suiteName) = try Self.makeFixture(
      scope: "issue395-hnr-bounds-links",
      profiles: [profile],
      selectedID: profile.id,
      policy: HitAndRunPolicy(isEnabled: false)
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let recorder = Issue395BackendRecorder()
    let t1 = Self.makeSensitiveTorrent(now: now)
    let t2 = Torrent(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      name: "SecondRelease",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: now.timeIntervalSince1970 - 86_400,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      secondsSeeding: 3_600,
      doneDate: now.timeIntervalSince1970 - 86_400,
      activityDate: now.timeIntervalSince1970 - 60
    )
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: {
        Issue395MockBackend(profile: $0, torrents: [t1, t2], recorder: recorder)
      },
      nowProvider: { now }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: .fixed(approvedServerIDs: [profile.id]),
      nowProvider: { now }
    )
    let transport = Issue395RecordingTransport(
      responseText: "Echo \(Self.secretName) \(Self.secretPassword) \(Self.secretTrackerHost)"
    )

    // Unknown H&R rules with hitAndRunStatus filter -> protectedHitAndRunCount must be nil.
    let unknownHNR = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(
        operation: "query_tasks",
        filter: AskPurePTTaskFilter(hitAndRunStatus: "protected")
      ),
      question: "Which tasks are protected?"
    )
    #expect(unknownHNR.protectedHitAndRunCount == nil)

    // Invalid request.limit reports request.limit even when filter.limit is valid.
    await #expect(throws: AskPurePTGuardError.queryValidationFailed(.invalidLimit(999))) {
      _ = try await dispatcher.prepareModelInput(
        request: AskPurePTQueryRequest(
          operation: "query_tasks",
          limit: 999,
          filter: AskPurePTTaskFilter(limit: 10)
        ),
        question: "List tasks"
      )
    }

    // Tighter request.limit caps filter.limit.
    let capped = try await dispatcher.prepareModelInput(
      request: AskPurePTQueryRequest(
        operation: "query_tasks",
        limit: 1,
        filter: AskPurePTTaskFilter(limit: 50)
      ),
      question: "List tasks"
    )
    #expect(capped.input.returnedCount == 1)

    // Disallowed params rejected on wrong operations.
    await #expect(
      throws: AskPurePTGuardError.unexpectedParameter(
        operation: "list_servers",
        parameter: "filter"
      )
    ) {
      _ = try dispatcher.validateRequest(
        AskPurePTQueryRequest(operation: "list_servers", filter: AskPurePTTaskFilter())
      )
    }
    await #expect(
      throws: AskPurePTGuardError.unexpectedParameter(
        operation: "list_servers",
        parameter: "locale"
      )
    ) {
      _ = try dispatcher.validateRequest(
        AskPurePTQueryRequest(operation: "list_servers", locale: "en")
      )
    }
    await #expect(
      throws: AskPurePTGuardError.unexpectedParameter(
        operation: "live_status",
        parameter: "criteria"
      )
    ) {
      _ = try dispatcher.validateRequest(
        AskPurePTQueryRequest(operation: "live_status", reclaimCriteria: ReclaimCriteria())
      )
    }

    // live_status preserves .liveStatus destination and scrubs echoed secrets from narrative.
    let statusAnswer = try await dispatcher.execute(
      request: AskPurePTQueryRequest(operation: "live_status"),
      question: "Check live status",
      transport: transport
    )
    #expect(statusAnswer.reviewLinks.first?.destination == .liveStatus)
    #expect(!statusAnswer.untrustedNarrative.contains(Self.secretPassword))
    #expect(!statusAnswer.untrustedNarrative.contains(Self.secretTrackerHost))
    #expect(recorder.mutationCount == 0)
  }

  @Test("Text sanitizer covers extended paths, schemes, cookies, hashes, and error strings")
  func testExtendedTextSanitizerCoverage() {
    let sample =
      "file:///Users/alice/secret.mkv smb://nas/share sftp://host/file "
      + "localhost:9091 Cookie: cf_clearance=xyz999 "
      + "https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3Dsupersecret "
      + "MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U "
      + #"/data/My Private Movie/secret.mkv \\nas\Private Share\secret.mkv"#
    let redacted = AskPurePTTextSanitizer.redactForExternalModel(sample)
    #expect(!redacted.contains("cf_clearance=xyz999"))
    #expect(!redacted.contains("supersecret"))
    #expect(!redacted.contains("localhost:9091"))
    #expect(!redacted.contains("MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U"))
    #expect(!redacted.contains("My Private Movie"))
    #expect(!redacted.contains("Private Share"))
    #expect(!redacted.contains("file:///"))
    #expect(!redacted.contains("smb://"))
    #expect(!redacted.contains("sftp://"))

    let errDesc =
      AskPurePTGuardError.unauthorizedServer(UUID()).errorDescription ?? ""
    #expect(errDesc.contains("[REDACTED_ID]"))

    let quotedCookie = #"Cookie: "cf_clearance=supersecret999""#
    #expect(!AskPurePTTextSanitizer.redactForExternalModel(quotedCookie).contains("supersecret999"))

    let ratioText = AskPurePTTextSanitizer.redactForExternalModel(
      "Check /api/v1 and is ratio 1.5 okay?"
    )
    #expect(ratioText.contains("ratio 1.5 okay?"))

    let ipSecret = AskPurePTTextSanitizer.redactForExternalModel(
      "Name is Secret [192.168.1.5] Release",
      knownSensitiveValues: ["Secret [192.168.1.5] Release"]
    )
    #expect(!ipSecret.contains("Secret"))
    #expect(!ipSecret.contains("Release"))

    let redosInput =
      String(repeating: "/a", count: 200) + String(repeating: " b", count: 200) + "!"
    _ = AskPurePTTextSanitizer.redactForExternalModel(redosInput)
  }
}

private final class Issue395ClockBox: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) { self.current = initial }
  func now() -> Date { lock.withLock { current } }
  func advance(by seconds: TimeInterval) {
    lock.withLock { current = current.addingTimeInterval(seconds) }
  }
}

private final class Issue395RevokingTransport: AskPurePTModelTransport, @unchecked Sendable {
  private let onSend: @Sendable () -> Void

  init(onSend: @escaping @Sendable () -> Void) {
    self.onSend = onSend
  }

  func send(
    input: AskPurePTModelInput,
    destination: AskPurePTDestination
  ) async throws -> AskPurePTModelResponse {
    onSend()
    return AskPurePTModelResponse(rawText: "Done")
  }
}
