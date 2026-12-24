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

private final class Issue151AsyncTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private actor Issue151AsyncGate {
  private var entered = false
  private var isOpen = false
  private var enterWaiter: CheckedContinuation<Void, Never>?
  private var gateWaiter: CheckedContinuation<Void, Never>?

  func signalEnteredAndWait() async {
    entered = true
    enterWaiter?.resume()
    enterWaiter = nil
    if !isOpen {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        gateWaiter = continuation
      }
    }
  }

  func waitUntilEntered() async {
    if !entered {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        enterWaiter = continuation
      }
    }
  }

  func open() {
    isOpen = true
    gateWaiter?.resume()
    gateWaiter = nil
  }
}

private final class Issue151DateBox: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  var now: Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock { current = current.addingTimeInterval(seconds) }
  }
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
        downloadQueueEnabled: false,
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
    let encodedJSON = try #require(sessionReq.body.split(separator: "=", maxSplits: 1).last)
    let decodedJSON = try #require(String(encodedJSON).removingPercentEncoding)
    let sessionObj = try #require(
      try JSONSerialization.jsonObject(with: Data(decodedJSON.utf8)) as? [String: Any]
    )
    #expect(sessionObj["save_path"] as? String == "/downloads/pt")
    #expect(sessionObj["temp_path"] as? String == "/downloads/tmp")
    #expect(sessionObj["queueing_enabled"] as? Bool == true)
  }

  @Test("PurePTMCPServer validates JSON-RPC 2.0 edge cases and strict tool schemas")
  func testMCPStrictValidationAndJSONRPCEdgeCases() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-mcp")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let mcp = PurePTMCPServer(service: PurePTAutomationService(store: store))

    // Malformed request objects omitting "id" must still return -32600 Invalid Request.
    for malformed in ["{}", "{\"jsonrpc\":\"1.0\",\"method\":\"ping\"}"] {
      let raw = try #require(await mcp.handleLine(malformed))
      let resp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(raw.utf8))
      #expect(resp.error?.code == MCPJSONRPCError.invalidRequestCode)
      #expect(resp.id == nil)
    }

    // Valid notification omitting "id" must produce zero stdout response bytes.
    let notif = await mcp.handleLine(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
    )
    #expect(notif == nil)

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

    // "arguments": null is treated as empty object {} on zero-arg tools.
    let nullArgsRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_servers\",\"arguments\":null}}"
      )
    )
    let nullArgsResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(nullArgsRaw.utf8)
    )
    #expect(nullArgsResp.result?.objectValue?["isError"]?.boolValue == false)

    // Empty "status" string is rejected against enum schema.
    let emptyStatusRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"status\":\"\"}}}"
      )
    )
    let emptyStatusResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(emptyStatusRaw.utf8)
    )
    #expect(emptyStatusResp.result?.objectValue?["isError"]?.boolValue == true)

    // Unknown extra argument violates additionalProperties: false -> tool isError = true.
    let extraArgRaw = try #require(
      await mcp.handleLine(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\","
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
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\","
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
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\","
          + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"min_size_bytes\":-5}}}"
      )
    )
    let negSizeResp = try JSONDecoder().decode(
      MCPJSONRPCResponse.self,
      from: Data(negSizeRaw.utf8)
    )
    #expect(negSizeResp.result?.objectValue?["isError"]?.boolValue == true)
  }

  @Test("PurePTMCPServer bounded stdio reader handles CRLF exact caps, overflow drain, and UTF-8")
  func testMCPBoundedStdioFraming() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-stdio")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let mcp = PurePTMCPServer(service: PurePTAutomationService(store: store))

    let validNextFrame = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}"
    var streamBytes: [UInt8] = Array("1234567890\r\n".utf8)
    streamBytes.append(contentsOf: Array((String(repeating: "x", count: 11) + "\n").utf8))
    streamBytes.append(contentsOf: Array((validNextFrame + "\n").utf8))
    streamBytes.append(contentsOf: [0xFF, 0xFE, 0x0A])

    var cursor = 0
    let nextByte: () -> UInt8? = {
      guard cursor < streamBytes.count else { return nil }
      let byte = streamBytes[cursor]
      cursor += 1
      return byte
    }

    // Frame 1: exact maxBytes=10 with CRLF succeeds cleanly without off-by-one overflow.
    #expect(
      PurePTMCPServer.readBoundedLine(maxBytes: 10, readByte: nextByte) == .line("1234567890")
    )

    // Frame 2: oversized 11-byte frame is drained and reported as -32600 without desync.
    let frame2 = PurePTMCPServer.readBoundedLine(maxBytes: 10, readByte: nextByte)
    #expect(frame2 == .oversized)
    let resp2Raw = try #require(await mcp.handleStdioLine(frame2))
    let resp2 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(resp2Raw.utf8))
    #expect(resp2.error?.code == MCPJSONRPCError.invalidRequestCode)

    // Frame 3: following frame parses normally after draining oversized frame.
    let frame3 = PurePTMCPServer.readBoundedLine(maxBytes: 100, readByte: nextByte)
    let resp3Raw = try #require(await mcp.handleStdioLine(frame3))
    let resp3 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(resp3Raw.utf8))
    #expect(resp3.error == nil)
    #expect(resp3.id == .int(9))

    // Frame 4: invalid UTF-8 emits -32700 Parse error rather than silently replacing bytes.
    let frame4 = PurePTMCPServer.readBoundedLine(maxBytes: 100, readByte: nextByte)
    #expect(frame4 == .invalidUTF8)
    let resp4Raw = try #require(await mcp.handleStdioLine(frame4))
    let resp4 = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: Data(resp4Raw.utf8))
    #expect(resp4.error?.code == MCPJSONRPCError.parseFailureCode)

    #expect(PurePTMCPServer.readBoundedLine(maxBytes: 100, readByte: nextByte) == .eof)
  }

  @Test("PurePTCLIParser and Runner handle -- separator, --opt=val, and post-separator flags")
  func testCLIParserEdgeCases() async throws {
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

    let parsedDashedServer = try PurePTCLIParser.parse(["status", "--server=-box"])
    #expect(parsedDashedServer == .status(server: "-box", json: false))

    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["servers", "--", "--json"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["servers", "--server", "Local"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server", "--json"])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server", ""])
    }
    #expect(throws: PurePTAutomationError.self) {
      _ = try PurePTCLIParser.parse(["status", "--server=   "])
    }

    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-cli")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let runner = PurePTCLIRunner(service: PurePTAutomationService(store: store))

    let serversBadFlag = await runner.run(arguments: ["servers", "--server", "Local"])
    #expect(serversBadFlag.exitCode == 2)

    let output = await runner.run(arguments: ["add", "--", "--json"])
    #expect(output.exitCode == 1)
    #expect(output.stderr.hasPrefix("error: "))
  }

  @Test("PurePTStore resolve and selectProfile fail closed on corrupt JSON and keep selection")
  func testSelectProfileFailsClosedOnCorruptJSON() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-store")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let keptSelection = UUID()
    defaults.set(keptSelection.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
    defaults.set(Data("{corrupt-json".utf8), forKey: AppPersistenceKeys.profiles)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())

    do {
      _ = try store.selectProfile(id: ServerProfile.defaultLocal.id)
      Issue.record("Expected selectProfile(id:) to throw decodingFailed")
    } catch let storeError as PurePTStoreError {
      if case .decodingFailed = storeError {
        // Expected
      } else {
        Issue.record("Expected decodingFailed, got \(storeError)")
      }
    }
    #expect(throws: PurePTStoreError.self) {
      _ = try store.selectProfile(named: "Local")
    }
    #expect(store.selectedProfileID() == keptSelection)

    do {
      _ = try store.resolveActiveProfile()
      Issue.record("Expected resolveActiveProfile to throw decodingFailed")
    } catch let storeError as PurePTStoreError {
      if case .decodingFailed = storeError {
        // Expected
      } else {
        Issue.record("Expected decodingFailed, got \(storeError)")
      }
    }
    do {
      _ = try store.resolveProfile(matching: "Local")
      Issue.record("Expected resolveProfile(matching:) to throw decodingFailed")
    } catch let storeError as PurePTStoreError {
      if case .decodingFailed = storeError {
        // Expected
      } else {
        Issue.record("Expected decodingFailed, got \(storeError)")
      }
    }
  }

  @Test("QBittorrentBackend cancelling first sync waiter passes baton to subsequent waiter")
  func testSyncSlotWaiterCancellationDoesNotDeadlockFollower() async throws {
    let gate = Issue151AsyncGate()
    let callCounter = Issue151Counter()
    let transport = Issue151AsyncTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/sync/maindata") {
        let callIndex = callCounter.increment()
        if callIndex == 1 {
          await gate.signalEnteredAndWait()
        }
        let json = "{\"rid\":\(callIndex),\"full_update\":true,\"torrents\":{}}"
        return (Data(json.utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let profile = ServerProfile(
      name: "QBit-Sync",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let syncA = Task { try await backend.getTorrentDelta(target: .all) }
    await gate.waitUntilEntered()

    let waiterB = Task { try await backend.getTorrentDelta(target: .all) }
    let waiterC = Task { try await backend.getTorrentDelta(target: .all) }
    try await Task.sleep(nanoseconds: 25_000_000)

    waiterB.cancel()
    await gate.open()

    _ = try await syncA.value
    await #expect(throws: CancellationError.self) {
      _ = try await waiterB.value
    }
    let deltaC = try await waiterC.value
    #expect(deltaC.torrents.isEmpty)
  }

  @Test("QBittorrentBackend clears stale probed tracker error on recovery and reannounce")
  func testGetTorrentsTrackerErrorEvictionAndReannounceReset() async throws {
    let hash = String(repeating: "d", count: 40)
    let trackerRecovered = Issue151Counter()
    let transport = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/torrents/info") {
        let trackerField =
          trackerRecovered.count >= 1 ? "https://tracker.ok.org/announce?passkey=s" : ""
        let json = """
          [
            {
              "hash": "\(hash)",
              "name": "Recovery.Test",
              "state": "uploading",
              "progress": 1.0,
              "size": 1000,
              "total_size": 1000,
              "amount_left": 0,
              "tracker": "\(trackerField)",
              "trackers_count": 1
            }
          ]
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        let status = trackerRecovered.count >= 2 ? 2 : 4
        let msg = trackerRecovered.count >= 2 ? "" : "Unregistered torrent"
        let json = """
          [{"url":"https://tracker.ok.org/announce","status":\(status),"msg":"\(msg)"}]
          """
        return (Data(json.utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let profile = ServerProfile(
      name: "QBit-Evict",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let first = try await backend.getTorrents()
    #expect(first.first?.error == 2)
    #expect(first.first?.errorString.contains("Unregistered") == true)

    _ = trackerRecovered.increment()
    let recovered = try await backend.getTorrents()
    #expect(recovered.first?.error == 0)

    _ = trackerRecovered.increment()
    try await backend.reannounceTorrents(ids: [TorrentID(hash)])
    let postReannounce = try await backend.getTorrents()
    #expect(postReannounce.first?.error == 0)
  }

  @Test("QBittorrentBackend setFilesWanted maps indices on miss and aborts on profile change")
  func testSetFilesWantedMappingAndProfileSwitchSafety() async throws {
    let hash = String(repeating: "e", count: 40)
    let torrentID = TorrentID(hash)
    let gate = Issue151AsyncGate()
    let gateEnabled = Issue151Counter()
    let filePrioCount = Issue151Counter()
    let lastPrioBody = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/torrents/files") {
        let json = """
          [{"index":5,"name":"movie.mkv","size":1024,"progress":0,"priority":1}]
          """
        return (Data(json.utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let profileA = ServerProfile(
      name: "QBit-A",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let backend1 = QBittorrentBackend(profile: profileA, transport: lastPrioBody)
    try await backend1.setFilesWanted(torrentID: torrentID, fileIndices: [0], wanted: false)
    let prioReq = try #require(
      lastPrioBody.requests().first { $0.url.path.hasSuffix("/torrents/filePrio") }
    )
    #expect(prioReq.body.contains("id=5"))
    #expect(prioReq.body.contains("priority=0"))

    let asyncTransport = Issue151AsyncTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/torrents/files") {
        if gateEnabled.count == 0 {
          await gate.signalEnteredAndWait()
        }
        let json = """
          [{"index":7,"name":"movie.mkv","size":1024,"progress":0,"priority":1}]
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        _ = filePrioCount.increment()
      }
      return (Data("Ok.".utf8), response)
    }
    let backend2 = QBittorrentBackend(profile: profileA, transport: asyncTransport)
    let mutateTask = Task {
      try await backend2.setFilesWanted(torrentID: torrentID, fileIndices: [0], wanted: false)
    }
    await gate.waitUntilEntered()
    var profileB = profileA
    profileB.host = "10.0.0.2"
    await backend2.updateProfile(profileB)
    _ = gateEnabled.increment()
    await gate.open()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await mutateTask.value
    }
    #expect(filePrioCount.count == 0)
  }

  @Test("QBittorrentBackend sync/maindata throws profileChanged when clearSession runs mid-probe")
  func testSyncMainDataClearSessionDuringTrackerProbe() async throws {
    let hash = String(repeating: "f", count: 40)
    let gate = Issue151AsyncGate()
    let transport = Issue151AsyncTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/sync/maindata") {
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash)": {
                "hash": "\(hash)",
                "name": "Probe.Race",
                "state": "uploading",
                "progress": 1.0,
                "size": 1000,
                "total_size": 1000,
                "amount_left": 0,
                "tracker": "",
                "trackers_count": 1
              }
            }
          }
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        await gate.signalEnteredAndWait()
        return (Data("[]".utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let profile = ServerProfile(
      name: "QBit-ClearRace",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let syncTask = Task { try await backend.getTorrentDelta(target: .all) }
    await gate.waitUntilEntered()
    await backend.clearSession()
    await gate.open()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await syncTask.value
    }
  }

  @Test("ReannounceRateLimiter clock skew, corrupt entries, Automation cache & batching")
  func testRateLimiterSafetyCacheInvalidationAndEndToEndReannounce() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue151-rl-safety")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let defaultsBox = UserDefaultsBox(defaults)
    let sanitizedInf = ReannounceRateLimiter(
      cooldownSeconds: .infinity,
      userDefaultsBox: defaultsBox
    )
    let sanitizedCooldown = await sanitizedInf.cooldownSeconds
    #expect(sanitizedCooldown == 60)

    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let h1 = String(repeating: "1", count: 40)
    let h2 = String(repeating: "2", count: 40)
    let h3 = String(repeating: "3", count: 40)
    let id1 = TorrentID(h1)
    let id2 = TorrentID(h2)
    let id3 = TorrentID(h3)

    let profile = ServerProfile(
      name: "QBit-RL",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "admin",
      password: "secret1",
      engine: .qbittorrent
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    defaults.set(
      [
        "\(profile.id.uuidString):\(h1)": 1e20,
        "\(profile.id.uuidString):\(h2)": t0.timeIntervalSince1970,
        "\(profile.id.uuidString):\(h3)": true,
        "bad-key": 123.0,
      ] as [String: Any],
      forKey: AppPersistenceKeys.reannounceCooldowns
    )

    let limiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 2,
      userDefaultsBox: defaultsBox
    )
    let part = await limiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [id1, id2, id3],
      now: t0.addingTimeInterval(10)
    )
    #expect(part.skipped.map(\.id) == [id2])
    #expect(part.allowed == [id1, id3])
    let cleaned = try #require(defaults.dictionary(forKey: AppPersistenceKeys.reannounceCooldowns))
    #expect(cleaned.count == 1)

    // End-to-end reannounce batching + password-change backend rebuild + downloading filter.
    let clock = Issue151DateBox(t0.addingTimeInterval(100))
    let factoryCount = Issue151Counter()
    let transport = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      if url.path.hasSuffix("/torrents/info") {
        let json = """
          [
            {
              "hash": "\(h1)", "name": "Err1", "state": "error", "progress": 0.5,
              "size": 1000, "total_size": 1000, "amount_left": 500, "tracker": ""
            },
            {
              "hash": "\(h2)", "name": "Err2", "state": "error", "progress": 0.5,
              "size": 1000, "total_size": 1000, "amount_left": 500, "tracker": ""
            },
            {
              "hash": "\(h3)", "name": "Err3", "state": "checkingDL", "progress": 0.5,
              "size": 1000, "total_size": 1000, "amount_left": 500, "tracker": ""
            }
          ]
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/app/preferences") {
        return (Data("{\"dht\":false,\"pex\":false,\"lsd\":false}".utf8), response)
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), response)
      }
      if url.path.hasSuffix("/transfer/info") {
        let statsJSON = """
          {"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}
          """
        return (Data(statsJSON.utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let serviceLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 1,
      userDefaultsBox: defaultsBox
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { resolved in
        _ = factoryCount.increment()
        return QBittorrentBackend(profile: resolved, transport: transport)
      },
      rateLimiter: serviceLimiter,
      nowProvider: { clock.now }
    )

    let dlOnly = try await service.listTorrents(filter: TorrentListFilter(status: "downloading"))
    #expect(dlOnly.torrents.isEmpty)
    let verifyingOnly = try await service.listTorrents(
      filter: TorrentListFilter(status: "verifying")
    )
    #expect(verifyingOnly.torrents.map(\.id) == [h3])
    #expect(factoryCount.count == 1)

    let batch1 = try await service.reannounce(errorsOnly: true)
    #expect(batch1.reannouncedIDs == [h1])
    #expect(batch1.truncatedCount == 1)

    clock.advance(by: 10)
    let batch2 = try await service.reannounce(errorsOnly: true)
    #expect(batch2.skippedCooldown.map(\.torrentID) == [h1])
    #expect(batch2.reannouncedIDs == [h2])
    #expect(batch2.truncatedCount == 0)

    var updatedProfile = profile
    updatedProfile.password = "rotated-secret"
    try store.upsertProfile(updatedProfile, credentialUpdate: .set)
    _ = try await service.getStatus()
    #expect(factoryCount.count == 2)
  }

  @Test("TransmissionRPCClient enforcePTSafeMode(timeout:) propagates custom timeout")
  func testTransmissionEnforcePTSafeModeTimeout() async throws {
    let transport = Issue151MockTransport { request in
      let url = try #require(request.url)
      let response = try makeIssue151HTTPResponse(url: url, statusCode: 200)
      return (Data("{\"result\":\"success\",\"arguments\":{}}".utf8), response)
    }
    let profile = ServerProfile(
      name: "Tx",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    try await client.enforcePTSafeMode(timeout: 7.5)
    let req = try #require(transport.requests().first)
    #expect(req.timeout == 7.5)
  }

  @Test("TorrentCreator rejects regular file swapped with symlink between scan and hash")
  func testTorrentCreatorRejectsSymlinkSwapAfterScan() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue151-Sym-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let payloadDir = tempDir.appendingPathComponent("Payload", isDirectory: true)
    try FileManager.default.createDirectory(at: payloadDir, withIntermediateDirectories: true)
    let sampleFile = payloadDir.appendingPathComponent("sample.bin")
    let targetFile = tempDir.appendingPathComponent("target.bin")
    try Data(repeating: 0xAB, count: 4_096).write(to: sampleFile)
    try Data(repeating: 0xCD, count: 4_096).write(to: targetFile)

    let inventory = try await TorrentCreator.scanSource(at: payloadDir)
    try FileManager.default.removeItem(at: sampleFile)
    try FileManager.default.createSymbolicLink(at: sampleFile, withDestinationURL: targetFile)

    await #expect(throws: TorrentCreationError.unsupportedSourceType) {
      _ = try await TorrentCreator.createTorrent(
        options: TorrentCreationOptions(
          inventory: inventory,
          pieceSizeOption: .kib16,
          isPrivate: true
        )
      )
    }
  }
}
