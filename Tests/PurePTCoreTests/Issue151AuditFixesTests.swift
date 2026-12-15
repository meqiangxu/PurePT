import Foundation
import PurePTCore
import Testing

private final class Issue151MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let url: URL
    let method: String
    let timeout: TimeInterval
    let body: String
  }

  private let lock = NSLock()
  private var recorded: [RecordedRequest] = []
  private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let url = request.url {
      let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      let entry = RecordedRequest(
        url: url,
        method: request.httpMethod ?? "GET",
        timeout: request.timeoutInterval,
        body: body
      )
      lock.withLock { recorded.append(entry) }
    }
    return try handler(request)
  }

  func requests() -> [RecordedRequest] {
    lock.withLock { recorded }
  }
}

private final class Issue151Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func increment() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }

  var count: Int {
    lock.withLock { value }
  }
}

private func makeIssue151HTTPResponse(url: URL, statusCode: Int = 200) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
}

@Suite("Issue #151 v2.1 Audit Correctness & Multi-Backend Parity Tests")
struct Issue151AuditFixesTests {
  @Test("qBittorrent tracker errors and seeder counts surface through PurePTAutomationService")
  func testQBittorrentErrorsAndReclaimableSeedsInAutomation() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-qbit")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let oldActivity = Int(now.timeIntervalSince1970 - (45 * 86_400))
    let errHash = String(repeating: "a", count: 40)
    let reclaimHash = String(repeating: "b", count: 40)

    let transport = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/app/preferences") {
        let json = """
          {"dht":false,"pex":false,"lsd":false,"alt_dl_limit":51200,"alt_up_limit":51200}
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), response)
      }
      if url.path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed":0,"up_info_speed":2048,"dl_info_data":0,"up_info_data":4096}
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/info") {
        let json = """
          [
            {
              "hash": "\(errHash)",
              "name": "Errored.QBit.Release",
              "state": "uploading",
              "progress": 1.0,
              "size": 5000000000,
              "total_size": 5000000000,
              "amount_left": 0,
              "ratio": 2.5,
              "seeding_time": 400000,
              "last_activity": \(oldActivity),
              "completion_on": \(oldActivity),
              "tracker": "",
              "trackers_count": 1,
              "num_complete": 12,
              "num_incomplete": 2,
              "is_private": true
            },
            {
              "hash": "\(reclaimHash)",
              "name": "Reclaimable.QBit.Release",
              "state": "uploading",
              "progress": 1.0,
              "size": 25000000000,
              "total_size": 25000000000,
              "amount_left": 0,
              "ratio": 3.0,
              "seeding_time": 500000,
              "last_activity": \(oldActivity),
              "completion_on": \(oldActivity),
              "tracker": "https://tracker.ok.org/announce?passkey=qbitsecret123",
              "trackers_count": 1,
              "num_complete": 18,
              "num_incomplete": 1,
              "is_private": true
            }
          ]
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        let json = """
          [
            {
              "url": "https://tracker.fail.org/announce?passkey=failsecret999",
              "status": 4,
              "tier": 0,
              "num_seeds": 12,
              "num_leeches": 2,
              "msg": "Unregistered torrent"
            }
          ]
          """
        return (Data(json.utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let profile = ServerProfile(
      name: "QBit-Box",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let factoryCount = Issue151Counter()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { resolvedProfile in
        _ = factoryCount.increment()
        return QBittorrentBackend(profile: resolvedProfile, transport: transport)
      },
      nowProvider: { now }
    )

    let diag = try await service.diagnoseErrors(locale: "en")
    #expect(diag.errorCount == 1)
    #expect(diag.diagnoses.first?.torrentID == errHash)
    #expect(diag.diagnoses.first?.redactedErrorMessage.contains("Unregistered") == true)

    let reclaim = try await service.findReclaimableSeeds()
    #expect(reclaim.candidates.contains { $0.torrentID == reclaimHash && $0.seederCount == 18 })

    // Consecutive calls reuse cached backend actor rather than constructing a fresh client.
    _ = try await service.getStatus()
    #expect(factoryCount.count == 1)

    // Adding an HTTP URL on qBittorrent omits bogus fallback tx IDs.
    let added = try await service.addTorrent(
      source: "https://tracker.ok.org/download.php?id=123",
      paused: true
    )
    #expect(added.torrentID == nil)
  }

  @Test("ReannounceRateLimiter persists cooldowns across instances and avoids batch starvation")
  func testReannouncePersistenceAndBatchStarvation() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-reannounce")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileID = UUID()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let ids = (1...5).map { TorrentID(String(repeating: "\($0)", count: 40)) }

    let defaultsBox = UserDefaultsBox(defaults)
    let limiter1 = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 2,
      userDefaultsBox: defaultsBox
    )
    let firstPart = await limiter1.partitionAllowed(profileID: profileID, torrentIDs: ids, now: t0)
    #expect(firstPart.allowed == ids)
    await limiter1.recordReannounce(
      profileID: profileID,
      torrentIDs: Array(firstPart.allowed.prefix(2)),
      now: t0
    )

    // Separate CLI process (fresh ReannounceRateLimiter sharing UserDefaults) sees cooldowns
    // and advances past indices 0..1 instead of starving indices 2..4.
    let limiter2 = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 2,
      userDefaultsBox: defaultsBox
    )
    let secondPart = await limiter2.partitionAllowed(
      profileID: profileID,
      torrentIDs: ids,
      now: t0.addingTimeInterval(10)
    )
    #expect(secondPart.skipped.map(\.id) == Array(ids.prefix(2)))
    #expect(secondPart.allowed == Array(ids.dropFirst(2)))

    // Expired entries are pruned once cooldown elapses.
    let thirdPart = await limiter2.partitionAllowed(
      profileID: profileID,
      torrentIDs: ids,
      now: t0.addingTimeInterval(65)
    )
    #expect(thirdPart.skipped.isEmpty)
    #expect(thirdPart.allowed == ids)
    #expect(defaultsBox.defaults.dictionary(forKey: AppPersistenceKeys.reannounceCooldowns) == nil)
  }

  @Test("RSSRuleEngine fails closed on invalid exclude regex and comma-only keyword clauses")
  func testRSSRuleEngineFailClosed() {
    let invalidExcludeRule = RSSFilterRule(
      name: "Bad Exclude",
      matchMode: .regex,
      includePattern: "1080p",
      excludePattern: "[unclosed"
    )
    let compiled = RSSRuleEngine.compileRule(invalidExcludeRule)
    #expect(!compiled.isValid)
    #expect(RSSRuleEngine.validateRule(invalidExcludeRule) != nil)

    let commaOnlyRule = RSSFilterRule(
      name: "Comma Only",
      matchMode: .keywords,
      includePattern: " , , , "
    )
    #expect(RSSRuleEngine.validateRule(commaOnlyRule) == .emptyMatchCriteria)
    #expect(!RSSRuleEngine.compileRule(commaOnlyRule).isValid)
  }

  @Test("QBittorrentBackend uses 60s timeout for slow disk mutations and trims session dirs")
  func testQBittorrentTimeoutsAndSessionTrimming() async throws {
    let hash = String(repeating: "c", count: 40)
    let id = TorrentID(hash)
    let transport = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      return (Data("Ok.".utf8), response)
    }

    let profile = ServerProfile(
      name: "QBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    try await backend.setLocation(ids: [id], location: "/mnt/nas/movies", move: true)
    try await backend.removeTorrents(ids: [id], deleteLocalData: true)
    try await backend.enforcePTSafeMode(timeout: 7.5)
    try await backend.setSession(
      SessionUpdate(
        downloadDir: "  /downloads/pt  ",
        seedQueueEnabled: true,
        incompleteDir: "  /downloads/tmp  "
      )
    )

    let requests = transport.requests()
    let moveReq = try #require(requests.first { $0.url.path.hasSuffix("/torrents/setLocation") })
    #expect(moveReq.timeout == 60)

    let deleteReq = try #require(requests.first { $0.url.path.hasSuffix("/torrents/delete") })
    #expect(deleteReq.timeout == 60)

    let ptSafeReq = try #require(
      requests.first { $0.url.path.hasSuffix("/app/setPreferences") && $0.timeout == 7.5 }
    )
    #expect(ptSafeReq.body.contains("dht"))

    let sessionReq = try #require(
      requests.last { $0.url.path.hasSuffix("/app/setPreferences") }
    )
    #expect(sessionReq.body.contains("queueing_enabled"))
    #expect(!sessionReq.body.contains("%20%20%2Fdownloads"))
  }

  @Test("PurePTMCPServer validates JSON-RPC 2.0 edge cases and strict tool schemas")
  func testMCPStrictValidationAndJSONRPCEdgeCases() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-mcp")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let mcp = PurePTMCPServer(service: PurePTAutomationService(store: store))

    // "id": null must return -32600 Invalid Request rather than nil.
    let nullIDRaw = try #require(
      await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}")
    )
    let nullIDResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(nullIDRaw.utf8))
    #expect(nullIDResp.error?.code == MCPJSONRPCError.invalidRequestCode)

    // Non-object params returns -32600 Invalid Request rather than -32700 Parse Error.
    let badParamsRaw = try #require(
      await mcp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":[1,2]}")
    )
    let badParamsResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(badParamsRaw.utf8)
    )
    #expect(badParamsResp.error?.code == MCPJSONRPCError.invalidRequestCode)

    // Oversized frame returns -32600 Invalid Request.
    let hugeLine = String(repeating: "a", count: PurePTMCPServer.maxLineUTF8Bytes + 1)
    let hugeRaw = try #require(await mcp.handleLine(hugeLine))
    let hugeResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(hugeRaw.utf8))
    #expect(hugeResp.error?.code == MCPJSONRPCError.invalidRequestCode)

    // Unknown extra argument violates additionalProperties: false -> tool isError = true.
    let extraArgRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_servers\",\"arguments\":{\"bogus\":1}}}"
      )
    )
    let extraArgResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(extraArgRaw.utf8)
    )
    #expect(extraArgResp.result?.objectValue?["isError"]?.boolValue == true)

    // Mistyped boolean ("true" string instead of true) is rejected.
    let badTypeRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"has_error\":\"true\"}}}"
      )
    )
    let badTypeResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(badTypeRaw.utf8)
    )
    #expect(badTypeResp.result?.objectValue?["isError"]?.boolValue == true)

    // Negative min_size_bytes is rejected rather than silently clamped.
    let negSizeRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"min_size_bytes\":-5}}}"
      )
    )
    let negSizeResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(negSizeRaw.utf8)
    )
    #expect(negSizeResp.result?.objectValue?["isError"]?.boolValue == true)
  }

  @Test("PurePTCLIParser handles -- separator and rejects empty or flag-swallowing options")
  func testCLIParserEdgeCases() throws {
    let parsedDashFile = try PurePTCLIParser.parse(["add", "--", "-movie.torrent"])
    #expect(
      parsedDashFile
        == .add(
          source: "-movie.torrent",
          server: nil,
          downloadDir: nil,
          paused: false,
          labels: [],
          json: false
        )
    )

    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server", "--json"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server", ""])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server=   "])
    }
  }

  @Test("PurePTStore.selectProfile fails closed on corrupt JSON")
  func testSelectProfileFailsClosedOnCorruptJSON() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-store")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(Data("{corrupt-json".utf8), forKey: AppPersistenceKeys.profiles)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())

    #expect(throws: PurePTStoreError.self) {
      _ = try store.selectProfile(id: ServerProfile.defaultLocal.id)
    }
    #expect(throws: PurePTStoreError.self) {
      _ = try store.selectProfile(named: "Local")
    }
  }
}
