import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue607AppGate {
  private var isOpen = false
  private var entered = false
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var openWaiters: [CheckedContinuation<Void, Never>] = []

  func markEnteredAndWait() async {
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if isOpen { return }
    await withCheckedContinuation { continuation in
      if isOpen {
        continuation.resume()
      } else {
        openWaiters.append(continuation)
      }
    }
  }

  func waitUntilEntered(timeoutSeconds: TimeInterval = 30) async -> Bool {
    if entered { return true }
    return await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitEntered()
        return true
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      return result
    }
  }

  private func awaitEntered() async {
    if entered { return }
    await withCheckedContinuation { continuation in
      if entered {
        continuation.resume()
      } else {
        enteredWaiters.append(continuation)
      }
    }
  }

  func open() {
    isOpen = true
    let waiters = openWaiters
    openWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private actor Issue607AppMockTransport: RPCTransport {
  struct Call: Sendable {
    let host: String
    let method: String
    let ids: [String]
  }

  struct MockTorrent: Sendable {
    let id: Int
    let hash: String
    let name: String
    let status: Int
    var trackerHost: String = "hr.tracker.example"
    var secondsSeeding: Int64 = 60
    var uploadRatio: Double = 0.1

    func toJSON() -> [String: Any] {
      [
        "id": id,
        "hashString": hash,
        "name": name,
        "status": status,
        "percentDone": 1.0,
        "totalSize": 1024,
        "sizeWhenDone": 1024,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": uploadRatio,
        "uploadedEver": 200,
        "downloadedEver": 1024,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1_700_000_000,
        "secondsSeeding": secondsSeeding,
        "isPrivate": true,
        "trackerStats": [
          [
            "id": 0,
            "host": trackerHost,
            "announce": "https://\(trackerHost)/announce",
            "lastAnnounceResult": "Success",
            "lastAnnounceSucceeded": true,
            "lastAnnounceTime": 1_700_000_000,
            "seederCount": 4,
            "leecherCount": 1,
            "downloadCount": 10,
          ]
        ],
      ]
    }
  }

  private(set) var calls: [Call] = []
  private var torrentsByHost: [String: [[String: Any]]] = [:]
  private var sessionByHost: [String: [String: Any]] = [:]
  private var failEnforceHosts: Set<String> = []
  private var methodHook: (@Sendable (String, String, Int) async -> Void)?
  private var methodCounts: [String: Int] = [:]

  func configure(
    host: String,
    torrents: [MockTorrent],
    dhtEnabled: Bool = false,
    failEnforce: Bool = false
  ) {
    torrentsByHost[host] = torrents.map { $0.toJSON() }
    sessionByHost[host] = [
      "dht-enabled": dhtEnabled,
      "pex-enabled": false,
      "lpd-enabled": false,
    ]
    if failEnforce {
      failEnforceHosts.insert(host)
    } else {
      failEnforceHosts.remove(host)
    }
  }

  func setMethodHook(_ hook: (@Sendable (String, String, Int) async -> Void)?) {
    methodHook = hook
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? "unknown"
    let args = bodyDict["arguments"] as? [String: Any] ?? [:]
    let rawIDs = (args["ids"] as? [Any])?.map { "\($0)" } ?? []
    calls.append(Call(host: host, method: method, ids: rawIDs))

    let countKey = "\(host)|\(method)"
    let nextCount = (methodCounts[countKey] ?? 0) + 1
    methodCounts[countKey] = nextCount
    if let methodHook {
      await methodHook(host, method, nextCount)
    }

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = ["result": "success", "arguments": sessionByHost[host] ?? [:]]
    case "session-set":
      if failEnforceHosts.contains(host) {
        payload = ["result": "cannot modify session"]
      } else {
        var session = sessionByHost[host] ?? [:]
        for (key, value) in args {
          session[key] = value
        }
        sessionByHost[host] = session
        payload = ["result": "success", "arguments": [:]]
      }
    case "torrent-get":
      payload = ["result": "success", "arguments": ["torrents": torrentsByHost[host] ?? []]]
    case "torrent-stop", "torrent-start", "torrent-verify", "torrent-reannounce":
      payload = ["result": "success", "arguments": [:]]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "mock-sid"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }

  func calls(host: String, method: String) -> [Call] {
    calls.filter { $0.host == host && $0.method == method }
  }

  func callIndex(host: String, method: String, occurrence: Int = 0) -> Int? {
    var seen = 0
    for (idx, call) in calls.enumerated() where call.host == host && call.method == method {
      if seen == occurrence { return idx }
      seen += 1
    }
    return nil
  }
}

@Suite("Issue #607 Fleet Batch Live Policy App Integration")
struct Issue607FleetLivePolicyTests {
  private static func makeHash(_ seed: Int) -> String {
    let hex = String(seed, radix: 16)
    return String(repeating: "0", count: max(0, 40 - hex.count)) + hex
  }

  private static func makeRow(
    server: ServerProfile,
    generation: UInt64,
    hash: String,
    name: String,
    status: TorrentStatus
  ) -> FleetBrowserRow {
    let tid = TorrentID(hash)
    return FleetBrowserRow(
      id: FleetRowID(serverID: server.id, connectionGeneration: generation, torrentID: tid),
      serverID: server.id,
      serverName: server.name,
      serverEngine: server.engine,
      serverAvailability: .live,
      connectionToken: server.fleetConnectionToken,
      connectionGeneration: generation,
      summary: FleetTorrentSummary(
        id: tid,
        name: name,
        status: status,
        percentDone: 1.0,
        totalSize: 1024,
        rateDownload: 0,
        rateUpload: 0,
        hasError: false
      ),
      hitAndRunState: .notApplicable,
      sameHashServerCount: 1
    )
  }

  @MainActor
  private static func makeSnapshot(
    server: ServerProfile,
    generation: UInt64,
    now: Date,
    isPTSafe: Bool,
    unsafeProtocols: [String]
  ) -> FleetServerSnapshot {
    FleetServerSnapshot(
      id: server.id,
      profileName: server.name,
      displayAddress: server.displayAddress,
      engine: server.engine,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 4,
      errorTorrentCount: 0,
      isPTSafe: isPTSafe,
      unsafeProtocols: unsafeProtocols,
      lastErrorMessage: nil,
      lastUpdatedAt: now,
      connectionGeneration: generation,
      torrentSummaries: []
    )
  }

  @MainActor
  @Test("Background resume blocks chunk 2 when PT Safe Mode turns ON mid-batch")
  func backgroundResumeBlocksChunk2WhenPTSafeModeTurnsOn() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue607-resume")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue607AppMockTransport()
    let hashes = (1...4).map { Self.makeHash($0) }
    await transport.configure(host: "10.0.0.1", torrents: [], dhtEnabled: false)
    await transport.configure(
      host: "10.0.0.2",
      torrents: hashes.enumerated().map { idx, hash in
        Issue607AppMockTransport.MockTorrent(
          id: idx + 1, hash: hash, name: "T\(idx + 1)", status: 0)
      },
      dhtEnabled: true,
      failEnforce: true
    )

    let serverA = ServerProfile(name: "ActiveA", host: "10.0.0.1", port: 9091)
    let serverB = ServerProfile(
      name: "RemoteB", host: "10.0.0.2", port: 9091, fleetMonitoringEnabled: true)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.ptSafeModeEnabled = false
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    let genB = state.fleetConnectionGeneration(for: serverB.id)
    state.backgroundFleetSnapshots[serverB.id] = Self.makeSnapshot(
      server: serverB,
      generation: genB,
      now: now,
      isPTSafe: false,
      unsafeProtocols: ["DHT"]
    )

    let rows = hashes.enumerated().map { idx, hash in
      Self.makeRow(
        server: serverB, generation: genB, hash: hash, name: "T\(idx + 1)", status: .stopped)
    }
    let preview = await state.prepareFleetBatchPreview(
      action: .resume, rows: rows, presentSheet: false)
    #expect(preview?.canExecute == true)

    let gate = Issue607AppGate()
    await transport.setMethodHook { host, method, count in
      if host == "10.0.0.2", method == "torrent-start", count == 1 {
        await gate.markEnteredAndWait()
      }
    }

    let runTask = Task { @MainActor in
      await state.applyActiveFleetBatch(maxConcurrentServers: 1, maxChunkSizePerRequest: 2)
    }
    let entered = await gate.waitUntilEntered(timeoutSeconds: 30)
    #expect(entered)
    state.ptSafeModeEnabled = true
    await gate.open()

    let result = await runTask.value
    #expect(result?.totalCounts.confirmed == 2)
    #expect(result?.totalCounts.failed == 2)
    let startCalls = await transport.calls(host: "10.0.0.2", method: "torrent-start")
    let sessionCalls = await transport.calls(host: "10.0.0.2", method: "session-get")
    let enforceCalls = await transport.calls(host: "10.0.0.2", method: "session-set")
    let startIdx = await transport.callIndex(host: "10.0.0.2", method: "torrent-start")
    let sessionIdx = await transport.callIndex(host: "10.0.0.2", method: "session-get")
    #expect(startCalls.count == 1)
    #expect(!sessionCalls.isEmpty)
    #expect(enforceCalls.count == 1)
    if let startIdx, let sessionIdx {
      #expect(startIdx < sessionIdx)
    }
  }

  @MainActor
  @Test("Background pause skips newly protected targets when H&R turns ON mid-batch")
  func backgroundPauseSkipsProtectedTargetsWhenHRTurnsOn() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue607-pause")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue607AppMockTransport()
    let hashes = (1...4).map { Self.makeHash($0) }
    await transport.configure(host: "10.0.0.1", torrents: [], dhtEnabled: false)
    await transport.configure(
      host: "10.0.0.2",
      torrents: [
        Issue607AppMockTransport.MockTorrent(id: 1, hash: hashes[0], name: "T1", status: 6),
        Issue607AppMockTransport.MockTorrent(id: 2, hash: hashes[1], name: "T2", status: 6),
        Issue607AppMockTransport.MockTorrent(id: 3, hash: hashes[2], name: "T3", status: 6),
        Issue607AppMockTransport.MockTorrent(
          id: 4,
          hash: hashes[3],
          name: "T4",
          status: 6,
          secondsSeeding: 500_000,
          uploadRatio: 3.0
        ),
      ],
      dhtEnabled: false
    )

    let serverA = ServerProfile(name: "ActiveA", host: "10.0.0.1", port: 9091)
    let serverB = ServerProfile(
      name: "RemoteB", host: "10.0.0.2", port: 9091, fleetMonitoringEnabled: true)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.ptSafeModeEnabled = true
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    let genB = state.fleetConnectionGeneration(for: serverB.id)
    state.backgroundFleetSnapshots[serverB.id] = Self.makeSnapshot(
      server: serverB,
      generation: genB,
      now: now,
      isPTSafe: true,
      unsafeProtocols: []
    )

    let rows = hashes.enumerated().map { idx, hash in
      Self.makeRow(
        server: serverB, generation: genB, hash: hash, name: "T\(idx + 1)", status: .seed)
    }
    let preview = await state.prepareFleetBatchPreview(
      action: .pause, rows: rows, presentSheet: false)
    #expect(preview?.canExecute == true)

    let gate = Issue607AppGate()
    await transport.setMethodHook { host, method, count in
      if host == "10.0.0.2", method == "torrent-stop", count == 1 {
        await gate.markEnteredAndWait()
      }
    }

    let runTask = Task { @MainActor in
      await state.applyActiveFleetBatch(maxConcurrentServers: 1, maxChunkSizePerRequest: 2)
    }
    let entered = await gate.waitUntilEntered(timeoutSeconds: 30)
    #expect(entered)
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true
    )
    await gate.open()

    let result = await runTask.value
    #expect(result?.totalCounts.confirmed == 3)
    #expect(result?.totalCounts.skipped == 1)
    let stopCalls = await transport.calls(host: "10.0.0.2", method: "torrent-stop")
    #expect(stopCalls.count == 2)
    #expect(stopCalls[1].ids == ["4"])
  }

  @MainActor
  @Test("Queued background server observes PT Safe Mode toggle before its first chunk")
  func queuedBackgroundServerObservesPTSafeModeToggle() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue607-queued")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue607AppMockTransport()
    let hashB = Self.makeHash(1)
    let hashC = Self.makeHash(2)
    await transport.configure(host: "10.0.0.1", torrents: [], dhtEnabled: false)
    await transport.configure(
      host: "10.0.0.2",
      torrents: [Issue607AppMockTransport.MockTorrent(id: 1, hash: hashB, name: "TB", status: 0)],
      dhtEnabled: false
    )
    await transport.configure(
      host: "10.0.0.3",
      torrents: [Issue607AppMockTransport.MockTorrent(id: 1, hash: hashC, name: "TC", status: 0)],
      dhtEnabled: true,
      failEnforce: true
    )

    let serverA = ServerProfile(name: "ActiveA", host: "10.0.0.1", port: 9091)
    let serverB = ServerProfile(
      name: "RemoteB", host: "10.0.0.2", port: 9091, fleetMonitoringEnabled: true)
    let serverC = ServerProfile(
      name: "RemoteC", host: "10.0.0.3", port: 9091, fleetMonitoringEnabled: true)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [serverA, serverB, serverC],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.ptSafeModeEnabled = false
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    let genB = state.fleetConnectionGeneration(for: serverB.id)
    let genC = state.fleetConnectionGeneration(for: serverC.id)
    state.backgroundFleetSnapshots[serverB.id] = Self.makeSnapshot(
      server: serverB,
      generation: genB,
      now: now,
      isPTSafe: true,
      unsafeProtocols: []
    )
    state.backgroundFleetSnapshots[serverC.id] = Self.makeSnapshot(
      server: serverC,
      generation: genC,
      now: now,
      isPTSafe: false,
      unsafeProtocols: ["DHT"]
    )

    let rows = [
      Self.makeRow(server: serverB, generation: genB, hash: hashB, name: "TB", status: .stopped),
      Self.makeRow(server: serverC, generation: genC, hash: hashC, name: "TC", status: .stopped),
    ]
    let preview = await state.prepareFleetBatchPreview(
      action: .resume, rows: rows, presentSheet: false)
    #expect(preview?.canExecute == true)

    let gate = Issue607AppGate()
    await transport.setMethodHook { host, method, count in
      if host == "10.0.0.2", method == "torrent-start", count == 1 {
        await gate.markEnteredAndWait()
      }
    }

    let runTask = Task { @MainActor in
      await state.applyActiveFleetBatch(maxConcurrentServers: 1, maxChunkSizePerRequest: 2)
    }
    let entered = await gate.waitUntilEntered(timeoutSeconds: 30)
    #expect(entered)
    state.ptSafeModeEnabled = true
    await gate.open()

    let result = await runTask.value
    #expect(result?.serverResults.first { $0.serverID == serverB.id }?.counts.confirmed == 1)
    #expect(result?.serverResults.first { $0.serverID == serverC.id }?.counts.failed == 1)
    let startC = await transport.calls(host: "10.0.0.3", method: "torrent-start")
    let sessionC = await transport.calls(host: "10.0.0.3", method: "session-get")
    #expect(startC.isEmpty)
    #expect(sessionC.count == 1)
  }
}
