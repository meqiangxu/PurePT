import Foundation
import PurePTCore
import Testing

private actor MockAutomationBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var sessionConfig: SessionConfig
  private var sessionStats: SessionStats
  private var torrents: [Torrent]

  private(set) var reannouncedBatches: [[TorrentID]] = []
  private(set) var stoppedBatches: [[TorrentID]] = []
  private(set) var sessionUpdates: [SessionUpdate] = []
  private(set) var addedMagnets:
    [(source: String, downloadDir: String?, paused: Bool, labels: [String])] = []
  private(set) var addedMetainfos:
    [(base64: String, downloadDir: String?, paused: Bool, labels: [String])] = []
  var enforcePTSafeSucceeds = true

  init(
    profile: ServerProfile,
    sessionConfig: SessionConfig = SessionConfig(
      altSpeedEnabled: false, altSpeedDown: 50, altSpeedUp: 50),
    sessionStats: SessionStats = SessionStats(),
    torrents: [Torrent] = []
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.sessionConfig = sessionConfig
    self.sessionStats = sessionStats
    self.torrents = torrents
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "mock-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
  }

  func clearSession() {}

  func setEnforcePTSafeSucceeds(_ value: Bool) {
    enforcePTSafeSucceeds = value
  }

  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }

  func setSession(_ updates: SessionUpdate) async throws {
    sessionUpdates.append(updates)
    sessionConfig = SessionConfig(
      version: sessionConfig.version,
      rpcVersion: sessionConfig.rpcVersion,
      downloadDir: updates.downloadDir ?? sessionConfig.downloadDir,
      dhtEnabled: updates.dhtEnabled ?? sessionConfig.dhtEnabled,
      pexEnabled: updates.pexEnabled ?? sessionConfig.pexEnabled,
      lpdEnabled: updates.lpdEnabled ?? sessionConfig.lpdEnabled,
      peerPort: updates.peerPort ?? sessionConfig.peerPort,
      speedLimitDownEnabled: updates.speedLimitDownEnabled ?? sessionConfig.speedLimitDownEnabled,
      speedLimitDown: updates.speedLimitDown ?? sessionConfig.speedLimitDown,
      speedLimitUpEnabled: updates.speedLimitUpEnabled ?? sessionConfig.speedLimitUpEnabled,
      speedLimitUp: updates.speedLimitUp ?? sessionConfig.speedLimitUp,
      altSpeedEnabled: updates.altSpeedEnabled ?? sessionConfig.altSpeedEnabled,
      altSpeedDown: updates.altSpeedDown ?? sessionConfig.altSpeedDown,
      altSpeedUp: updates.altSpeedUp ?? sessionConfig.altSpeedUp
    )
  }

  func enforcePTSafeMode() async throws {
    guard enforcePTSafeSucceeds else { return }
    try await setSession(SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
  }

  func getSessionStats() async throws -> SessionStats { sessionStats }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { sessionStats }

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: sessionStats, summaries: [])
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
    if let canSubmit, !(await canSubmit()) { throw CancellationError() }
    addedMetainfos.append((metainfoBase64, downloadDir, paused, labels))
    return AddTorrentResult(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      transmissionID: 101,
      name: "Parsed.Release.2026",
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isDuplicate: false
    )
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    if let canSubmit, !(await canSubmit()) { throw CancellationError() }
    addedMagnets.append((filenameOrMagnet, downloadDir, paused, labels))
    return AddTorrentResult(
      id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      transmissionID: 102,
      name: "Magnet.Release.2026",
      hashString: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      isDuplicate: false
    )
  }

  func startTorrents(ids: [TorrentID]?) async throws {}

  func stopTorrents(ids: [TorrentID]?) async throws {
    let targetIDs = ids ?? torrents.map(\.id)
    stoppedBatches.append(targetIDs)
  }

  func verifyTorrents(ids: [TorrentID]) async throws {}

  func reannounceTorrents(ids: [TorrentID]) async throws {
    reannouncedBatches.append(ids)
  }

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

private final class InMemoryCredentialBox: CredentialStoring, @unchecked Sendable {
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

@Suite("Issue #85 MCP Server, CLI, Automation & Widget Snapshot Tests")
struct Issue85MCPAndCLITests {
  private func makeFixtureEnvironment(
    profilePassword: String = "super-secret-rpc-pw",
    allowExternalProtectedPause: Bool = false,
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 120,
      altSpeedUp: 80
    ),
    torrents: [Torrent] = [],
    now: Date = Date(timeIntervalSince1970: 1_760_000_000)
  ) throws -> (
    store: PurePTStore,
    defaults: UserDefaults,
    suiteName: String,
    profile: ServerProfile,
    backend: MockAutomationBackend,
    service: PurePTAutomationService,
    mcp: PurePTMCPServer,
    cli: PurePTCLIRunner
  ) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue85")
    let creds = InMemoryCredentialBox()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let profileID = UUID()
    let profile = ServerProfile(
      id: profileID,
      name: "Seedbox-Alpha",
      host: "seedbox.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "ptadmin",
      password: profilePassword,
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profileID)
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: .defaultPTRule,
        privateTorrentsOnly: true,
        allowExternalPauseOfProtected: allowExternalProtectedPause
      )
    )

    let stats = SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
      pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
      torrentCount: torrents.count,
      uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
    )
    let backend = MockAutomationBackend(
      profile: profile,
      sessionConfig: sessionConfig,
      sessionStats: stats,
      torrents: torrents
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend },
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: 100),
      nowProvider: { now }
    )
    let mcp = PurePTMCPServer(service: service)
    let cli = PurePTCLIRunner(service: service)
    return (store, defaults, suiteName, profile, backend, service, mcp, cli)
  }

  private func makeSampleTorrents(now: Date) -> [Torrent] {
    let oldInactiveDate = now.timeIntervalSince1970 - (45 * 86_400)
    let protectedTracker = TrackerStat(
      id: 0,
      announce: "https://tracker.alpha.org/announce?passkey=secretpasskey111",
      host: "tracker.alpha.org",
      tier: 0,
      lastAnnounceSucceeded: true,
      seederCount: 20,
      hasAnnounced: true
    )
    let erroredTracker = TrackerStat(
      id: 0,
      announce: "https://user:pw123@tracker.beta.org/0123456789abcdef0123456789abcdef/announce",
      host: "tracker.beta.org",
      tier: 0,
      lastAnnounceSucceeded: false,
      lastAnnounceResult:
        "Unregistered torrent at https://tracker.beta.org/announce?passkey=leakpasskey222",
      seederCount: 15,
      hasAnnounced: true
    )

    let protectedTorrent = Torrent(
      id: TorrentID("1111111111111111111111111111111111111111"),
      name: "Protected.HNR.Show.S01",
      status: .seed,
      percentDone: 1.0,
      totalSize: 10_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 512_000,
      uploadRatio: 0.25,
      uploadedEver: 2_500_000_000,
      downloadedEver: 10_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: oldInactiveDate,
      trackerStats: [protectedTracker],
      labels: ["TV"],
      isPrivate: true,
      secondsSeeding: 3600,
      doneDate: oldInactiveDate,
      activityDate: oldInactiveDate
    )

    let erroredReclaimableTorrent = Torrent(
      id: TorrentID("2222222222222222222222222222222222222222"),
      name: "Old.Movie passkey=secretname333",
      status: .seed,
      percentDone: 1.0,
      totalSize: 20_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 3.5,
      uploadedEver: 70_000_000_000,
      downloadedEver: 20_000_000_000,
      eta: -1,
      error: 2,
      errorString:
        "Unregistered torrent (sid=mysession999) "
        + "https://tracker.beta.org/announce?passkey=leakpasskey222",
      downloadDir: "/downloads",
      addedDate: oldInactiveDate,
      trackerStats: [erroredTracker],
      labels: ["Movies"],
      isPrivate: true,
      secondsSeeding: 400_000,
      doneDate: oldInactiveDate,
      activityDate: oldInactiveDate
    )

    return [protectedTorrent, erroredReclaimableTorrent]
  }

  @Test("MCP protocol handshake, notifications, error codes, and exact 7-tool catalog")
  func testMCPProtocolAndCatalog() async throws {
    let env = try makeFixtureEnvironment()
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    // Blank line & notification produce nil (zero stdout bytes)
    #expect(await env.mcp.handleLine("   \n") == nil)
    #expect(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
      ) == nil
    )

    // Initialize negotiates protocol & serverInfo
    let initRespRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\","
          + "\"params\":{\"protocolVersion\":\"2025-03-26\"}}"
      )
    )
    let initResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(initRespRaw.utf8))
    #expect(initResp.error == nil)
    #expect(initResp.result?.objectValue?["protocolVersion"]?.stringValue == "2025-03-26")
    #expect(
      initResp.result?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue
        == "purept-mcp"
    )

    // Ping
    let pingRespRaw = try #require(
      await env.mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":\"p1\",\"method\":\"ping\"}")
    )
    let pingResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(pingRespRaw.utf8))
    #expect(pingResp.id == .string("p1"))
    #expect(pingResp.error == nil)

    // tools/list returns exact 7 tools and omits destructive/unsafe tools
    let listRaw = try #require(
      await env.mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")
    )
    let listResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(listRaw.utf8))
    let tools = try #require(listResp.result?.objectValue?["tools"]?.arrayValue)
    let toolNames = tools.compactMap { $0.objectValue?["name"]?.stringValue }
    #expect(toolNames.count == 7)
    #expect(
      Set(toolNames)
        == Set([
          "purept_list_servers",
          "purept_list_torrents",
          "purept_diagnose_errors",
          "purept_find_reclaimable_seeds",
          "purept_reannounce",
          "purept_toggle_turtle_mode",
          "purept_pause_torrents",
        ])
    )
    #expect(!toolNames.contains("delete_with_data"))
    #expect(!toolNames.contains("remove_torrents"))
    #expect(!toolNames.contains("disable_pt_safe_mode"))

    // Calling omitted destructive tool fails cleanly
    for disallowed in ["delete_with_data", "remove_torrents", "disable_pt_safe_mode"] {
      let callRaw = try #require(
        await env.mcp.handleLine(
          "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\","
            + "\"params\":{\"name\":\"\(disallowed)\",\"arguments\":{}}}"
        )
      )
      let callResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(callRaw.utf8))
      #expect(callResp.error?.code == MCPJSONRPCError.invalidParamsCode)
    }

    // Parse error (-32700) & unknown method (-32601)
    let parseRaw = try #require(await env.mcp.handleLine("{not-json"))
    let parseResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(parseRaw.utf8))
    #expect(parseResp.error?.code == MCPJSONRPCError.parseFailureCode)

    let unknownRaw = try #require(
      await env.mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"nonexistent\"}")
    )
    let unknownResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(unknownRaw.utf8)
    )
    #expect(unknownResp.error?.code == MCPJSONRPCError.methodNotFoundCode)
  }

  @Test("MCP read-only tools redact secrets, diagnose errors, and lock out H&R seeds")
  func testMCPReadOnlyToolsAndRedaction() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = makeSampleTorrents(now: now)
    let env = try makeFixtureEnvironment(
      profilePassword: "ultra-secret-password-999",
      torrents: torrents,
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    // 1. purept_list_servers never exposes password or username
    let serversRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_servers\",\"arguments\":{}}}"
      )
    )
    #expect(!serversRaw.contains("ultra-secret-password-999"))
    #expect(!serversRaw.contains("ptadmin"))
    #expect(serversRaw.contains("Seedbox-Alpha"))

    // 2. purept_list_torrents filters and redacts passkeys/SIDs
    let listRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"has_error\":true}}}"
      )
    )
    #expect(!listRaw.contains("leakpasskey222"))
    #expect(!listRaw.contains("secretname333"))
    #expect(!listRaw.contains("mysession999"))
    #expect(!listRaw.contains("0123456789abcdef0123456789abcdef"))
    #expect(listRaw.contains("tracker.beta.org"))

    // 3. purept_diagnose_errors matches TrackerErrorDictionary and redacts passkeys
    let diagRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_diagnose_errors\",\"arguments\":{\"locale\":\"en\"}}}"
      )
    )
    #expect(!diagRaw.contains("leakpasskey222"))
    #expect(!diagRaw.contains("mysession999"))
    #expect(diagRaw.contains("unregistered_torrent") || diagRaw.contains("Unregistered"))

    // 4. purept_find_reclaimable_seeds locks out H&R protected torrent and ranks satisfied seed
    let reclaimRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_find_reclaimable_seeds\",\"arguments\":{}}}"
      )
    )
    let reclaimResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(reclaimRaw.utf8)
    )
    let reclaimText = try #require(
      reclaimResp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?
        .stringValue
    )
    let reclaimReport = try JSONDecoder().decode(
      RedactedReclaimReport.self,
      from: Data(reclaimText.utf8)
    )
    #expect(reclaimReport.lockedHitAndRunCount == 1)
    #expect(reclaimReport.candidates.count == 1)
    #expect(reclaimReport.candidates[0].torrentID == "2222222222222222222222222222222222222222")
  }

  @Test("MCP guarded actions enforce cooldowns, turtle limits, and H&R pause blocking")
  func testMCPGuardedActionTools() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = makeSampleTorrents(now: now)
    let env = try makeFixtureEnvironment(
      allowExternalProtectedPause: false,
      torrents: torrents,
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    // 1. purept_reannounce rate-limits repeat calls within 60s
    let re1Raw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_reannounce\",\"arguments\":{\"errors_only\":true}}}"
      )
    )
    let re1Resp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(re1Raw.utf8))
    let re1Text = try #require(
      re1Resp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
    )
    let re1 = try JSONDecoder().decode(RedactedReannounceResult.self, from: Data(re1Text.utf8))
    #expect(re1.reannouncedIDs == ["2222222222222222222222222222222222222222"])
    #expect(re1.skippedCooldown.isEmpty)

    let re2Raw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_reannounce\",\"arguments\":{\"errors_only\":true}}}"
      )
    )
    let re2Resp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(re2Raw.utf8))
    let re2Text = try #require(
      re2Resp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
    )
    let re2 = try JSONDecoder().decode(RedactedReannounceResult.self, from: Data(re2Text.utf8))
    #expect(re2.reannouncedIDs.isEmpty)
    #expect(re2.skippedCooldown.count == 1)
    #expect(re2.skippedCooldown[0].retryAfterSeconds == 60)

    env.defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    await #expect(throws: PurePTStoreError.self) {
      try await env.service.pauseTorrents(pauseAll: true)
    }
    #expect(await env.backend.stoppedBatches.isEmpty)
    env.defaults.removeObject(forKey: AppPersistenceKeys.trackerProfiles)

    // 2. purept_pause_torrents blocks H&R protected torrent even with include_protected=true
    let pauseRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_pause_torrents\","
          + "\"arguments\":{\"pause_all\":true,\"include_protected\":true}}}"
      )
    )
    let pauseResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(pauseRaw.utf8))
    let pauseText = try #require(
      pauseResp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?
        .stringValue
    )
    let pauseResult = try JSONDecoder().decode(
      RedactedPauseResult.self,
      from: Data(pauseText.utf8)
    )
    #expect(pauseResult.pausedIDs == ["2222222222222222222222222222222222222222"])
    #expect(pauseResult.blockedProtectedTorrents.count == 1)
    #expect(
      pauseResult.blockedProtectedTorrents[0].torrentID
        == "1111111111111111111111111111111111111111"
    )
    #expect(!pauseResult.policyAllowsExternalProtectedPause)

    // When policy explicitly allows external protected pause AND include_protected=true, allow it
    try env.store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: .defaultPTRule,
        privateTorrentsOnly: true,
        allowExternalPauseOfProtected: true
      )
    )
    let pauseAllowed = try await env.service.pauseTorrents(
      torrentIDs: ["1111111111111111111111111111111111111111"],
      includeProtected: true
    )
    #expect(pauseAllowed.pausedIDs == ["1111111111111111111111111111111111111111"])
    #expect(pauseAllowed.blockedProtectedTorrents.isEmpty)

    // 3. purept_toggle_turtle_mode toggles cleanly and never touches DHT/PEX/LPD
    let turtleRaw = try #require(
      await env.mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_toggle_turtle_mode\","
          + "\"arguments\":{\"action\":\"enable\"}}}"
      )
    )
    let turtleResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(turtleRaw.utf8))
    let turtleText = try #require(
      turtleResp.result?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?
        .stringValue
    )
    let turtleResult = try JSONDecoder().decode(
      RedactedTurtleModeResult.self,
      from: Data(turtleText.utf8)
    )
    #expect(turtleResult.isEnabled)
    let updates = await env.backend.sessionUpdates
    #expect(updates.count == 1)
    #expect(updates[0] == SessionUpdate(altSpeedEnabled: true))
  }

  @Test("Turtle Mode rejects < 1 KB/s caps and CLI handles status, add, and errors cleanly")
  func testCLIAndPTSafeFailClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = makeSampleTorrents(now: now)
    let unsafeSession = SessionConfig(
      dhtEnabled: true,
      pexEnabled: true,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 0,
      altSpeedUp: 50
    )
    let env = try makeFixtureEnvironment(
      sessionConfig: unsafeSession,
      torrents: torrents,
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    // Invalid CLI flags return exit code 2
    let badUsage = await env.cli.run(arguments: ["bogus-cmd"])
    #expect(badUsage.exitCode == 2)

    // Turtle enable fails with exit code 1 when altSpeedDown < 1
    let badTurtle = await env.cli.run(arguments: ["turtle", "on", "--json"])
    #expect(badTurtle.exitCode == 1)
    #expect(badTurtle.stderr.contains("1 KB/s"))

    // status --json succeeds and redacts secrets
    let statusOut = await env.cli.run(arguments: ["status", "--json"])
    #expect(statusOut.exitCode == 0)
    let statusReport = try JSONDecoder().decode(
      RedactedStatusReport.self,
      from: Data(statusOut.stdout.utf8)
    )
    #expect(statusReport.errorTorrentCount == 1)
    #expect(statusReport.protectedHitAndRunCount == 1)
    #expect(!statusReport.isPTSafe)
    #expect(statusReport.unsafeProtocols == ["DHT", "PEX"])

    // Add magnet with passkey enforces PT Safe Mode automatically.
    let magnet =
      "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      + "&tr=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3Dmagnetsecret444"
    let addOK = await env.cli.run(arguments: ["add", magnet, "--label", "Movies", "--json"])
    #expect(addOK.exitCode == 0)
    #expect(!addOK.stdout.contains("magnetsecret444"))
    let addDecoded = try JSONDecoder().decode(
      RedactedAddTorrentResult.self,
      from: Data(addOK.stdout.utf8)
    )
    #expect(addDecoded.ptSafeModeVerified)

    // Fail-closed: if enforcePTSafeMode fails, add refuses to call backend.addTorrent.
    try await env.backend.setSession(SessionUpdate(dhtEnabled: true))
    await env.backend.setEnforcePTSafeSucceeds(false)
    let addBlocked = await env.cli.run(arguments: ["add", magnet, "--json"])
    #expect(addBlocked.exitCode == 1)
    #expect(addBlocked.stderr.contains("PT Safe Mode"))
    #expect(await env.backend.addedMagnets.count == 1)
  }

  @Test("WidgetStatusSnapshot and WidgetSnapshotStore redact secrets and round-trip atomically")
  func testWidgetSnapshotBuildAndStore() throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let torrents = makeSampleTorrents(now: now)
    let profile = ServerProfile(
      id: UUID(),
      name: "Box https://u:pw@tracker.org/announce?passkey=profileleak",
      host: "127.0.0.1",
      port: 9091
    )
    let stats = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 1024,
      pausedTorrentCount: 0,
      torrentCount: 2,
      uploadSpeed: 512_000
    )
    let config = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: true
    )

    let snapshot = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: stats,
      sessionConfig: config,
      torrents: torrents,
      hitAndRunPolicy: HitAndRunPolicy(),
      isConnected: true,
      now: now
    )
    #expect(!snapshot.serverName.contains("profileleak"))
    #expect(!snapshot.serverName.contains(":pw@"))
    #expect(snapshot.isPTSafe)
    #expect(snapshot.isTurtleModeEnabled)
    #expect(snapshot.errorTorrentCount == 1)
    #expect(snapshot.protectedHitAndRunCount == 1)
    #expect(snapshot.topHitAndRunTimers.count == 1)
    #expect(snapshot.topHitAndRunTimers[0].trackerHost == "tracker.alpha.org")
    #expect(!(snapshot.redactedErrorSummary ?? "").contains("leakpasskey222"))

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-widget-store-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    try store.save(snapshot)

    let loaded = try #require(try store.loadStrict())
    #expect(loaded == snapshot)

    try store.remove()
    #expect(store.load() == nil)
  }

  @Test("JSONValue.intValue safely rejects out-of-range Double(Int.max) without trapping")
  func testJSONValueIntValueBounds() {
    #expect(JSONValue.double(Double(Int.max)).intValue == nil)
    #expect(JSONValue.double(9_223_372_036_854_775_808.0).intValue == nil)
    #expect(JSONValue.double(42.0).intValue == 42)
    #expect(JSONValue.double(42.5).intValue == nil)
    #expect(JSONValue.double(.infinity).intValue == nil)
    #expect(JSONValue.double(.nan).intValue == nil)
  }

  @Test("findReclaimableSeeds flags verifying and pendingCompletion H&R cross-seed siblings")
  func testFindReclaimableSeedsProtectedVerifyingAndPartialSiblings() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let tenGiB: Int64 = 10 * 1_073_741_824
    let fiveGiB: Int64 = 5 * 1_073_741_824
    let candidateHash = String(repeating: "a", count: 40)
    let verifyingHash = String(repeating: "b", count: 40)
    let partialHash = String(repeating: "c", count: 40)
    let satisfiedHash = String(repeating: "d", count: 40)
    let publicHash = String(repeating: "e", count: 40)

    let completedCandidate = Torrent(
      id: TorrentID(candidateHash),
      transmissionID: 1,
      name: "Shared.Release.2160p",
      status: .seed,
      percentDone: 1.0,
      totalSize: tenGiB,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 3.0,
      uploadedEver: 30 * 1_073_741_824,
      downloadedEver: tenGiB,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: now.timeIntervalSince1970 - 60 * 86_400,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker-a.org/announce",
          host: "tracker-a.org",
          seederCount: 20
        )
      ],
      hashString: candidateHash,
      isPrivate: true,
      secondsSeeding: 200 * 3_600,
      doneDate: now.timeIntervalSince1970 - 59 * 86_400,
      activityDate: now.timeIntervalSince1970 - 45 * 86_400
    )

    let verifyingHNR = Torrent(
      id: TorrentID(verifyingHash),
      transmissionID: 2,
      name: "Shared.Release.2160p",
      status: .check,
      percentDone: 1.0,
      totalSize: tenGiB,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.1,
      uploadedEver: 1_073_741_824,
      downloadedEver: tenGiB,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: now.timeIntervalSince1970 - 3_600,
      trackerStats: [
        TrackerStat(
          id: 2,
          announce: "https://tracker-b.org/announce",
          host: "tracker-b.org",
          seederCount: 20
        )
      ],
      hashString: verifyingHash,
      isPrivate: true,
      secondsSeeding: 120,
      doneDate: now.timeIntervalSince1970 - 1_800,
      activityDate: now.timeIntervalSince1970 - 60
    )

    let partialHNR = Torrent(
      id: TorrentID(partialHash),
      transmissionID: 3,
      name: "Shared.Release.2160p",
      status: .download,
      percentDone: 0.5,
      totalSize: tenGiB,
      leftUntilDone: fiveGiB,
      rateDownload: 1_024,
      rateUpload: 0,
      uploadRatio: 0.0,
      uploadedEver: 0,
      downloadedEver: fiveGiB,
      eta: 500,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: now.timeIntervalSince1970 - 600,
      trackerStats: [
        TrackerStat(
          id: 3,
          announce: "https://tracker-c.org/announce",
          host: "tracker-c.org",
          seederCount: 20
        )
      ],
      hashString: partialHash,
      isPrivate: true,
      secondsSeeding: 0,
      doneDate: 0,
      activityDate: now.timeIntervalSince1970 - 10
    )

    // (a) Verifying H&R-protected sibling
    let verifyingEnv = try makeFixtureEnvironment(
      torrents: [completedCandidate, verifyingHNR],
      now: now
    )
    defer {
      CoreTestUserDefaults.cleanup(
        defaults: verifyingEnv.defaults,
        suiteName: verifyingEnv.suiteName
      )
    }
    let verifyingReport = try await verifyingEnv.service.findReclaimableSeeds()
    #expect(verifyingReport.candidates.count == 1)
    #expect(verifyingReport.candidates[0].torrentID == candidateHash)
    #expect(verifyingReport.candidates[0].crossSeedSiblingCount == 1)
    #expect(verifyingReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(verifyingReport.lockedHitAndRunCount == 0)
    #expect(verifyingReport.totalReclaimableBytes == 0)

    // (b) Incomplete .pendingCompletion H&R sibling
    let partialEnv = try makeFixtureEnvironment(
      torrents: [completedCandidate, partialHNR],
      now: now
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: partialEnv.defaults, suiteName: partialEnv.suiteName)
    }
    let partialReport = try await partialEnv.service.findReclaimableSeeds()
    #expect(partialReport.candidates.count == 1)
    #expect(partialReport.candidates[0].torrentID == candidateHash)
    #expect(partialReport.candidates[0].crossSeedSiblingCount == 1)
    #expect(partialReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(partialReport.lockedHitAndRunCount == 0)
    #expect(partialReport.totalReclaimableBytes == fiveGiB)

    // (c) Negative controls: satisfied verifying & incomplete public siblings stay false
    let satisfiedVerifying = Torrent(
      id: TorrentID(satisfiedHash),
      transmissionID: 4,
      name: "Shared.Release.2160p",
      status: .checkWait,
      percentDone: 1.0,
      totalSize: tenGiB,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.5,
      uploadedEver: 25 * 1_073_741_824,
      downloadedEver: tenGiB,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: now.timeIntervalSince1970 - 60 * 86_400,
      trackerStats: [
        TrackerStat(
          id: 4,
          announce: "https://tracker-d.org/announce",
          host: "tracker-d.org",
          seederCount: 20
        )
      ],
      hashString: satisfiedHash,
      isPrivate: true,
      secondsSeeding: 200 * 3_600,
      doneDate: now.timeIntervalSince1970 - 59 * 86_400,
      activityDate: now.timeIntervalSince1970 - 45 * 86_400
    )
    let incompletePublic = Torrent(
      id: TorrentID(publicHash),
      transmissionID: 5,
      name: "Shared.Release.2160p",
      status: .download,
      percentDone: 0.4,
      totalSize: tenGiB,
      leftUntilDone: 6 * 1_073_741_824,
      rateDownload: 512,
      rateUpload: 0,
      uploadRatio: 0.0,
      uploadedEver: 0,
      downloadedEver: 4 * 1_073_741_824,
      eta: 500,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: now.timeIntervalSince1970 - 600,
      trackerStats: [
        TrackerStat(
          id: 5,
          announce: "https://public.example.org/announce",
          host: "public.example.org",
          seederCount: 20
        )
      ],
      hashString: publicHash,
      isPrivate: false,
      secondsSeeding: 0,
      doneDate: 0,
      activityDate: now.timeIntervalSince1970 - 10
    )
    let controlEnv = try makeFixtureEnvironment(
      torrents: [completedCandidate, satisfiedVerifying, incompletePublic],
      now: now
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: controlEnv.defaults, suiteName: controlEnv.suiteName)
    }
    let controlReport = try await controlEnv.service.findReclaimableSeeds()
    #expect(controlReport.candidates.count == 1)
    #expect(!controlReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(controlReport.lockedHitAndRunCount == 0)
  }
}
