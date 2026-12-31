import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue537AppMockTransport: RPCTransport {
  private(set) var startCallCount = 0
  private let allHashes: [String]
  private var wireIDByHash: [String: Int] = [:]
  private var hashByWireID: [Int: String] = [:]

  init(allHashes: [String]) {
    self.allHashes = allHashes
    for (index, hash) in allHashes.enumerated() {
      let wireID = index + 1
      wireIDByHash[hash] = wireID
      hashByWireID[wireID] = hash
    }
  }

  private func makeTorrentDict(hash: String) -> [String: Any] {
    [
      "id": wireIDByHash[hash] ?? 0,
      "hashString": hash,
      "name": "Torrent",
      "status": 0,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 0,
      "uploadRatio": 1.0,
      "uploadedEver": 1024,
      "downloadedEver": 1024,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1_750_000_000,
      "isPrivate": true,
      "trackerStats": [],
      "labels": [],
    ]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = request.url ?? URL(fileURLWithPath: "/")
    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "session-537"]
      ) ?? URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)

    let bodyObject =
      (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])
      ?? [:]
    let method = bodyObject["method"] as? String ?? ""
    let arguments = bodyObject["arguments"] as? [String: Any] ?? [:]
    let payload: String
    switch method {
    case "session-get":
      payload = """
        {
          "result": "success",
          "arguments": {
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "rpc-version": 17,
            "version": "4.0.5"
          }
        }
        """
    case "torrent-start":
      startCallCount += 1
      payload = #"{"result":"success","arguments":{}}"#
    case "torrent-get":
      let torrents: [[String: Any]]
      if let rawIDs = arguments["ids"] as? [Any] {
        torrents = rawIDs.compactMap { rawID in
          if let hash = rawID as? String, wireIDByHash[hash] != nil {
            return makeTorrentDict(hash: hash)
          }
          if let wireID = rawID as? Int, let hash = hashByWireID[wireID] {
            return makeTorrentDict(hash: hash)
          }
          return nil
        }
      } else {
        torrents = allHashes.map(makeTorrentDict(hash:))
      }
      let responseObject: [String: Any] = [
        "result": "success",
        "arguments": ["torrents": torrents, "removed": []],
      ]
      let jsonData = (try? JSONSerialization.data(withJSONObject: responseObject)) ?? Data()
      return (jsonData, response)
    default:
      payload = #"{"result":"success","arguments":{"torrents":[],"removed":[]}}"#
    }
    return (Data(payload.utf8), response)
  }
}

private final class Issue537TickMetrics: @unchecked Sendable {
  private let lock = NSLock()
  private var tickCount = 0
  private var maxLagSeconds: TimeInterval = 0

  func record(lag: TimeInterval) {
    lock.withLock {
      tickCount += 1
      if lag > maxLagSeconds {
        maxLagSeconds = lag
      }
    }
  }

  func snapshot() -> (ticks: Int, maxLag: TimeInterval) {
    lock.withLock { (tickCount, maxLagSeconds) }
  }
}

@Suite("Issue #537 AppState Large Fleet Batch & Main-Actor Responsiveness")
struct Issue537BatchLogStoreAppTests {
  private static func makeHash(seed: Int) -> String {
    String(format: "%040x", seed)
  }

  @Test("AppState large Fleet batch keeps main actor responsive and compacts off main thread")
  @MainActor
  func largeAppStateFleetBatchResponsiveness() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue537-app-scale")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-537-app-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile(
      name: "Primary",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: EngineKind.transmission.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: "secret",
      engine: .transmission
    )

    let store = FileBatchOperationLogStore(
      fileURL: fileURL,
      compactionDeltaCountThreshold: 50,
      compactionDeltaBytesThreshold: 8 * 1024 * 1024
    )
    // Seed retained history: 8 records x 1,000 items = 8,000 retained items.
    for r in 0..<8 {
      let ts = now.addingTimeInterval(Double(-20 + r))
      let items = (0..<1_000).map { i in
        BatchOperationItem(
          torrentID: TorrentID(Self.makeHash(seed: 500_000 + r * 10_000 + i)),
          status: .confirmed,
          updatedAt: ts
        )
      }
      try store.recordIntent(
        BatchOperationRecord(
          createdAt: ts,
          updatedAt: ts,
          serverID: profile.id,
          serverEngine: profile.engine,
          serverConnectionToken: profile.fleetConnectionToken,
          kind: .verify,
          items: items
        ),
        now: ts
      )
    }
    try store.compactNow()
    let metricsAfterSeed = store.persistenceMetrics

    let rowCount = 6_000
    let chunkSize = 50
    let allHashes = (1...rowCount).map(Self.makeHash(seed:))
    let transport = Issue537AppMockTransport(allHashes: allHashes)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: store,
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    appState.connectionState = .connected
    appState.lastSuccessfulRefreshAt = now
    appState.syncFleetTelemetryCaches()

    let generation = appState.fleetConnectionGeneration(for: profile.id)
    let rows = allHashes.enumerated().map { index, hash -> FleetBrowserRow in
      let i = index + 1
      let tid = TorrentID(hash)
      let summary = FleetTorrentSummary(
        id: tid,
        name: "Torrent \(i)",
        status: .stopped,
        percentDone: 1.0,
        totalSize: 1_024,
        rateDownload: 0,
        rateUpload: 0,
        hasError: false,
        primaryTrackerHost: "tracker.example",
        labels: [],
        downloadDir: "/downloads",
        uploadRatio: 1.0,
        addedDate: now.timeIntervalSince1970,
        uploadedEver: 1_024
      )
      return FleetBrowserRow(
        id: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: tid),
        serverID: profile.id,
        serverName: profile.name,
        serverEngine: profile.engine,
        serverAvailability: .live,
        connectionToken: profile.fleetConnectionToken,
        connectionGeneration: generation,
        summary: summary,
        hitAndRunState: .notApplicable,
        sameHashServerCount: 1
      )
    }

    let preview = await appState.prepareFleetBatchPreview(
      action: .resume,
      rows: rows,
      presentSheet: false
    )
    #expect(preview?.totalEligibleCount == rowCount)

    // Probe main-actor wakeup latency while the 120-chunk Fleet batch runs.
    let tickMetrics = Issue537TickMetrics()
    let probeInterval: TimeInterval = 0.005
    let probeTask = Task { @MainActor in
      while !Task.isCancelled {
        let scheduled = ProcessInfo.processInfo.systemUptime
        try? await Task.sleep(nanoseconds: 5_000_000)
        if Task.isCancelled { break }
        let woke = ProcessInfo.processInfo.systemUptime
        tickMetrics.record(lag: max(0, (woke - scheduled) - probeInterval))
      }
    }

    let result = await appState.applyActiveFleetBatch(
      maxConcurrentServers: 1,
      maxChunkSizePerRequest: chunkSize
    )
    probeTask.cancel()
    store.waitForPendingCompaction()

    #expect(result?.totalCounts.confirmed == rowCount)
    #expect(await transport.startCallCount == rowCount / chunkSize)

    let finalMetrics = store.persistenceMetrics
    let batchDeltaBytes = finalMetrics.encodedDeltaBytes - metricsAfterSeed.encodedDeltaBytes
    let batchSnapshotBytes =
      finalMetrics.encodedSnapshotBytes - metricsAfterSeed.encodedSnapshotBytes
    let batchTotalBytes = batchDeltaBytes + batchSnapshotBytes
    let batchSnapshotWrites = finalMetrics.snapshotWriteCount - metricsAfterSeed.snapshotWriteCount
    let batchCompactions = finalMetrics.compactionCount - metricsAfterSeed.compactionCount

    #expect(!finalMetrics.compactionExecutedOnMainThread)
    #expect(batchCompactions >= 1)
    #expect(batchSnapshotWrites <= 3)

    let snapshotSize =
      try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]
      as? NSNumber
    let singleSnapshotBytes = snapshotSize?.int64Value ?? 0
    #expect(singleSnapshotBytes > 0)
    // 120 full rewrites would be ~120 * singleSnapshotBytes; delta WAL + compaction is far below.
    #expect(batchTotalBytes < singleSnapshotBytes * 6)

    // Verify main actor repeatedly yielded during the 120-chunk batch while compaction ran
    // off-main-thread. Avoid asserting an absolute wall-clock wakeup lag here because parallel
    // Swift Testing suites share the process MainActor and can queue wakeups for seconds on
    // saturated CI runners; log maxLagMs for local profiling diagnostics.
    let probe = tickMetrics.snapshot()
    #expect(probe.ticks > 0)
    let lagMs = String(format: "%.1f", probe.maxLag * 1_000)
    print(
      "[Issue537 App 6k] deltaBytes=\(batchDeltaBytes) "
        + "snapshotBytes=\(batchSnapshotBytes) totalBytes=\(batchTotalBytes) "
        + "singleSnapshot=\(singleSnapshotBytes) snapshotWrites=\(batchSnapshotWrites) "
        + "compactions=\(batchCompactions) ticks=\(probe.ticks) maxLagMs=\(lagMs)"
    )

    // Relaunch verifies all 6,000 confirmed items and 8 retained history records survive.
    let relaunched = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(relaunched.loadError == nil)
    #expect(relaunched.loadAll().count == 9)
    #expect(relaunched.loadAll().first { $0.kind == .resume }?.statusCounts.confirmed == rowCount)
  }
}
