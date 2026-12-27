import Foundation
import PurePTCore
import Testing

private final class Issue253QBitTransport: RPCTransport, @unchecked Sendable {
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let isJSON = url.path.hasSuffix("/app/preferences")
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: isJSON ? ["Content-Type": "application/json"] : nil
      )
    )
    if url.path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), response)
    }
    if url.path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht": false,
          "pex": false,
          "lsd": false,
          "save_path": "/downloads"
        }
        """
      return (Data(prefs.utf8), response)
    }
    if url.path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), response)
    }
    return (Data("Ok.".utf8), response)
  }
}

private actor Issue253RawNameBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind = .transmission
  private var profile: ServerProfile
  private let returnedName: String
  private let sessionConfig: SessionConfig
  private let failLabelAssignment: Bool

  init(
    profile: ServerProfile,
    returnedName: String,
    sessionConfig: SessionConfig = SessionConfig(
      rpcVersion: 16,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    failLabelAssignment: Bool = false
  ) {
    self.profile = profile
    self.returnedName = returnedName
    self.sessionConfig = sessionConfig
    self.failLabelAssignment = failLabelAssignment
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue-253", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
  }

  func clearSession() {}
  func getSession() async throws -> SessionConfig { sessionConfig }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { sessionConfig }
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
    FreeSpaceResult(path: path, sizeBytes: 1_000_000)
  }
  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] { [] }
  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool,
    timeout: TimeInterval
  ) async throws -> [Torrent] { [] }
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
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
    throw TransmissionRPCError.invalidArgument("unused")
  }
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    AddTorrentResult(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      transmissionID: 1,
      name: returnedName,
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isDuplicate: false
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
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    if failLabelAssignment {
      throw TransmissionRPCError.rpcError(result: "labels rejected")
    }
  }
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

private final class Issue253CredentialStore: CredentialStoring, @unchecked Sendable {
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

@Suite("Issue #253 Passkey Redaction")
struct Issue253PasskeyRedactionTests {
  private static let passkey = "0123456789abcdef0123456789abcdef"

  private static func makeQBitProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000253") ?? UUID(),
      name: "qBit-253",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
  }

  private static func makeTransmissionProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000254") ?? UUID(),
      name: "TR-253",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .transmission
    )
  }

  @Test("QBittorrentBackend.addTorrent redacts path, query, and userinfo passkeys in result name")
  func qbitAddTorrentRedactsHTTPPasskeys() async throws {
    let backend = QBittorrentBackend(
      profile: Self.makeQBitProfile(),
      transport: Issue253QBitTransport()
    )

    let pathURL = "https://tracker.example/download/\(Self.passkey)/1.torrent"
    let pathResult = try await backend.addTorrent(
      filenameOrMagnet: pathURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!pathResult.name.contains(Self.passkey))
    #expect(pathResult.name == "https://tracker.example/download/REDACTED/1.torrent")

    let httpURL = "http://tracker.example/dl/\(Self.passkey)/file.torrent"
    let httpResult = try await backend.addTorrent(
      filenameOrMagnet: httpURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!httpResult.name.contains(Self.passkey))
    #expect(httpResult.name == "http://tracker.example/dl/REDACTED/file.torrent")

    let queryURL = "https://tracker.example/download.php?id=12345&passkey=\(Self.passkey)"
    let queryResult = try await backend.addTorrent(
      filenameOrMagnet: queryURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!queryResult.name.contains(Self.passkey))
    #expect(queryResult.name.contains("id=12345"))
    #expect(queryResult.name.contains("passkey=REDACTED"))

    let userinfoURL =
      "https://alice:secretpw@tracker.example/download/\(Self.passkey)/1.torrent"
    let userinfoResult = try await backend.addTorrent(
      filenameOrMagnet: userinfoURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!userinfoResult.name.contains("secretpw"))
    #expect(!userinfoResult.name.contains(Self.passkey))
    #expect(
      userinfoResult.name == "https://REDACTED:REDACTED@tracker.example/download/REDACTED/1.torrent"
    )

    let spacedURL = "https://tracker.example/download/\(Self.passkey)/My Torrent.torrent"
    let spacedResult = try await backend.addTorrent(
      filenameOrMagnet: spacedURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!spacedResult.name.contains(Self.passkey))
    #expect(spacedResult.name == "https://tracker.example/download/REDACTED/My%20Torrent.torrent")

    let magnetWithURLName =
      "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      + "&dn=https%3A%2F%2Ftracker.example%2Fdownload%2F\(Self.passkey)%2F1.torrent"
    let magnetURLNameResult = try await backend.addTorrent(
      filenameOrMagnet: magnetWithURLName,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!magnetURLNameResult.name.contains(Self.passkey))
    #expect(magnetURLNameResult.name == "https://tracker.example/download/REDACTED/1.torrent")

    let magnetWithSpacedURLName =
      "magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc"
      + "&dn=https%3A%2F%2Ftracker.example%2Fdownload%2F\(Self.passkey)%2FMy%20Torrent.torrent"
    let magnetSpacedURLNameResult = try await backend.addTorrent(
      filenameOrMagnet: magnetWithSpacedURLName,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!magnetSpacedURLNameResult.name.contains(Self.passkey))
    #expect(
      magnetSpacedURLNameResult.name
        == "https://tracker.example/download/REDACTED/My%20Torrent.torrent"
    )

    let magnetWithTitle =
      "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      + "&dn=Normal.Release.2026"
      + "&tr=https%3A%2F%2Ftracker.example%2F\(Self.passkey)%2Fannounce"
    let magnetTitleResult = try await backend.addTorrent(
      filenameOrMagnet: magnetWithTitle,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(magnetTitleResult.name == "Normal.Release.2026")
    #expect(!magnetTitleResult.name.contains(Self.passkey))
  }

  @Test("QBittorrentBackend and automation service redact newline-separated multi-URL payloads")
  func multiURLNewlinePayloadsRedactEachLineIndependently() async throws {
    let secondKey = "fedcba9876543210fedcba9876543210"
    let magnetLine =
      "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      + "&tr=https%3A%2F%2Ftracker.example%2F\(secondKey)%2Fannounce"

    let lfPayload = [
      "https://tracker.example/download.php?id=1",
      "https://tracker.example/download.php?passkey=\(secondKey)",
      "https://tracker.example/download/\(secondKey)/2.torrent",
      "https://tracker.example/\(secondKey)/tracker.php",
      "https://alice:secretpw@tracker.example/download/\(Self.passkey)/1.torrent",
      magnetLine,
    ].joined(separator: "\n")

    let crlfPayload = lfPayload.replacingOccurrences(of: "\n", with: "\r\n")

    let qbitProfile = Self.makeQBitProfile()
    let qbitBackend = QBittorrentBackend(
      profile: qbitProfile,
      transport: Issue253QBitTransport()
    )

    for (payload, separator) in [(lfPayload, "\n"), (crlfPayload, "\r\n")] {
      let result = try await qbitBackend.addTorrent(
        filenameOrMagnet: payload,
        downloadDir: nil,
        paused: true,
        labels: []
      )
      #expect(!result.name.contains(Self.passkey))
      #expect(!result.name.contains(secondKey))
      #expect(!result.name.contains("secretpw"))
      #expect(!result.name.contains("%0A"))
      #expect(!result.name.contains("%0D"))
      #expect(!result.name.contains("%3D"))
      let lines = result.name.components(separatedBy: separator)
      #expect(lines.count == 6)
      #expect(lines[0] == "https://tracker.example/download.php?id=1")
      #expect(lines[1] == "https://tracker.example/download.php?passkey=REDACTED")
      #expect(lines[2] == "https://tracker.example/download/REDACTED/2.torrent")
      #expect(lines[3] == "https://tracker.example/REDACTED/tracker.php")
      #expect(lines[4] == "https://REDACTED:REDACTED@tracker.example/download/REDACTED/1.torrent")
      #expect(!lines[5].contains(secondKey))
      #expect(lines[5].contains("REDACTED"))
    }

    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue253-multi-url")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let trProfile = Self.makeTransmissionProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(trProfile, credentialUpdate: .set)
    store.setSelectedProfileID(trProfile.id)

    let rawBackend = Issue253RawNameBackend(profile: trProfile, returnedName: crlfPayload)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in rawBackend }
    )

    let added = try await service.addTorrent(source: crlfPayload)
    #expect(!added.torrentName.contains(Self.passkey))
    #expect(!added.torrentName.contains(secondKey))
    #expect(!added.torrentName.contains("secretpw"))
    #expect(!added.torrentName.contains("%0A"))
    #expect(!added.torrentName.contains("%0D"))
    #expect(added.torrentName.contains("passkey=REDACTED"))
    #expect(added.torrentName.contains("download/REDACTED/2.torrent"))
    #expect(added.torrentName.contains("/REDACTED/tracker.php"))

    let json = try PurePTAutomationService.encodeRedactedJSON(added)
    #expect(!json.contains(Self.passkey))
    #expect(!json.contains(secondKey))
    #expect(!json.contains("secretpw"))
  }

  @Test("PurePTAutomationService redacts percent-decoded HTTP URL and encoded magnet dn URL")
  func automationServiceRedactsPercentDecodedSourceName() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
      scope: "issue253-decoded-source"
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeTransmissionProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let encodedSource = "https://tracker.example/download/\(Self.passkey)/My%20Torrent.torrent"
    let decodedReturnedName = "https://tracker.example/download/\(Self.passkey)/My Torrent.torrent"
    let decodedBackend = Issue253RawNameBackend(
      profile: profile,
      returnedName: decodedReturnedName
    )
    let decodedService = PurePTAutomationService(
      store: store,
      backendFactory: { _ in decodedBackend }
    )
    let decodedResult = try await decodedService.addTorrent(source: encodedSource)
    #expect(!decodedResult.torrentName.contains(Self.passkey))
    #expect(
      decodedResult.torrentName == "https://tracker.example/download/REDACTED/My%20Torrent.torrent"
    )

    let magnetSource =
      "magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc"
      + "&dn=https%3A%2F%2Ftracker.example%2Fdownload%2F\(Self.passkey)%2FMy%20Torrent.torrent"
    let magnetBackend = Issue253RawNameBackend(
      profile: profile,
      returnedName: decodedReturnedName
    )
    let magnetService = PurePTAutomationService(
      store: store,
      backendFactory: { _ in magnetBackend }
    )
    let magnetResult = try await magnetService.addTorrent(source: magnetSource)
    #expect(!magnetResult.torrentName.contains(Self.passkey))
    #expect(
      magnetResult.torrentName == "https://tracker.example/download/REDACTED/My%20Torrent.torrent"
    )
  }

  @Test("purept add against qBittorrent redacts path-based passkey in result and JSON output")
  func cliAddQBitRedactsPathPasskey() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue253-qbit-cli")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeQBitProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let backend = QBittorrentBackend(profile: profile, transport: Issue253QBitTransport())
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend }
    )
    let cli = PurePTCLIRunner(service: service)

    let url = "https://tracker.example/download/\(Self.passkey)/1.torrent"
    let output = await cli.run(arguments: ["add", url, "--json"])
    #expect(output.exitCode == 0)
    #expect(!output.stdout.contains(Self.passkey))
    #expect(!output.stderr.contains(Self.passkey))

    let decoded = try JSONDecoder().decode(
      RedactedAddTorrentResult.self,
      from: Data(output.stdout.utf8)
    )
    #expect(decoded.torrentName == "https://tracker.example/download/REDACTED/1.torrent")
  }

  @Test("PurePTAutomationService.addTorrent redacts raw HTTP URL returned by backend")
  func automationServiceRedactsBackendReturnedHTTPURL() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue253-service-raw")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeTransmissionProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let url = "https://tracker.example/download/\(Self.passkey)/1.torrent"
    let backend = Issue253RawNameBackend(profile: profile, returnedName: url)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend }
    )

    let result = try await service.addTorrent(source: url)
    #expect(!result.torrentName.contains(Self.passkey))
    #expect(result.torrentName == "https://tracker.example/download/REDACTED/1.torrent")

    let json = try PurePTAutomationService.encodeRedactedJSON(result)
    #expect(!json.contains(Self.passkey))
  }

  @Test("PurePTAutomationService.addTorrent redacts URL in labelAssignmentFailed error")
  func automationServiceRedactsLabelAssignmentError() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue253-label-err")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeTransmissionProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let url = "https://tracker.example/download/\(Self.passkey)/1.torrent"
    let backend = Issue253RawNameBackend(
      profile: profile,
      returnedName: url,
      failLabelAssignment: true
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend }
    )

    do {
      _ = try await service.addTorrent(source: url, labels: ["Movies"])
      Issue.record("Expected labelAssignmentFailed error")
    } catch let error as PurePTAutomationError {
      let description = error.errorDescription ?? String(describing: error)
      #expect(!description.contains(Self.passkey))
      #expect(description.contains("REDACTED"))
    }
  }

  @Test("PurePTAutomationService preserves normal display name starting with https://")
  func automationServicePreservesSpacedTitleStartingWithHTTPS() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
      scope: "issue253-spaced-title"
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeTransmissionProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue253CredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let source = "https://tracker.example/download/\(Self.passkey)/1.torrent"
    let title = "https://example.org Documentary 2026 1080p"
    let backend = Issue253RawNameBackend(profile: profile, returnedName: title)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend }
    )

    let result = try await service.addTorrent(source: source)
    #expect(result.torrentName == title)
  }

  @Test("SensitiveTextRedactor redacts /<passkey>/tracker.php across Rules 2, 3, and 4")
  func redactTrackerPHPPathRules() {
    // Rule 2: segment after /tracker.php/
    let rule2 = "Tracker error: https://tracker.example/tracker.php/\(Self.passkey) timeout"
    let redactedRule2 = SensitiveTextRedactor.redactSensitiveText(rule2)
    #expect(!redactedRule2.contains(Self.passkey))
    #expect(redactedRule2 == "Tracker error: https://tracker.example/tracker.php/REDACTED timeout")

    // Rule 3: segment immediately before /tracker.php
    let rule3Cases: [(String, String)] = [
      (
        "Tracker error: https://tracker.example/\(Self.passkey)/tracker.php timeout",
        "Tracker error: https://tracker.example/REDACTED/tracker.php timeout"
      ),
      (
        "Tracker error: https://tracker.example/shortkey/tracker.php timeout",
        "Tracker error: https://tracker.example/REDACTED/tracker.php timeout"
      ),
      (
        "Tracker error: https://tracker.example/abc1234/tracker.php timeout",
        "Tracker error: https://tracker.example/REDACTED/tracker.php timeout"
      ),
      (
        "Tracker error: https://tracker.example/\(Self.passkey)/TRACKER.PHP timeout",
        "Tracker error: https://tracker.example/REDACTED/TRACKER.PHP timeout"
      ),
      (
        "Tracker error: tracker.example/\(Self.passkey)/tracker.php timeout",
        "Tracker error: tracker.example/REDACTED/tracker.php timeout"
      ),
    ]
    for (input, expected) in rule3Cases {
      let actual = SensitiveTextRedactor.redactSensitiveText(input)
      #expect(actual == expected)
    }

    // Rule 4: earlier high-entropy segment preceding /tracker.php
    let rule4 =
      "Tracker error: https://tracker.example/\(Self.passkey)/bt/tracker.php timeout"
    let redactedRule4 = SensitiveTextRedactor.redactSensitiveText(rule4)
    #expect(!redactedRule4.contains(Self.passkey))
    #expect(
      redactedRule4 == "Tracker error: https://tracker.example/REDACTED/bt/tracker.php timeout")

    let lowEntropyPrefix =
      "Tracker error: https://tracker.example/foo/\(Self.passkey)/tracker.php timeout"
    let redactedLowEntropyPrefix = SensitiveTextRedactor.redactSensitiveText(lowEntropyPrefix)
    #expect(
      redactedLowEntropyPrefix
        == "Tracker error: https://tracker.example/foo/REDACTED/tracker.php timeout"
    )
  }

  @Test("Benign routing segments before /tracker.php and #259 item identities stay intact")
  func benignTrackerPHPAndItemIdentityRegressions() {
    let benignPaths = [
      "https://tracker.example/api/tracker.php",
      "https://tracker.example/bt/tracker.php",
      "https://tracker.example/v2/tracker.php",
      "https://tracker.example/short/tracker.php",
    ]
    for url in benignPaths {
      #expect(SensitiveTextRedactor.redactSensitiveText(url) == url)
    }

    // Preserve #259 RSS item identity behavior for non-tracker download URLs.
    let itemA = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/download/550e8400-e29b-41d4-a716-446655440000/1.torrent",
      downloadURL: nil,
      link: nil,
      title: "Same Title"
    )
    let itemB = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/download/6ba7b810-9dad-11d1-80b4-00c04fd430c8/1.torrent",
      downloadURL: nil,
      link: nil,
      title: "Same Title"
    )
    #expect(itemA != itemB)
  }
}
