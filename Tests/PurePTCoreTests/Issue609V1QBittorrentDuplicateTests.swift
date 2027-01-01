import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 609 v1 qBittorrent Pre-Dispatch Duplicate Check")
struct Issue609V1QBittorrentDuplicateTests {
  private static let existingHashA = String(repeating: "a", count: 40)
  private static let existingHashB = String(repeating: "b", count: 40)
  private static let collidingV2Hash = String(repeating: "d", count: 64)

  private static func makeProfile(name: String = "qBittorrent Seedbox") -> ServerProfile {
    ServerProfile(
      name: name,
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      engine: .qbittorrent
    )
  }

  private static func makePureV1TwoFileTorrent() -> Data {
    let pieces = String(repeating: "p", count: 20)
    let info =
      "d5:filesl"
      + "d6:lengthi1024e4:pathl9:movie.mkvee"
      + "d6:lengthi512e4:pathl10:sample.mkvee"
      + "e4:name16:Example-V1-Multi12:piece lengthi16384e6:pieces20:\(pieces)7:privatei1ee"
    let root = "d8:announce27:https://tracker.example/ann4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeConfig(defaultPaused: Bool = false) -> MultiServerImportConfig {
    MultiServerImportConfig(
      ptSafeModeEnabled: true,
      defaultPaused: defaultPaused,
      requestTimeout: 30
    )
  }

  private static func makeBaselineSnapshot() -> ServerIdentitySnapshot {
    ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "5.2.2",
      downloadDir: "/downloads",
      torrentCount: 2,
      sampleInfoHashes: [existingHashA, existingHashB]
    )
  }

  private static func makeSource(selectedFileIndices: Set<Int>) throws -> (
    source: MultiServerImportSource, hash: String
  ) {
    let parsed = try TorrentFileParser.parse(data: makePureV1TwoFileTorrent())
    let hash = try #require(parsed.infoHash?.lowercased())
    #expect(hash.count == 40)
    #expect(parsed.hybridInfoHashV2 == nil)
    let source = MultiServerImportSource.torrentFile(
      metadata: parsed,
      selectedFileIndices: selectedFileIndices
    )
    return (source, hash)
  }

  private static func makeReviewPlan(
    profile: ServerProfile,
    source: MultiServerImportSource,
    config: MultiServerImportConfig,
    identitySnapshot: ServerIdentitySnapshot?
  ) -> MultiServerImportReviewPlan {
    MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: profile.id)],
      probesByServerID: [
        profile.id: MultiServerImportServerProbe(
          profile: profile,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          identitySnapshot: identitySnapshot,
          baselineIdentity: nil
        )
      ],
      allServers: [profile],
      config: config
    )
  }

  @Test(
    "Pure-v1 duplicate added paused on same qBittorrent daemon skips before add/filePrio/start"
  )
  func skipsSameDaemonV1DuplicateBeforeDispatch() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let baseline = Self.makeBaselineSnapshot()
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: baseline
    )
    #expect(plan.targets.count == 1)
    #expect(plan.targets[0].unwantedFileIndices == [1])
    #expect(plan.targets[0].proposedPaused == false)
    #expect(plan.targets[0].disposition == .ready)

    // Same daemon keeps its existing library and now also has the v1 torrent paused.
    let infoJSON = """
      [
        {"hash":"\(Self.existingHashA)","infohash_v1":"\(Self.existingHashA)","name":"Existing A"},
        {"hash":"\(Self.existingHashB)","infohash_v1":"\(Self.existingHashB)","name":"Existing B"},
        {
          "hash":"\(v1Hash)",
          "infohash_v1":"\(v1Hash)",
          "infohash_v2":"",
          "name":"Example-V1-Multi",
          "state":"stoppedDL"
        }
      ]
      """
    let transport = Issue609QBTMockTransport(infoJSON: infoJSON, addStatusCode: 200, addBody: "Ok.")
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .skipped)
    #expect(outcome.failureCategory == .duplicate)
    #expect(outcome.wasDuplicate == true)
    #expect(outcome.resolvedTorrentID == TorrentID(v1Hash))
    #expect(outcome.submissionAttemptCount == 0)
    #expect(logStore.loadAll().isEmpty)
    #expect(await transport.infoCount == 1)
    #expect(await transport.addCount == 0)
    #expect(await transport.filePrioCount == 0)
    #expect(await transport.startCount == 0)
  }

  @Test("Ambiguous v1 inventory entry fails closed without writing")
  func ambiguousV1InventoryFailsClosed() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let baseline = Self.makeBaselineSnapshot()
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: baseline
    )

    // Case 1: Daemon key matches v1 hash, infohash_v1 is empty, and infohash_v2 is set.
    let v2CollisionJSON = """
      [
        {"hash":"\(Self.existingHashA)","infohash_v1":"\(Self.existingHashA)","name":"Existing A"},
        {"hash":"\(Self.existingHashB)","infohash_v1":"\(Self.existingHashB)","name":"Existing B"},
        {
          "hash":"\(v1Hash)",
          "infohash_v1":"",
          "infohash_v2":"\(Self.collidingV2Hash)",
          "name":"Colliding V2 Entry",
          "state":"stoppedDL"
        }
      ]
      """
    // Case 2: Daemon key matches v1 hash, but infohash_v1 disagrees.
    let mismatchedV1JSON = """
      [
        {"hash":"\(Self.existingHashA)","infohash_v1":"\(Self.existingHashA)","name":"Existing A"},
        {"hash":"\(Self.existingHashB)","infohash_v1":"\(Self.existingHashB)","name":"Existing B"},
        {
          "hash":"\(v1Hash)",
          "infohash_v1":"\(String(repeating: "c", count: 40))",
          "infohash_v2":"",
          "name":"Mismatched V1 Entry",
          "state":"stoppedDL"
        }
      ]
      """

    for infoJSON in [v2CollisionJSON, mismatchedV1JSON] {
      let transport = Issue609QBTMockTransport(infoJSON: infoJSON)
      let backend = QBittorrentBackend(profile: profile, transport: transport)
      let logStore = InMemoryBatchOperationLogStore()

      let result = await MultiServerImportCoordinator.execute(
        plan: plan,
        config: config,
        dependencies: MultiServerImportDependencies(
          resolveServer: { _ in
            MultiServerImportResolvedServer(
              profile: profile,
              connectionGeneration: 0,
              isAvailable: true,
              backend: backend
            )
          },
          logStore: logStore
        )
      )

      let outcome = try #require(result.targetOutcomes.first)
      #expect(outcome.status == .failed)
      #expect(outcome.failureCategory == .validation)
      #expect(outcome.wasDuplicate == false)
      #expect(outcome.submissionAttemptCount == 0)
      #expect(logStore.loadAll().isEmpty)
      #expect(await transport.infoCount == 1)
      #expect(await transport.addCount == 0)
      #expect(await transport.filePrioCount == 0)
      #expect(await transport.startCount == 0)
    }
  }

  @Test("Pure-v1 duplicate matches legacy omitted infohash_v1 and uppercase hashes")
  func matchesLegacyAndUppercaseV1Duplicate() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let baseline = Self.makeBaselineSnapshot()
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: baseline
    )

    let infoJSON = """
      [
        {"hash":"\(Self.existingHashA)","name":"Existing A"},
        {"hash":"\(Self.existingHashB)","name":"Existing B"},
        {"hash":"\(v1Hash.uppercased())","name":"Legacy Duplicate","state":"stoppedDL"}
      ]
      """
    let transport = Issue609QBTMockTransport(infoJSON: infoJSON)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .skipped)
    #expect(outcome.failureCategory == .duplicate)
    #expect(outcome.wasDuplicate == true)
    #expect(outcome.resolvedTorrentID == TorrentID(v1Hash))
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.infoCount == 1)
    #expect(await transport.addCount == 0)
    #expect(await transport.filePrioCount == 0)
    #expect(await transport.startCount == 0)
  }

  @Test("Unverified target still skips pure-v1 qBittorrent duplicate before dispatch")
  func unverifiedTargetSkipsV1Duplicate() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: nil
    )

    let infoJSON = """
      [
        {"hash":"\(v1Hash)","infohash_v1":"\(v1Hash)","name":"Existing V1","state":"stoppedDL"}
      ]
      """
    let transport = Issue609QBTMockTransport(infoJSON: infoJSON)
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .skipped)
    #expect(outcome.failureCategory == .duplicate)
    #expect(outcome.wasDuplicate == true)
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.infoCount == 1)
    #expect(await transport.addCount == 0)
    #expect(await transport.filePrioCount == 0)
    #expect(await transport.startCount == 0)
  }

  @Test("Daemon identity mismatch takes precedence over pure-v1 duplicate match")
  func identityMismatchBeatsV1Duplicate() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let baseline = Self.makeBaselineSnapshot()
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: baseline
    )

    let otherHash = String(repeating: "e", count: 40)
    let infoJSON = """
      [
        {"hash":"\(otherHash)","infohash_v1":"\(otherHash)","name":"Other Daemon Item"},
        {
          "hash":"\(v1Hash)",
          "infohash_v1":"\(v1Hash)",
          "name":"Duplicate on Wrong Daemon",
          "state":"stoppedDL"
        }
      ]
      """
    let transport = Issue609QBTMockTransport(infoJSON: infoJSON)
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .failed)
    #expect(outcome.failureCategory == .staleTarget)
    #expect(outcome.wasDuplicate == false)
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.infoCount == 1)
    #expect(await transport.addCount == 0)
    #expect(await transport.filePrioCount == 0)
    #expect(await transport.startCount == 0)
  }

  @Test("Non-duplicate pure-v1 torrent with deselected files adds, sets priority, and starts")
  func nonDuplicateV1HappyPathProceeds() async throws {
    let profile = Self.makeProfile()
    let config = Self.makeConfig(defaultPaused: false)
    let (source, v1Hash) = try Self.makeSource(selectedFileIndices: [0])
    let baseline = Self.makeBaselineSnapshot()
    let plan = Self.makeReviewPlan(
      profile: profile,
      source: source,
      config: config,
      identitySnapshot: baseline
    )

    let infoJSON = """
      [
        {"hash":"\(Self.existingHashA)","infohash_v1":"\(Self.existingHashA)","name":"Existing A"},
        {"hash":"\(Self.existingHashB)","infohash_v1":"\(Self.existingHashB)","name":"Existing B"}
      ]
      """
    let filesJSON = """
      [
        {"index":0,"name":"Example-V1-Multi/movie.mkv","size":1024,"progress":0,"priority":1},
        {"index":1,"name":"Example-V1-Multi/sample.mkv","size":512,"progress":0,"priority":1}
      ]
      """
    let transport = Issue609QBTMockTransport(
      infoJSON: infoJSON,
      filesJSON: filesJSON,
      addedInfoJSON: """
        [
          {"hash":"\(v1Hash)","infohash_v1":"\(v1Hash)","name":"Example-V1-Multi"}
        ]
        """
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .confirmed)
    #expect(outcome.failureCategory == nil)
    #expect(outcome.wasDuplicate == false)
    #expect(outcome.resolvedTorrentID == TorrentID(v1Hash))
    #expect(outcome.submissionAttemptCount == 1)
    #expect(await transport.infoCount >= 1)
    #expect(await transport.addCount == 1)
    #expect(await transport.filePrioCount == 1)
    #expect(await transport.startCount == 1)
  }
}

private actor Issue609QBTMockTransport: RPCTransport {
  private let infoJSON: String
  private let addedInfoJSON: String?
  private let filesJSON: String
  private let addStatusCode: Int
  private let addBody: String
  private var hasAdded = false

  private(set) var infoCount = 0
  private(set) var addCount = 0
  private(set) var filePrioCount = 0
  private(set) var startCount = 0

  init(
    infoJSON: String,
    filesJSON: String = "[]",
    addedInfoJSON: String? = nil,
    addStatusCode: Int = 200,
    addBody: String = "Ok."
  ) {
    self.infoJSON = infoJSON
    self.filesJSON = filesJSON
    self.addedInfoJSON = addedInfoJSON
    self.addStatusCode = addStatusCode
    self.addBody = addBody
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      return try Self.httpResponse(
        url: url,
        status: 200,
        body: Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/version") {
      return try Self.httpResponse(url: url, status: 200, body: Data("v5.2.2".utf8))
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, status: 200, body: Data("2.11.4".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht":false,
          "pex":false,
          "lsd":false,
          "save_path":"/downloads",
          "alt_dl_limit":0,
          "alt_up_limit":0
        }
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(prefs.utf8))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try Self.httpResponse(url: url, status: 200, body: Data("0".utf8))
    }
    if path.hasSuffix("/torrents/info") {
      infoCount += 1
      let body = hasAdded ? (addedInfoJSON ?? infoJSON) : infoJSON
      return try Self.httpResponse(url: url, status: 200, body: Data(body.utf8))
    }
    if path.hasSuffix("/torrents/add") {
      addCount += 1
      hasAdded = true
      return try Self.httpResponse(url: url, status: addStatusCode, body: Data(addBody.utf8))
    }
    if path.hasSuffix("/torrents/files") {
      return try Self.httpResponse(url: url, status: 200, body: Data(filesJSON.utf8))
    }
    if path.hasSuffix("/torrents/filePrio") {
      filePrioCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    if path.hasSuffix("/torrents/start") || path.hasSuffix("/torrents/resume") {
      startCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
  }

  private static func httpResponse(
    url: URL,
    status: Int,
    body: Data,
    headers: [String: String] = ["Content-Type": "application/json"]
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}
