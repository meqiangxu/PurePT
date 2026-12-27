import Foundation
import PurePTCore
import Testing

private actor Issue274MockBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var sessionConfig: SessionConfig
  private var sessionStats: SessionStats
  private var torrents: [Torrent]
  private var nextAddIsDuplicate = false

  init(
    profile: ServerProfile,
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 120,
      altSpeedUp: 80
    ),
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
    BackendSessionSyncState(sessionID: "issue274-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
  }

  func clearSession() {}

  func setNextAddIsDuplicate(_ value: Bool) {
    nextAddIsDuplicate = value
  }

  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }

  func setSession(_ updates: SessionUpdate) async throws {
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
    return AddTorrentResult(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      transmissionID: 1,
      name: "File.Release passkey=fileleak123",
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isDuplicate: nextAddIsDuplicate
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
    return AddTorrentResult(
      id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      transmissionID: 2,
      name: "Magnet.Release sid=magnetleak456",
      hashString: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      isDuplicate: nextAddIsDuplicate
    )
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

private final class Issue274CredentialBox: CredentialStoring, @unchecked Sendable {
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

private final class LockedFrameQueue: @unchecked Sendable {
  private let lock = NSLock()
  private var frames: [MCPStdioLineResult]
  private var index = 0

  init(_ frames: [MCPStdioLineResult]) {
    self.frames = frames
  }

  func next() -> MCPStdioLineResult {
    lock.withLock {
      guard index < frames.count else { return .eof }
      defer { index += 1 }
      return frames[index]
    }
  }

  var consumedCount: Int {
    lock.withLock { index }
  }
}

private final class LockedLineRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []

  func append(_ line: String) {
    lock.withLock { items.append(line) }
  }

  var lines: [String] {
    lock.withLock { items }
  }
}

private final class LockedStringQueue: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String]
  private var index = 0

  init(_ items: [String]) {
    self.items = items
  }

  func next() -> String? {
    lock.withLock {
      guard index < items.count else { return nil }
      defer { index += 1 }
      return items[index]
    }
  }
}

private final class LockedByteCursor: @unchecked Sendable {
  private let lock = NSLock()
  private let bytes: [UInt8]
  private var index = 0

  init(_ bytes: [UInt8]) {
    self.bytes = bytes
  }

  func next() -> UInt8? {
    lock.withLock {
      guard index < bytes.count else { return nil }
      defer { index += 1 }
      return bytes[index]
    }
  }
}

@Suite("Issue #274 CLI, MCP Stdio & Quota Alert Coverage")
struct Issue274CLIMCPQuotaCoverageTests {
  private let baseNow = Date(timeIntervalSince1970: 1_760_000_000)

  private func makeEnvironment(
    scope: String,
    profiles: [ServerProfile]? = nil,
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 120,
      altSpeedUp: 80
    ),
    torrents: [Torrent] = [],
    maxBatchSize: Int = 100
  ) throws -> (
    store: PurePTStore,
    defaults: UserDefaults,
    suiteName: String,
    backend: Issue274MockBackend,
    service: PurePTAutomationService,
    cli: PurePTCLIRunner,
    mcp: PurePTMCPServer
  ) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue274CredentialBox())
    let activeProfiles =
      profiles ?? [
        ServerProfile(
          id: UUID(),
          name: "Box?passkey=srvleak777",
          host: "seedbox.example.com",
          port: 9091,
          rpcPath: "/transmission/rpc",
          useHTTPS: true,
          username: "ptuser",
          password: "secret-rpc-password-888",
          engine: .transmission
        )
      ]
    for profile in activeProfiles {
      try store.upsertProfile(profile, credentialUpdate: .set)
    }
    if let first = activeProfiles.first {
      store.setSelectedProfileID(first.id)
    }
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(isEnabled: true, defaultRule: .defaultPTRule, privateTorrentsOnly: true)
    )
    let stats = SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
      pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
      torrentCount: torrents.count,
      uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
    )
    let backendProfile =
      activeProfiles.first
      ?? ServerProfile(name: "Empty", host: "127.0.0.1", port: 9091, engine: .transmission)
    let backend = Issue274MockBackend(
      profile: backendProfile,
      sessionConfig: sessionConfig,
      sessionStats: stats,
      torrents: torrents
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend },
      rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60, maxBatchSize: maxBatchSize),
      nowProvider: { self.baseNow }
    )
    return (
      store,
      defaults,
      suiteName,
      backend,
      service,
      PurePTCLIRunner(service: service),
      PurePTMCPServer(service: service)
    )
  }

  private func makeTorrent(
    id: String,
    name: String,
    status: TorrentStatus = .seed,
    error: Int = 0,
    errorString: String = "",
    uploadedEver: Int64 = 1_000_000_000,
    downloadedEver: Int64 = 1_000_000_000,
    secondsSeeding: Int64 = 3600,
    trackerStats: [TrackerStat] = [],
    isPrivate: Bool = true
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 10_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 1024,
      uploadRatio: downloadedEver > 0 ? Double(uploadedEver) / Double(downloadedEver) : 0,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: baseNow.timeIntervalSince1970 - 3600,
      trackerStats: trackerStats,
      labels: [],
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding,
      doneDate: baseNow.timeIntervalSince1970 - 3600,
      activityDate: baseNow.timeIntervalSince1970
    )
  }

  @Test("PurePTCLIParser.parseErrors handles valid flags, help, and rejects bad inputs")
  func testParseErrors() throws {
    #expect(try PurePTCLIParser.parse(["errors"]) == .errors(server: nil, json: false))
    #expect(
      try PurePTCLIParser.parse(["errors", "--server", "Alpha", "--json"])
        == .errors(server: "Alpha", json: true)
    )
    #expect(
      try PurePTCLIParser.parse(["errors", "--server=--weird"])
        == .errors(server: "--weird", json: false)
    )
    #expect(try PurePTCLIParser.parse(["errors", "-h"]) == .help)
    #expect(try PurePTCLIParser.parse(["errors", "--help"]) == .help)

    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["errors", "--unknown"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["errors", "--", "extra"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["errors", "--server"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["errors", "--server", "   "])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["errors", "--server", "--json"])
    }
  }

  @Test("PurePTCLIParser.parseReannounce handles errors flag, IDs, end-of-options, and errors")
  func testParseReannounce() throws {
    #expect(
      try PurePTCLIParser.parse(["reannounce", "--errors"])
        == .reannounce(errorsOnly: true, torrentIDs: [], server: nil, json: false)
    )
    #expect(
      try PurePTCLIParser.parse([
        "reannounce", "abc", "def", "--server=Primary", "--json",
      ])
        == .reannounce(
          errorsOnly: false,
          torrentIDs: ["abc", "def"],
          server: "Primary",
          json: true
        )
    )
    #expect(
      try PurePTCLIParser.parse(["reannounce", "--errors", "--", "-dash-id"])
        == .reannounce(errorsOnly: true, torrentIDs: ["-dash-id"], server: nil, json: false)
    )
    #expect(try PurePTCLIParser.parse(["reannounce", "-h"]) == .help)

    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["reannounce"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["reannounce", "--unknown", "abc"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["reannounce", "--server="])
    }
  }

  @Test("All 6 plain-text PurePTCLIRunner formatters render accurately and redact secrets")
  func testAllPlainTextFormattersAndRedaction() async throws {
    let emptyEnv = try makeEnvironment(scope: "cli-empty", profiles: [])
    defer {
      CoreTestUserDefaults.cleanup(defaults: emptyEnv.defaults, suiteName: emptyEnv.suiteName)
    }

    let emptyServers = await emptyEnv.cli.run(arguments: ["servers"])
    #expect(emptyServers.exitCode == 0)
    #expect(emptyServers.stdout.contains("Local Mac [TR]"))

    let helpOut = await emptyEnv.cli.run(arguments: ["help"])
    #expect(helpOut.exitCode == 0)
    #expect(helpOut.stdout.contains("Usage: purept"))

    let versionOut = await emptyEnv.cli.run(arguments: ["--version"])
    #expect(versionOut.exitCode == 0)
    #expect(versionOut.stdout.hasPrefix("purept "))

    // Rich fixture with unsafe session, H&R timers (with & without tracker host), and errors.
    let profileA = ServerProfile(
      id: UUID(),
      name: "Alpha passkey=srvpass111",
      host: "alpha.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      password: "rpc-secret-password-222",
      engine: .transmission
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Beta sid=qbtleak333",
      host: "beta.example.com",
      port: 8080,
      rpcPath: "/",
      useHTTPS: false,
      engine: .qbittorrent
    )
    let errTracker = TrackerStat(
      id: 0,
      announce: "https://user:pw@tracker.err.org/announce?passkey=errpass444",
      host: "tracker.err.org",
      tier: 0,
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Unregistered torrent sid=sidleak555 passkey=errpass444",
      hasAnnounced: true
    )
    let okTracker = TrackerStat(
      id: 0,
      announce: "https://tracker.ok.org/announce?passkey=okpass666",
      host: "tracker.ok.org",
      tier: 0,
      lastAnnounceSucceeded: true,
      hasAnnounced: true
    )
    let id1 = "1111111111111111111111111111111111111111"
    let id2 = "2222222222222222222222222222222222222222"
    let t1 = makeTorrent(
      id: id1,
      name: "HNR.WithTracker passkey=nameleak777",
      uploadedEver: 200_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [okTracker]
    )
    let t2 = makeTorrent(
      id: id2,
      name: "HNR.NoTracker",
      error: 2,
      errorString: "Unregistered torrent Authorization: Bearer bearleak888 passkey=errpass444",
      uploadedEver: 200_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [errTracker]
    )
    let unsafeSession = SessionConfig(
      dhtEnabled: true,
      pexEnabled: true,
      lpdEnabled: false,
      altSpeedEnabled: true,
      altSpeedDown: 250,
      altSpeedUp: 100
    )

    let env = try makeEnvironment(
      scope: "cli-formatters",
      profiles: [profileA, profileB],
      sessionConfig: unsafeSession,
      torrents: [t1, t2],
      maxBatchSize: 1
    )
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let secretNeedles = [
      "srvpass111",
      "rpc-secret-password-222",
      "qbtleak333",
      "errpass444",
      "sidleak555",
      "okpass666",
      "nameleak777",
      "bearleak888",
      "fileleak123",
      "magnetleak456",
      "addleak999",
    ]
    func assertNoSecrets(_ text: String) {
      for secret in secretNeedles {
        #expect(!text.contains(secret), "Leaked secret '\(secret)' in:\n\(text)")
      }
    }

    // 1. formatServers
    let serversOut = await env.cli.run(arguments: ["servers"])
    #expect(serversOut.exitCode == 0)
    #expect(serversOut.stdout.contains("* Alpha"))
    #expect(serversOut.stdout.contains("[TR]"))
    #expect(serversOut.stdout.contains("  Beta"))
    #expect(serversOut.stdout.contains("[qB]"))
    assertNoSecrets(serversOut.stdout)

    // 2. formatStatus (unsafe + Turtle On + H&R timers)
    let statusOut = await env.cli.run(arguments: ["status"])
    #expect(statusOut.exitCode == 0)
    #expect(statusOut.stdout.contains("UNSAFE (DHT, PEX)"))
    #expect(statusOut.stdout.contains("Turtle On (↓ 250 KB/s · ↑ 100 KB/s)"))
    #expect(statusOut.stdout.contains("H&R Timers:"))
    #expect(statusOut.stdout.contains("[tracker.ok.org]"))
    assertNoSecrets(statusOut.stdout)

    // 3. formatErrors (errored torrent with title, message, recommendedAction)
    let errorsOut = await env.cli.run(arguments: ["errors"])
    #expect(errorsOut.exitCode == 0)
    #expect(errorsOut.stdout.contains("1 errored torrent(s)"))
    #expect(errorsOut.stdout.contains("Message:"))
    #expect(errorsOut.stdout.contains(id2))
    assertNoSecrets(errorsOut.stdout)

    // 4. formatTurtle (disable then verify status text says Turtle Off)
    let turtleOff = await env.cli.run(arguments: ["turtle", "off"])
    #expect(turtleOff.exitCode == 0)
    #expect(turtleOff.stdout.contains("Turtle Mode disabled"))
    #expect(turtleOff.stdout.contains("↓ 250 KB/s · ↑ 100 KB/s"))
    assertNoSecrets(turtleOff.stdout)

    let turtleOn = await env.cli.run(arguments: ["turtle", "on"])
    #expect(turtleOn.exitCode == 0)
    #expect(turtleOn.stdout.contains("Turtle Mode enabled"))

    // 5. formatAdd (started, paused, duplicate)
    let magnet =
      "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      + "&tr=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3Daddleak999"
    let addStarted = await env.cli.run(arguments: ["add", magnet])
    #expect(addStarted.exitCode == 0)
    #expect(addStarted.stdout.contains("(started)"))
    #expect(!addStarted.stdout.contains("(duplicate)"))
    assertNoSecrets(addStarted.stdout)

    await env.backend.setNextAddIsDuplicate(true)
    let addPausedDup = await env.cli.run(arguments: ["add", magnet, "--paused"])
    #expect(addPausedDup.exitCode == 0)
    #expect(addPausedDup.stdout.contains("(paused) (duplicate)"))
    assertNoSecrets(addPausedDup.stdout)

    // 6. formatReannounce (reannounced + missing + truncated, then cooldown)
    let reOut = await env.cli.run(arguments: ["reannounce", id1, id2, "missing-id"])
    #expect(reOut.exitCode == 0)
    #expect(reOut.stdout.contains("Re-announced 1 torrent(s)"))
    #expect(reOut.stdout.contains("1 missing"))
    #expect(reOut.stdout.contains("1 truncated"))
    assertNoSecrets(reOut.stdout)

    let reCooldown = await env.cli.run(arguments: ["reannounce", id1])
    #expect(reCooldown.exitCode == 0)
    #expect(reCooldown.stdout.contains("Re-announced 0 torrent(s)"))
    #expect(reCooldown.stdout.contains("skipped 1 on cooldown"))
    assertNoSecrets(reCooldown.stdout)

    // Clean environment: formatErrors with 0 errors and formatStatus PT Safe + Turtle Off
    let cleanEnv = try makeEnvironment(scope: "cli-clean")
    defer {
      CoreTestUserDefaults.cleanup(defaults: cleanEnv.defaults, suiteName: cleanEnv.suiteName)
    }
    let noErrors = await cleanEnv.cli.run(arguments: ["errors"])
    #expect(noErrors.exitCode == 0)
    #expect(noErrors.stdout.contains("No errored torrents on"))

    let cleanStatus = await cleanEnv.cli.run(arguments: ["status"])
    #expect(cleanStatus.exitCode == 0)
    #expect(cleanStatus.stdout.contains("PT Safe · Turtle Off"))
    #expect(!cleanStatus.stdout.contains("H&R Timers:"))

    // Plain-text error redacts secrets
    let badUsage = await cleanEnv.cli.run(
      arguments: ["bogus?passkey=srvpass111"]
    )
    #expect(badUsage.exitCode == 2)
    #expect(badUsage.stderr.hasPrefix("error: "))
    #expect(!badUsage.stderr.contains("srvpass111"))
  }

  @Test("PurePTMCPServer.runBoundedStdioLoop handles frames, errors, and stops on EOF")
  func testMCPBoundedStdioLoopAndReadBoundedLine() async throws {
    let env = try makeEnvironment(scope: "mcp-loop")
    defer { CoreTestUserDefaults.cleanup(defaults: env.defaults, suiteName: env.suiteName) }

    let frames = LockedFrameQueue([
      .line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"),
      .line("   "),
      .line("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"),
      .oversized,
      .invalidUTF8,
      .line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}"),
      .eof,
      .line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}"),
    ])
    let output = LockedLineRecorder()

    await env.mcp.runBoundedStdioLoop(
      readNext: { frames.next() },
      writeLine: { output.append($0) }
    )

    // Stopped immediately at .eof without reading trailing frame id=3.
    #expect(frames.consumedCount == 7)
    #expect(output.lines.count == 4)

    let r0 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(output.lines[0].utf8))
    #expect(r0.id == .int(1))
    #expect(r0.error == nil)

    let r1 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(output.lines[1].utf8))
    #expect(r1.error?.code == MCPJSONRPCError.invalidRequestCode)

    let r2 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(output.lines[2].utf8))
    #expect(r2.error?.code == MCPJSONRPCError.parseFailureCode)

    let r3 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(output.lines[3].utf8))
    #expect(r3.id == .int(2))
    #expect(r3.result?.objectValue?["tools"]?.arrayValue?.count == 7)

    // Also cover runStdioLoop.
    let stringQueue = LockedStringQueue([
      "{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"ping\"}",
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    ])
    let stringOutput = LockedLineRecorder()
    await env.mcp.runStdioLoop(
      readLine: { stringQueue.next() },
      writeLine: { stringOutput.append($0) }
    )
    #expect(stringOutput.lines.count == 1)
    let sr = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(stringOutput.lines[0].utf8)
    )
    #expect(sr.id == .string("s1"))

    // Verify readBoundedLine CRLF stripping, oversized discard, invalid UTF-8, and EOF.
    let crlfCursor = LockedByteCursor(Array("hello\r\n".utf8))
    #expect(
      PurePTMCPServer.readBoundedLine(maxBytes: 16, readByte: { crlfCursor.next() })
        == .line("hello"))

    let oversizedCursor = LockedByteCursor(Array("123456789\nok".utf8))
    #expect(
      PurePTMCPServer.readBoundedLine(maxBytes: 4, readByte: { oversizedCursor.next() })
        == .oversized
    )
    #expect(
      PurePTMCPServer.readBoundedLine(maxBytes: 4, readByte: { oversizedCursor.next() })
        == .line("ok")
    )

    let invalidUTF8Cursor = LockedByteCursor([0xFF, 0xFE, 0x0A])
    #expect(
      PurePTMCPServer.readBoundedLine(maxBytes: 16, readByte: { invalidUTF8Cursor.next() })
        == .invalidUTF8
    )

    let emptyCursor = LockedByteCursor([])
    #expect(PurePTMCPServer.readBoundedLine(maxBytes: 16, readByte: { emptyCursor.next() }) == .eof)
  }

  @Test("TrackerQuotaAlertPolicy decoding, sanitization, and evaluator severities/sorting")
  func testTrackerQuotaAlertPolicyDecodingAndEvaluation() throws {
    // Omitted keys fall back to defaults.
    let minimal = try JSONDecoder().decode(TrackerQuotaAlertPolicy.self, from: Data("{}".utf8))
    #expect(!minimal.isEnabled)
    #expect(
      minimal.minTrackerWeightedRatio == TrackerQuotaAlertPolicy.defaultMinTrackerWeightedRatio)
    #expect(
      minimal.minTrackerDownloadedBytesForRatioAlert
        == TrackerQuotaAlertPolicy.defaultMinTrackerDownloadedBytes
    )
    #expect(
      minimal.maxTorrentDownloadWithoutUploadBytes
        == TrackerQuotaAlertPolicy.defaultMaxTorrentDownloadWithoutUploadBytes
    )

    // Explicit nulls disable optional thresholds.
    let nullsJSON = Data(
      """
      {
        "isEnabled": true,
        "minTrackerWeightedRatio": null,
        "minTrackerDownloadedBytesForRatioAlert": -50,
        "maxTorrentDownloadWithoutUploadBytes": null
      }
      """.utf8
    )
    let nullsDecoded = try JSONDecoder().decode(TrackerQuotaAlertPolicy.self, from: nullsJSON)
    #expect(nullsDecoded.isEnabled)
    #expect(nullsDecoded.minTrackerWeightedRatio == nil)
    #expect(nullsDecoded.minTrackerDownloadedBytesForRatioAlert == 0)
    #expect(nullsDecoded.maxTorrentDownloadWithoutUploadBytes == nil)

    // Both thresholds nil -> evaluator returns empty.
    #expect(
      TrackerQuotaAlertEvaluator.evaluate(
        snapshot: SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: []),
        torrents: [],
        policy: nullsDecoded
      ).isEmpty
    )

    // didSet sanitizes invalid/huge values.
    var mutable = TrackerQuotaAlertPolicy(isEnabled: true)
    mutable.minTrackerWeightedRatio = 999_999.0
    #expect(mutable.minTrackerWeightedRatio == TrackerQuotaAlertPolicy.maxAllowedRatioThreshold)
    mutable.minTrackerWeightedRatio = -1.0
    #expect(mutable.minTrackerWeightedRatio == nil)
    mutable.minTrackerWeightedRatio = .infinity
    #expect(mutable.minTrackerWeightedRatio == nil)
    mutable.minTrackerDownloadedBytesForRatioAlert = -10
    #expect(mutable.minTrackerDownloadedBytesForRatioAlert == 0)
    mutable.minTrackerDownloadedBytesForRatioAlert = Int64.max
    #expect(
      mutable.minTrackerDownloadedBytesForRatioAlert == TrackerQuotaAlertPolicy.maxAllowedByteBudget
    )
    mutable.maxTorrentDownloadWithoutUploadBytes = 0
    #expect(mutable.maxTorrentDownloadWithoutUploadBytes == nil)
    mutable.maxTorrentDownloadWithoutUploadBytes = Int64.max
    #expect(
      mutable.maxTorrentDownloadWithoutUploadBytes == TrackerQuotaAlertPolicy.maxAllowedByteBudget
    )

    // Evaluator: warning vs critical severities, deterministic sorting, and redaction.
    let tWarnRatio = makeTorrent(
      id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "WarnRatio",
      uploadedEver: 600_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://warn.example.org/announce?passkey=rleak111",
          host: "warn.example.org",
          tier: 0
        )
      ]
    )
    let tCritRatioB = makeTorrent(
      id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "CritRatioB",
      uploadedEver: 200_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://zcrit.example.org/announce",
          host: "zcrit.example.org",
          tier: 0
        )
      ]
    )
    let tCritRatioA = makeTorrent(
      id: "cccccccccccccccccccccccccccccccccccccccc",
      name: "CritRatioA",
      uploadedEver: 200_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://acrit.example.org/announce",
          host: "acrit.example.org",
          tier: 0
        )
      ]
    )
    let tZeroWarn = makeTorrent(
      id: "dddddddddddddddddddddddddddddddddddddddd",
      name: "ZeroWarn passkey=zleak222",
      uploadedEver: 0,
      downloadedEver: 1_500_000_000
    )
    let tZeroCrit = makeTorrent(
      id: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      name: "ZeroCrit sid=zleak333",
      uploadedEver: 0,
      downloadedEver: 3_000_000_000
    )
    let tTinyUpload = makeTorrent(
      id: "ffffffffffffffffffffffffffffffffffffffff",
      name: "TinyUpload",
      uploadedEver: 1,
      downloadedEver: 5_000_000_000
    )

    let torrents = [tWarnRatio, tCritRatioB, tCritRatioA, tZeroWarn, tZeroCrit, tTinyUpload]
    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: torrents)
    let policy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 500_000_000,
      maxTorrentDownloadWithoutUploadBytes: 1_000_000_000
    )

    let alerts = L10n.withLanguageMode(.english) {
      TrackerQuotaAlertEvaluator.evaluate(snapshot: snapshot, torrents: torrents, policy: policy)
    }
    #expect(alerts.count == 5)
    #expect(alerts[0].id == "low-ratio:acrit.example.org")
    #expect(alerts[0].severity == .critical)
    #expect(alerts[1].id == "low-ratio:zcrit.example.org")
    #expect(alerts[1].severity == .critical)
    #expect(alerts[2].id == "low-ratio:warn.example.org")
    #expect(alerts[2].severity == .warning)
    #expect(alerts[3].id == "dl-no-ul:\(tZeroCrit.stableIdentityKey)")
    #expect(alerts[3].severity == .critical)
    #expect(!alerts[3].title.contains("zleak333"))
    #expect(alerts[4].id == "dl-no-ul:\(tZeroWarn.stableIdentityKey)")
    #expect(alerts[4].severity == .warning)
    #expect(!alerts[4].title.contains("zleak222"))
  }
}
