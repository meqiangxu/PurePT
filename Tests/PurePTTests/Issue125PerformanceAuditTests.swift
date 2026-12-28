import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue125Clock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  var now: Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      current = current.addingTimeInterval(seconds)
    }
  }
}

private final class Issue125MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var uploadedTotal: Int64
  private var downloadedTotal: Int64
  private var torrentGetCount: Int = 0
  private var torrentAddCount: Int = 0
  private var freeSpaceDelayNanoseconds: UInt64 = 0
  private var freeSpaceBytes: Int64 = 500_000_000_000
  private var freeSpaceStartedCount: Int = 0
  private var freeSpaceCompletedCount: Int = 0
  private var freeSpaceCancelledCount: Int = 0

  init(uploadedTotal: Int64 = 1_000, downloadedTotal: Int64 = 500) {
    self.uploadedTotal = uploadedTotal
    self.downloadedTotal = downloadedTotal
  }

  func setTotals(uploaded: Int64, downloaded: Int64) {
    lock.withLock {
      uploadedTotal = uploaded
      downloadedTotal = downloaded
    }
  }

  func setFreeSpace(bytes: Int64, delayNanoseconds: UInt64 = 0) {
    lock.withLock {
      freeSpaceBytes = bytes
      freeSpaceDelayNanoseconds = delayNanoseconds
    }
  }

  func counts() -> (torrentGet: Int, torrentAdd: Int) {
    lock.withLock { (torrentGetCount, torrentAddCount) }
  }

  func freeSpaceCounts() -> (started: Int, completed: Int, cancelled: Int) {
    lock.withLock {
      (freeSpaceStartedCount, freeSpaceCompletedCount, freeSpaceCancelledCount)
    }
  }

  func resetCounts() {
    lock.withLock {
      torrentGetCount = 0
      torrentAddCount = 0
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let (up, down, delayNs, freeBytes) = lock.withLock {
      if method == "torrent-get" {
        torrentGetCount += 1
      } else if method == "torrent-add" {
        torrentAddCount += 1
      }
      return (uploadedTotal, downloadedTotal, freeSpaceDelayNanoseconds, freeSpaceBytes)
    }

    if method == "free-space" {
      lock.withLock { freeSpaceStartedCount += 1 }
      if delayNs > 0 {
        do {
          try await Task.sleep(nanoseconds: delayNs)
        } catch {
          lock.withLock { freeSpaceCancelledCount += 1 }
          throw error
        }
      }
      lock.withLock { freeSpaceCompletedCount += 1 }
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "session-stats":
      let json = """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 100,
            "cumulative-stats": {
              "uploadedBytes": \(up),
              "downloadedBytes": \(down),
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 3600
            },
            "current-stats": {
              "uploadedBytes": \(up),
              "downloadedBytes": \(down),
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 3600
            }
          }
        }
        """
      return (Data(json.utf8), okResponse)

    case "torrent-get":
      let json = """
        {
          "result": "success",
          "arguments": {
            "torrents": [
              {
                "id": 1,
                "hashString": "abc123",
                "name": "Ubuntu.24.04.ISO",
                "status": 6,
                "totalSize": 1073741824,
                "sizeWhenDone": 1073741824,
                "leftUntilDone": 0,
                "percentDone": 1.0,
                "rateDownload": 0,
                "rateUpload": 100,
                "uploadedEver": \(up),
                "downloadedEver": \(down),
                "uploadRatio": 2.0,
                "eta": -1,
                "addedDate": 1700000000,
                "doneDate": 1700000100,
                "activityDate": 1700000200,
                "secondsSeeding": 3600,
                "isFinished": true,
                "isPrivate": true,
                "downloadDir": "/downloads",
                "error": 0,
                "errorString": "",
                "trackerStats": [
                  {
                    "host": "https://tracker.example.org:443",
                    "announce": "https://tracker.example.org/announce?passkey=secret",
                    "lastAnnounceSucceeded": true,
                    "lastAnnounceResult": "Success",
                    "seederCount": 10,
                    "leecherCount": 0
                  }
                ]
              }
            ]
          }
        }
        """
      return (Data(json.utf8), okResponse)

    case "session-get":
      let json = """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """
      return (Data(json.utf8), okResponse)

    case "free-space":
      let json = """
        {
          "result": "success",
          "arguments": {
            "path": "/downloads",
            "size-bytes": \(freeBytes)
          }
        }
        """
      return (Data(json.utf8), okResponse)

    case "torrent-add":
      let args = bodyObj?["arguments"] as? [String: Any]
      let hasMetainfo = args?["metainfo"] != nil
      let name = hasMetainfo ? "RSS.Torrent.Item" : "RSS.Magnet.Item"
      let id = abs(name.hashValue) % 10_000 + 10
      let json = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": \(id),
              "name": "\(name)",
              "hashString": "hash_\(id)"
            }
          }
        }
        """
      return (Data(json.utf8), okResponse)

    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

private final class CountingPushSecretStore: PushSecretStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var secrets: [String: String] = [:]
  private(set) var loadCount: Int = 0

  func saveSecret(_ secret: String, forKey key: String) throws {
    lock.withLock { secrets[key] = secret }
  }

  func loadSecret(forKey key: String) throws -> String? {
    lock.withLock {
      loadCount += 1
      return secrets[key]
    }
  }

  func deleteSecret(forKey key: String) throws {
    lock.withLock { _ = secrets.removeValue(forKey: key) }
  }
}

private final class RecordingPushHTTPTransport: PushHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [URLRequest] = []
  private let delayNanoseconds: UInt64

  init(delayNanoseconds: UInt64 = 0) {
    self.delayNanoseconds = delayNanoseconds
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if delayNanoseconds > 0 {
      try await Task.sleep(nanoseconds: delayNanoseconds)
    }
    lock.withLock { requests.append(request) }
    guard let url = request.url ?? URL(string: "https://push.example.invalid") else {
      throw URLError(.badURL)
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data("ok".utf8), response)
  }

  var requestCount: Int {
    lock.withLock { requests.count }
  }
}

private final class MockRSSHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var responses: [String: Data] = [:]

  func setResponse(_ data: Data, for urlString: String) {
    lock.withLock { responses[urlString] = data }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url ?? URL(string: "https://rss.example.invalid") else {
      throw URLError(.badURL)
    }
    let data = lock.withLock { responses[url.absoluteString] }
    guard let data else {
      throw URLError(.fileDoesNotExist)
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

@Suite("Issue 125 Performance Audit")
struct Issue125PerformanceAuditTests {
  private func makeProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000125") ?? UUID(),
      name: "PerfServer",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      downloadDirPresets: []
    )
  }

  @MainActor
  @Test("Unchanged consecutive polls skip seedingAnalytics recompute and quota scans when disabled")
  func pollThrottlesAnalyticsAndSkipsDisabledQuota() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue125-poll-throttle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = Issue125Clock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue125MockRPCTransport()
    let appState = AppState(
      profiles: [makeProfile()],
      selectedProfileID: makeProfile().id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now }
    )
    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(isEnabled: false)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    let countAfterInitial = appState.seedingAnalyticsRecomputeCountForTesting
    let snapshotCountAfterInitial = appState.seedingAnalyticsSnapshotCountForTesting
    #expect(countAfterInitial == 1)
    #expect(snapshotCountAfterInitial == 1)

    // 2s later with small delta (< 10 MiB): should NOT recompute or assemble seedingAnalytics
    clock.advance(by: 2)
    transport.setTotals(uploaded: 2_000, downloaded: 500)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == countAfterInitial)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotCountAfterInitial)

    // 61s later exceeds deltaSyncMaxAge, so a full sync runs and updates uploadedEver.
    // The aggregation rebuilds once on that full sync and is reused across later deltas.
    clock.advance(by: 61)
    transport.setTotals(uploaded: 3_000, downloaded: 500)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    let countAfterFullSync = appState.seedingAnalyticsRecomputeCountForTesting
    #expect(countAfterFullSync == countAfterInitial + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotCountAfterInitial + 1)

    // 2s later with >= 10 MiB byte delta is throttled until minimum cooldown elapses
    clock.advance(by: 2)
    transport.setTotals(uploaded: 3_000 + 12 * 1_048_576, downloaded: 500)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == countAfterFullSync)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotCountAfterInitial + 1)

    // Once minimum byte-delta cooldown (30s) elapses, recording triggers immediately
    // without rebuilding the tracker aggregation again.
    clock.advance(by: AppState.transferHistoryMinByteDeltaInterval - 2)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == countAfterFullSync)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotCountAfterInitial + 2)
  }

  @Test("ServerTransferHistory upsert handles O(1) tail no-op, append, and out-of-order")
  func transferHistoryUpsertTailAndOrder() {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let calendar = Calendar(identifier: .gregorian)
    let analytics = SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(
        uploadedBytes: 1_000,
        downloadedBytes: 500,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 100
      ),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 2_000,
      totalLoadedSizeBytes: 2_000,
      totalLoadedUploadedBytes: 1_000,
      totalLoadedDownloadedBytes: 500,
      trackerBreakdown: []
    )

    var history = ServerTransferHistory.empty
    let first = history.recordChange(analytics: analytics, at: t0, calendar: calendar)
    #expect(first.insertedBucket)
    #expect(first.didChange)

    // Same bucket, identical metrics, newer timestamp -> didChange == false
    let second = history.recordChange(
      analytics: analytics,
      at: t0.addingTimeInterval(5),
      calendar: calendar
    )
    #expect(!second.insertedBucket)
    #expect(!second.didChange)

    // Next hour -> tail append
    let third = history.recordChange(
      analytics: analytics,
      at: t0.addingTimeInterval(3_600),
      calendar: calendar
    )
    #expect(third.insertedBucket)
    #expect(third.didChange)
    #expect(history.hourlySnapshots.count == 2)

    // Out-of-order earlier hour -> sorted order preserved
    let earlier = history.recordChange(
      analytics: analytics,
      at: t0.addingTimeInterval(-3_600),
      calendar: calendar
    )
    #expect(earlier.insertedBucket)
    #expect(earlier.didChange)
    #expect(history.hourlySnapshots.count == 3)
    #expect(history.hourlySnapshots[0].bucketStart < history.hourlySnapshots[1].bucketStart)
    #expect(history.hourlySnapshots[1].bucketStart < history.hourlySnapshots[2].bucketStart)
  }

  @Test("FileTransferHistoryStore async load merges early in-memory records and flushes cleanly")
  func asyncTransferHistoryStoreMergesAndFlushes() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue125-history-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("history.json")
    let serverID = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    let analyticsDisk = SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(
        uploadedBytes: 100,
        downloadedBytes: 50,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 10
      ),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 200,
      totalLoadedSizeBytes: 200,
      totalLoadedUploadedBytes: 100,
      totalLoadedDownloadedBytes: 50,
      trackerBreakdown: []
    )
    let initialStore = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 0,
      loadSynchronously: true
    )
    initialStore.record(analytics: analyticsDisk, for: serverID, at: t0)
    initialStore.flush()

    // Async load store: record a newer bucket before background load finishes
    let asyncStore = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 600,
      loadSynchronously: false
    )
    let analyticsNew = SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(
        uploadedBytes: 500,
        downloadedBytes: 100,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 20
      ),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 200,
      totalLoadedSizeBytes: 200,
      totalLoadedUploadedBytes: 500,
      totalLoadedDownloadedBytes: 100,
      trackerBreakdown: []
    )
    asyncStore.record(analytics: analyticsNew, for: serverID, at: t0.addingTimeInterval(3_600))
    await asyncStore.loadInitialArchiveIfNeeded()
    asyncStore.flush()

    // Decode directly from disk to verify early record did not overwrite initial disk bucket.
    let diskData = try Data(contentsOf: fileURL)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let diskArchive = try decoder.decode(TransferHistoryArchive.self, from: diskData)
    #expect(diskArchive.servers[serverID.uuidString]?.hourlySnapshots.count == 2)

    let merged = asyncStore.history(for: serverID)
    #expect(merged.hourlySnapshots.count == 2)
    asyncStore.flushAsync()
    asyncStore.flush()

    let reloaded = FileTransferHistoryStore(fileURL: fileURL, loadSynchronously: true)
    #expect(reloaded.history(for: serverID).hourlySnapshots.count == 2)
  }

  @MainActor
  @Test("AppState exportSeedingReportAsync writes CSV atomically off MainActor")
  func asyncExportSeedingReport() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue125-export")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue125-export-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let appState = AppState(
      profiles: [makeProfile()],
      selectedProfileID: makeProfile().id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let outURL = tempDir.appendingPathComponent("report.csv")
    let ok = await L10n.withLanguageMode(.english) {
      await appState.exportSeedingReportAsync(scope: .trackerStatistics, format: .csv, to: outURL)
    }
    #expect(ok)
    #expect(FileManager.default.fileExists(atPath: outURL.path))
    let contents = try String(contentsOf: outURL, encoding: .utf8)
    #expect(!contents.isEmpty)
  }

  @Test("PushNotificationEventTracker coalesces >3 tracker errors per host and redacts")
  func pushTrackerErrorBurstCoalescing() throws {
    let serverID = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    var settings = PushNotificationSettings()
    settings.isEnabled = true
    settings.triggers.notifyOnPersistentTrackerError = true
    settings.triggers.trackerErrorGraceMinutes = 1
    settings.channels = [
      PushChannelConfig(name: "Webhook", kind: .genericWebhook, isEnabled: true)
    ]

    func makeTorrent(id: Int, host: String, error: String) throws -> Torrent {
      let json = """
        {
          "id": \(id),
          "hashString": "hash-\(id)",
          "name": "Release.\(id).?passkey=supersecret123",
          "status": 6,
          "totalSize": 1000,
          "sizeWhenDone": 1000,
          "leftUntilDone": 0,
          "percentDone": 1.0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadedEver": 0,
          "downloadedEver": 0,
          "uploadRatio": 0.0,
          "eta": -1,
          "addedDate": 1700000000,
          "doneDate": 1700000000,
          "activityDate": 1700000000,
          "secondsSeeding": 60,
          "isFinished": true,
          "isPrivate": true,
          "downloadDir": "/downloads",
          "error": 2,
          "errorString": "\(error)",
          "trackerStats": [
            {
              "id": 1,
              "announce": "https://\(host)/announce?passkey=supersecret123",
              "scrape": "",
              "host": "\(host)",
              "tier": 0,
              "lastAnnounceSucceeded": false,
              "lastAnnounceResult": "\(error)",
              "lastAnnounceTime": 1700000000,
              "lastAnnouncePeerCount": 0,
              "nextAnnounceTime": 1700000600
            }
          ]
        }
        """
      return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
    }

    // 3 errors on host -> 3 individual events
    var tracker3 = PushNotificationEventTracker()
    let torrents3 = try (1...3).map {
      try makeTorrent(id: $0, host: "tracker.one.org", error: "Failure ?passkey=secret")
    }
    _ = tracker3.processTorrentSnapshot(
      torrents3,
      serverID: serverID,
      profileName: "Seedbox",
      hitAndRunPolicy: HitAndRunPolicy(),
      settings: settings,
      now: t0
    )
    let events3 = tracker3.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Seedbox",
      settings: settings,
      now: t0.addingTimeInterval(120)
    )
    #expect(events3.count == 3)

    // 5 errors on host -> 1 coalesced event, redacted, no re-fire on subsequent tick
    var tracker5 = PushNotificationEventTracker()
    let torrents5 = try (1...5).map {
      try makeTorrent(id: $0, host: "tracker.burst.org", error: "Timeout ?passkey=topsecret999")
    }
    _ = tracker5.processTorrentSnapshot(
      torrents5,
      serverID: serverID,
      profileName: "Seedbox",
      hitAndRunPolicy: HitAndRunPolicy(),
      settings: settings,
      now: t0
    )
    let events5 = tracker5.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Seedbox",
      settings: settings,
      now: t0.addingTimeInterval(120)
    )
    try #require(events5.count == 1)
    #expect(events5[0].body.contains("5"))
    #expect(!events5[0].body.contains("topsecret999"))
    #expect(!events5[0].body.contains("supersecret123"))

    let idleEvents = tracker5.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Seedbox",
      settings: settings,
      now: t0.addingTimeInterval(180)
    )
    #expect(idleEvents.isEmpty)
  }

  @Test("PushNotificationDispatcher loads channel secrets once per batch")
  func dispatcherPreloadsSecretsOncePerChannel() async throws {
    let secretStore = CountingPushSecretStore()
    let transport = RecordingPushHTTPTransport()
    let dispatcher = PushNotificationDispatcher(transport: transport, secretStore: secretStore)

    let ch1 = PushChannelConfig(
      id: UUID(),
      name: "Chan1",
      kind: .genericWebhook,
      isEnabled: true
    )
    let ch2 = PushChannelConfig(
      id: UUID(),
      name: "Chan2",
      kind: .genericWebhook,
      isEnabled: true
    )
    let secretJSON = try #require(
      String(
        data: try JSONEncoder().encode(
          PushChannelSecrets(webhookURL: "https://example.invalid/hook")
        ),
        encoding: .utf8
      )
    )
    try secretStore.saveSecret(secretJSON, forKey: ch1.id.uuidString)
    try secretStore.saveSecret(secretJSON, forKey: ch2.id.uuidString)

    var settings = PushNotificationSettings()
    settings.isEnabled = true
    settings.channels = [ch1, ch2]

    let events = (0..<10).map { i in
      PushNotificationEvent(
        eventType: .downloadCompleted,
        severity: .info,
        serverID: UUID(),
        serverName: "Server",
        torrentName: "Item \(i)",
        title: "Done",
        subtitle: "Server",
        body: "Completed \(i)",
        timestamp: Date()
      )
    }

    let results = await dispatcher.dispatch(events, settings: settings)
    #expect(results.count == 20)
    #expect(secretStore.loadCount == 2)
    #expect(transport.requestCount == 20)
  }

  @MainActor
  @Test("AppState stopPolling cancels active push dispatch tasks")
  func stopPollingCancelsPushTasks() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue125-push-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue125MockRPCTransport()
    transport.setFreeSpace(bytes: 1_000, delayNanoseconds: 30_000_000_000)

    let ch = PushChannelConfig(
      id: UUID(),
      name: "SlowChan",
      kind: .genericWebhook,
      isEnabled: true
    )
    let secretStore = CountingPushSecretStore()
    let secretJSON = try #require(
      String(
        data: try JSONEncoder().encode(
          PushChannelSecrets(webhookURL: "https://example.invalid/hook")
        ),
        encoding: .utf8
      )
    )
    try secretStore.saveSecret(secretJSON, forKey: ch.id.uuidString)
    let pushTransport = RecordingPushHTTPTransport(delayNanoseconds: 500_000_000)
    let appState = AppState(
      profiles: [makeProfile()],
      selectedProfileID: makeProfile().id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      pushSecretStore: secretStore,
      pushTransport: pushTransport
    )
    var pushSettings = PushNotificationSettings()
    pushSettings.isEnabled = true
    pushSettings.channels = [ch]
    pushSettings.triggers.notifyOnLowDiskSpace = true
    pushSettings.triggers.lowDiskSpaceThresholdGB = 10.0
    appState.pushNotificationSettings = pushSettings

    // refresh returns without blocking on the slow 30s free-space RPC
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState.isConnected)
    #expect(transport.freeSpaceCounts().completed == 0)

    appState.stopPolling()
    await appState.waitForPendingPushDeliveriesForTesting()
    #expect(transport.freeSpaceCounts().completed == 0)
    #expect(pushTransport.requestCount == 0)
  }

  @Test("RSS compiled rules, date cache, early abort, and seen keys optimization")
  func rssOptimizationsAndEarlyAbort() async throws {
    let rule = RSSFilterRule(
      name: "Ubuntu 4K",
      matchMode: .regex,
      includePattern: "Ubuntu 24.04, Debian",
      excludePattern: "ARM64",
      caseSensitive: false,
      minSizeBytes: 500_000_000,
      maxSizeBytes: 5_000_000_000
    )
    let kwRule = RSSFilterRule(
      name: "Ubuntu KW",
      matchMode: .keywords,
      includePattern: "Ubuntu 24.04",
      excludePattern: "ARM64",
      caseSensitive: false,
      minSizeBytes: 500_000_000,
      maxSizeBytes: 5_000_000_000
    )
    let items = [
      RSSFeedItem(title: "Ubuntu 24.04 x86_64", sizeBytes: 2_000_000_000),
      RSSFeedItem(title: "Ubuntu 24.04 ARM64", sizeBytes: 2_000_000_000),
      RSSFeedItem(title: "Ubuntu 24.04 Small", sizeBytes: 100_000),
    ]
    let uncompiled = RSSRuleEngine.evaluateItems(items, rules: [rule, kwRule], seenKeys: [])
    let compiled = RSSRuleEngine.evaluateItems(
      items,
      compiledRules: RSSRuleEngine.compileRules([rule, kwRule]),
      seenKeys: []
    )
    #expect(uncompiled == compiled)
    #expect(compiled[0].matchedRule?.id == kwRule.id)
    #expect(compiled[1].matchedRule == nil)
    #expect(compiled[2].matchedRule == nil)

    // Concurrent date parsing
    let dates = [
      "2026-01-15T12:34:56.789Z",
      "2026-01-15T12:34:56Z",
      "Thu, 15 Jan 2026 12:34:56 +0000",
      "15 Jan 2026 12:34:56 +0000",
    ]
    await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<20 {
        group.addTask {
          dates.allSatisfy { RSSFeedParser.parseRSSDate($0) != nil }
        }
      }
      for await ok in group {
        #expect(ok)
      }
    }

    // Early abort at maxItems = 5 on a 50-item feed
    let xmlItems = (1...50).map { i in
      "<item><title>Item \(i)</title><guid>g-\(i)</guid></item>"
    }.joined()
    let xml = "<rss version=\"2.0\"><channel><title>Test</title>\(xmlItems)</channel></rss>"
    let parsed = try RSSFeedParser.parse(data: Data(xml.utf8), maxItems: 5)
    #expect(parsed.items.count == 5)

    // markSeenKeys deduplicates and caps
    var feed = RSSFeed(name: "Feed", redactedURLPreview: "https://tracker.example.org/rss.xml")
    let keys = (1...2_100).map { "k-\($0)" } + ["k-1", "k-2"]
    feed.markSeenKeys(keys)
    #expect(feed.seenItemKeys.count == RSSFeed.maxSeenItemKeys)
    #expect(feed.seenItemKeys.last == "k-2100")
  }

  @Test("RSSFeedStore file-backed mode migrates legacy UserDefaults and writes off UserDefaults")
  func rssFeedStoreFileMigration() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue125-rss-store")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue125-rss-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("rss-feeds-v1.json")
    let feed = RSSFeed(
      name: "LegacyFeed",
      redactedURLPreview: "https://tracker.example.org/rss.xml"
    )
    let legacyData = try JSONEncoder().encode([feed])
    defaults.set(legacyData, forKey: "PurePT.rssFeeds")

    let store = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: InMemoryCredentialStore(),
      fileURL: fileURL
    )
    let loaded = store.loadFeedsResult()
    #expect(loaded.feeds.count == 1)
    #expect(loaded.feeds.first?.name == "LegacyFeed")
    #expect(defaults.data(forKey: "PurePT.rssFeeds") == nil)
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
  }

  @MainActor
  @Test("AppState pollRSSFeed batches refresh once and clearRSSPreviewCache releases memory")
  func pollRSSFeedBatchesRefreshAndClearsPreview() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue125-rss-poll")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rpcTransport = Issue125MockRPCTransport()
    let rssTransport = MockRSSHTTPTransport()
    let rssCreds = InMemoryCredentialStore()

    let feedURL = "https://tracker.example.org/rss.xml"
    let feed = RSSFeed(
      name: "TrackerRSS",
      redactedURLPreview: "https://tracker.example.org/rss.xml",
      isEnabled: true,
      rules: [
        RSSFilterRule(name: "All", matchMode: .keywords, includePattern: "Linux")
      ],
      hasCompletedInitialBaseline: true
    )
    try rssCreds.savePassword(feedURL, for: feed.id)

    let xml = """
      <rss version="2.0">
        <channel>
          <title>Tracker</title>
          <item>
            <title>Linux.Distro.1</title>
            <guid>id-1</guid>
            <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
          </item>
          <item>
            <title>Linux.Distro.2</title>
            <guid>id-2</guid>
            <link>magnet:?xt=urn:btih:fedcba9876543210fedcba9876543210fedcba98</link>
          </item>
          <item>
            <title>Linux.Distro.3</title>
            <guid>id-3</guid>
            <link>magnet:?xt=urn:btih:1111111111111111111111111111111111111111</link>
          </item>
        </channel>
      </rss>
      """
    rssTransport.setResponse(Data(xml.utf8), for: feedURL)

    let appState = AppState(
      profiles: [makeProfile()],
      selectedProfileID: makeProfile().id,
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: rssCreds,
      rssHTTPTransport: rssTransport
    )
    appState.rssFeeds = [feed]
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    rpcTransport.resetCounts()

    appState.isRSSManagerPresented = true
    let result = await appState.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 3)

    let counts = rpcTransport.counts()
    #expect(counts.torrentAdd == 3)
    #expect(counts.torrentGet == 1)
    #expect(appState.rssPreviewItemsByFeedID[feed.id]?.count == 3)

    appState.clearRSSPreviewCache()
    #expect(appState.rssPreviewItemsByFeedID.isEmpty)
  }

  @Test("TorrentCreator enforces maxPieceCount, single-bencode parity, and async write")
  func torrentCreatorScalingAndSingleBencode() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue125-creator-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // 1. Piece count cap check before allocation
    let fakeInventory = TorrentSourceInventory(
      rootURL: tempDir.appendingPathComponent("huge.bin"),
      name: "huge.bin",
      isDirectory: false,
      entries: [
        TorrentSourceEntry(
          url: tempDir.appendingPathComponent("huge.bin"),
          relativePathComponents: ["huge.bin"],
          sizeBytes: Int64(TorrentCreator.maxPieceCount + 1) * 16_384
        )
      ],
      totalSize: Int64(TorrentCreator.maxPieceCount + 1) * 16_384,
      skippedItemCount: 0
    )
    let tooManyOptions = TorrentCreationOptions(
      inventory: fakeInventory,
      pieceSizeOption: .kib16,
      isPrivate: true
    )
    do {
      _ = try await TorrentCreator.createTorrent(options: tooManyOptions)
      Issue.record("Expected tooManyPieces error")
    } catch let error as TorrentCreationError {
      if case .tooManyPieces(_, let maxCount) = error {
        #expect(maxCount == TorrentCreator.maxPieceCount)
      } else {
        Issue.record("Unexpected error: \(error)")
      }
    }

    // 2. Single-encoded info parity & async write
    let payloadURL = tempDir.appendingPathComponent("sample.bin")
    let payloadData = Data((0..<40_000).map { UInt8($0 & 0xff) })
    try payloadData.write(to: payloadURL)

    let inventory = try await TorrentCreator.scanSource(at: payloadURL)
    let options = TorrentCreationOptions(
      inventory: inventory,
      announceURL: "https://tracker.example.org/announce?passkey=abc",
      pieceSizeOption: .kib16,
      isPrivate: true,
      sourceTag: "PUREPT",
      comment: "Audit test"
    )
    let result = try await TorrentCreator.createTorrent(options: options)
    let parsed = try TorrentFileParser.parse(data: result.torrentData)
    #expect(parsed.infoHash == result.infoHash)
    #expect(parsed.pieceCount == result.pieceCount)
    #expect(parsed.totalSize == Int64(payloadData.count))

    let outURL = tempDir.appendingPathComponent("out.torrent")
    try await TorrentCreator.writeTorrentAsync(result, to: outURL)
    let diskData = try Data(contentsOf: outURL)
    #expect(diskData == result.torrentData)
  }
}
