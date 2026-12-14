import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue53MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String
  private var uploadedTotal: Int64
  private var downloadedTotal: Int64

  init(torrentsJSON: String, uploadedTotal: Int64, downloadedTotal: Int64) {
    self.torrentsJSON = torrentsJSON
    self.uploadedTotal = uploadedTotal
    self.downloadedTotal = downloadedTotal
  }

  func update(torrentsJSON: String, uploadedTotal: Int64, downloadedTotal: Int64) {
    lock.withLock {
      self.torrentsJSON = torrentsJSON
      self.uploadedTotal = uploadedTotal
      self.downloadedTotal = downloadedTotal
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let (torrentsStr, up, down) = lock.withLock {
      (torrentsJSON, uploadedTotal, downloadedTotal)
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
            "uploadSpeed": 1000,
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
      let json = #"{"result":"success","arguments":{"torrents":\#(torrentsStr)}}"#
      return (Data(json.utf8), okResponse)
    case "session-get":
      let json = """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """
      return (Data(json.utf8), okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

private final class Issue53MockNotificationDeliverer: UserNotificationDelivering,
  @unchecked Sendable
{
  private let lock = NSLock()
  private var payloads: [AppNotificationPayload] = []

  var delivered: [AppNotificationPayload] {
    lock.withLock { payloads }
  }

  func authorizationStatus() async -> NotificationAuthorizationState {
    .authorized
  }

  func requestAuthorization() async throws -> Bool {
    true
  }

  func deliver(_ payload: AppNotificationPayload) async throws {
    lock.withLock {
      payloads.append(payload)
    }
  }
}

@Suite("Transfer History, Quota Alerts & Report Export")
struct TransferHistoryAlertsAndExportTests {
  private static func makeTorrent(
    id: Int,
    name: String = "Ubuntu.24.04.ISO",
    status: TorrentStatus = .seed,
    totalSize: Int64 = 4_000_000_000,
    uploadedEver: Int64 = 0,
    downloadedEver: Int64 = 0,
    uploadRatio: Double? = nil,
    errorString: String = "",
    trackerStats: [TrackerStat] = []
  ) -> Torrent {
    let resolvedRatio: Double
    if let uploadRatio {
      resolvedRatio = uploadRatio
    } else if downloadedEver > 0 {
      resolvedRatio = Double(uploadedEver) / Double(downloadedEver)
    } else if uploadedEver > 0 {
      resolvedRatio = -2.0
    } else {
      resolvedRatio = -1.0
    }

    return Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: resolvedRatio,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: -1,
      error: errorString.isEmpty ? 0 : 2,
      errorString: errorString,
      downloadDir: "/Volumes/PT",
      addedDate: 1_733_000_000,
      trackerStats: trackerStats
    )
  }

  private static func makeTrackerStat(
    announce: String,
    host: String = ""
  ) -> TrackerStat {
    TrackerStat(
      id: 0,
      announce: announce,
      host: host,
      tier: 0,
      lastAnnounceSucceeded: true,
      lastAnnounceResult: "Success",
      hasAnnounced: true
    )
  }

  private static func makeCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    return calendar
  }

  // MARK: - 1. Snapshot Store & Retention

  @Test("Hourly and daily bucketing upserts in-bucket and prunes >72h / >365d")
  func testSnapshotBucketingAndRetentionPruning() {
    let calendar = Self.makeCalendar()
    var history = ServerTransferHistory.empty

    let baseDate = Date(timeIntervalSince1970: 1_765_000_800)  // aligned hour
    let t1 = Self.makeTorrent(
      id: 1,
      name: "Secret.Torrent.Title.2025",
      uploadedEver: 2_000_000_000,
      downloadedEver: 1_000_000_000,
      trackerStats: [
        Self.makeTrackerStat(
          announce: "https://tracker.example.org/announce?passkey=SUPERSECRET999"
        )
      ]
    )
    let stats1 = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 1,
      uploadSpeed: 0,
      cumulativeStats: UsageStats(
        uploadedBytes: 2_000_000_000,
        downloadedBytes: 1_000_000_000,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 100
      ),
      currentStats: UsageStats(
        uploadedBytes: 2_000_000_000,
        downloadedBytes: 1_000_000_000,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 100
      )
    )

    let snap1 = SeedingAnalyticsBuilder.build(sessionStats: stats1, torrents: [t1])
    let inserted1 = history.record(analytics: snap1, at: baseDate, calendar: calendar)
    #expect(inserted1 == true)
    #expect(history.hourlySnapshots.count == 1)
    #expect(history.dailySnapshots.count == 1)

    // Same hour upsert
    let sameHour = baseDate.addingTimeInterval(1_200)
    let inserted2 = history.record(analytics: snap1, at: sameHour, calendar: calendar)
    #expect(inserted2 == false)
    #expect(history.hourlySnapshots.count == 1)
    #expect(history.dailySnapshots.count == 1)

    // Advance 80 hours -> hourly > 72h pruned
    let later80h = baseDate.addingTimeInterval(80 * 3_600)
    history.record(analytics: snap1, at: later80h, calendar: calendar)
    #expect(history.hourlySnapshots.count == 1)
    #expect(history.hourlySnapshots[0].bucketStart >= later80h.addingTimeInterval(-72 * 3_600))

    // Advance 400 days -> daily > 365d pruned
    let later400d = baseDate.addingTimeInterval(400 * 86_400)
    history.record(analytics: snap1, at: later400d, calendar: calendar)
    #expect(history.dailySnapshots.count == 1)
  }

  @Test(
    "FileTransferHistoryStore persists atomically, redacts secrets, and recovers from corrupt JSON")
  func testFileStorePersistencePrivacyAndCorruptionRecovery() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-history-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("transfer-history-v1.json")
    let serverID = UUID()
    let secretPasskey = "PASSKEY_DO_NOT_PERSIST_12345"
    let secretTitle = "Confidential.Movie.Title.1080p"

    let torrent = Self.makeTorrent(
      id: 7,
      name: secretTitle,
      uploadedEver: 5_000_000_000,
      downloadedEver: 2_500_000_000,
      trackerStats: [
        Self.makeTrackerStat(
          announce: "https://private.tracker.net:8443/announce.php?passkey=\(secretPasskey)"
        )
      ]
    )
    let analytics = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: [torrent])

    let store = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 0)
    store.record(
      analytics: analytics, for: serverID, at: Date(timeIntervalSince1970: 1_765_000_000))
    store.flush()

    let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(rawJSON.contains("private.tracker.net"))
    #expect(!rawJSON.contains(secretPasskey))
    #expect(!rawJSON.contains(secretTitle))
    #expect(!rawJSON.contains("announce.php"))

    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 0)
    let loadedHistory = reloaded.history(for: serverID)
    #expect(loadedHistory.hourlySnapshots.count == 1)
    #expect(loadedHistory.hourlySnapshots[0].trackers.first?.trackerHost == "private.tracker.net")

    reloaded.removeHistory(for: serverID)
    reloaded.flush()
    let afterDelete = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 0)
    #expect(afterDelete.history(for: serverID) == .empty)

    // Corrupt JSON recovery
    try Data("{broken json".utf8).write(to: fileURL, options: [.atomic])
    let recovered = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 0)
    #expect(recovered.history(for: serverID) == .empty)
  }

  @Test("SeriesBuilder clamps counter resets to 0 delta and maps infinite/unknown ratios to nil")
  func testSeriesBuilderClampsResetsAndNonFiniteRatios() {
    let calendar = Self.makeCalendar()
    let t0 = Date(timeIntervalSince1970: 1_765_000_800)
    let t1 = t0.addingTimeInterval(3_600)
    let t2 = t1.addingTimeInterval(3_600)

    let snap0 = TransferHistorySnapshot(
      bucketStart: t0,
      recordedAt: t0,
      uploadedBytes: 1_000,
      downloadedBytes: 0,
      seedingFootprintBytes: 500,
      torrentCount: 1,
      trackers: []
    )
    let snap1 = TransferHistorySnapshot(
      bucketStart: t1,
      recordedAt: t1,
      uploadedBytes: 500,  // counter reset (less than 1_000)
      downloadedBytes: 250,
      seedingFootprintBytes: 500,
      torrentCount: 1,
      trackers: []
    )
    let snap2 = TransferHistorySnapshot(
      bucketStart: t2,
      recordedAt: t2,
      uploadedBytes: 1_500,
      downloadedBytes: 500,
      seedingFootprintBytes: 500,
      torrentCount: 1,
      trackers: []
    )

    let history = ServerTransferHistory(hourlySnapshots: [snap0, snap1, snap2], dailySnapshots: [])
    let summary = TransferHistorySeriesBuilder.build(
      from: history,
      range: .day24h,
      trackerHost: nil,
      now: t2,
      calendar: calendar
    )

    #expect(summary.points.count == 3)
    #expect(summary.points[0].uploadedDeltaBytes == 0)
    #expect(summary.points[0].weightedRatio == nil)  // infinite ratio -> nil
    #expect(summary.points[1].uploadedDeltaBytes == 0)  // reset clamped to 0
    #expect(summary.points[1].downloadedDeltaBytes == 250)
    #expect(summary.points[2].uploadedDeltaBytes == 1_000)
    #expect(summary.points[2].downloadedDeltaBytes == 250)
    #expect(summary.totalUploadedDeltaBytes == 1_000)
    #expect(summary.totalDownloadedDeltaBytes == 500)
    #expect(summary.netDeltaBytes == 500)
    #expect(summary.latestRatio == 3.0)
  }

  @Test("AppState.makeForLaunch smoke test uses InMemoryTransferHistoryStore")
  @MainActor
  func testSmokeTestIsolationIncludesTransferHistoryStore() throws {
    let defaults = try TestUserDefaults.makeIsolated(scope: "issue53-smoke")
    defer { TestUserDefaults.cleanup(defaults: defaults.defaults, suiteName: defaults.suiteName) }

    let state = AppState.makeForLaunch(
      environment: ["PUREPT_SMOKE_TEST": "1"],
      deferInteractiveStartup: true,
      smokeUserDefaults: defaults.defaults
    )
    #expect(state.isSmokeIsolatedForTesting == true)
  }

  // MARK: - 2. Tracker Quota Alerts & Notifications

  @Test("TrackerQuotaAlertPolicy.bytes(fromGiB:) clamps huge, negative, and non-finite inputs")
  func testPolicyBytesFromGiBNumericSafety() {
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: 1.0) == 1_073_741_824)
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: -5.0) == 0)
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: .nan) == 0)
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: .infinity) == 0)
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: -.infinity) == 0)
    #expect(
      TrackerQuotaAlertPolicy.bytes(fromGiB: 99_999_999_999)
        == TrackerQuotaAlertPolicy.maxAllowedByteBudget
    )
    #expect(
      TrackerQuotaAlertPolicy.bytes(fromGiB: 1e20, minimumGiB: 0.1)
        == TrackerQuotaAlertPolicy.maxAllowedByteBudget
    )
    #expect(TrackerQuotaAlertPolicy.bytes(fromGiB: 0.0, minimumGiB: 0.1) == 107_374_182)
  }

  @Test("TrackerQuotaAlertEvaluator respects policy toggle, thresholds, and edge cases")
  func testQuotaAlertEvaluatorRules() {
    let lowRatioTorrent = Self.makeTorrent(
      id: 1,
      name: "LowRatioRelease",
      uploadedEver: 500_000_000,
      downloadedEver: 2_000_000_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://alpha.tracker.org/announce")]
    )
    let belowMinDownloadTorrent = Self.makeTorrent(
      id: 2,
      name: "SmallDownload",
      uploadedEver: 0,
      downloadedEver: 100_000_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://beta.tracker.org/announce")]
    )
    let zeroUploadLargeTorrent = Self.makeTorrent(
      id: 3,
      name: "HugeLeech",
      uploadedEver: 0,
      downloadedEver: 15_000_000_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://gamma.tracker.org/announce")]
    )
    let infiniteRatioTorrent = Self.makeTorrent(
      id: 4,
      name: "FreeleechSeed",
      uploadedEver: 5_000_000_000,
      downloadedEver: 0,
      trackerStats: [Self.makeTrackerStat(announce: "https://delta.tracker.org/announce")]
    )

    let torrents = [
      lowRatioTorrent,
      belowMinDownloadTorrent,
      zeroUploadLargeTorrent,
      infiniteRatioTorrent,
    ]
    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: torrents)

    // Disabled policy -> 0 alerts
    let disabledPolicy = TrackerQuotaAlertPolicy(isEnabled: false)
    #expect(
      TrackerQuotaAlertEvaluator.evaluate(
        snapshot: snapshot,
        torrents: torrents,
        policy: disabledPolicy
      ).isEmpty
    )

    // Enabled policy
    let enabledPolicy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 1_073_741_824,
      maxTorrentDownloadWithoutUploadBytes: 10_737_418_240
    )
    let alerts = TrackerQuotaAlertEvaluator.evaluate(
      snapshot: snapshot,
      torrents: torrents,
      policy: enabledPolicy
    )

    // Should trigger low-ratio for alpha.tracker.org and gamma.tracker.org,
    // plus zero-upload for HugeLeech.
    #expect(alerts.contains(where: { $0.id == "low-ratio:alpha.tracker.org" }))
    #expect(!alerts.contains(where: { $0.id == "low-ratio:beta.tracker.org" }))
    #expect(!alerts.contains(where: { $0.id == "low-ratio:delta.tracker.org" }))
    #expect(
      alerts.contains(where: { $0.id == "dl-no-ul:\(zeroUploadLargeTorrent.stableIdentityKey)" }))
  }

  @Test("NotificationEventTracker edge-triggers quota alerts and decodes legacy settings")
  func testQuotaAlertNotificationEdgeTriggeringAndLegacySettings() throws {
    let legacyJSON = Data(#"{"isEnabled":true,"notifyOnDownloadCompleted":false}"#.utf8)
    let decodedSettings = try JSONDecoder().decode(NotificationSettings.self, from: legacyJSON)
    #expect(decodedSettings.isEnabled == true)
    #expect(decodedSettings.notifyOnDownloadCompleted == false)
    #expect(decodedSettings.notifyOnQuotaAlert == true)

    var tracker = NotificationEventTracker()
    let alert = TrackerQuotaAlert(
      id: "low-ratio:alpha.tracker.org",
      severity: .warning,
      kind: .lowTrackerRatio(
        trackerHost: "alpha.tracker.org",
        weightedRatio: 0.4,
        threshold: 1.0,
        uploadedBytes: 400,
        downloadedBytes: 1_000
      ),
      title: "Low tracker ratio on alpha.tracker.org",
      subtitle: "Ratio 0.40 (below 1.00)",
      detail: "Uploaded 400 B / Downloaded 1,000 B"
    )

    // First poll: fires once
    let first = tracker.processQuotaAlerts(
      [alert],
      profileName: "Seedbox",
      settings: decodedSettings
    )
    #expect(first.count == 1)
    #expect(first[0].category == .trackerQuotaAlert)

    // Second poll with same alert: suppressed
    let second = tracker.processQuotaAlerts(
      [alert],
      profileName: "Seedbox",
      settings: decodedSettings
    )
    #expect(second.isEmpty)

    // Alert resolves
    let resolved = tracker.processQuotaAlerts(
      [],
      profileName: "Seedbox",
      settings: decodedSettings
    )
    #expect(resolved.isEmpty)

    // Re-breaches: fires again
    let rebreach = tracker.processQuotaAlerts(
      [alert],
      profileName: "Seedbox",
      settings: decodedSettings
    )
    #expect(rebreach.count == 1)
  }

  @Test("AppState refresh records transferHistory, evaluates quota alerts, and notifies")
  @MainActor
  func testAppStateRefreshIntegration() async throws {
    let defaults = try TestUserDefaults.makeIsolated(scope: "issue53-refresh")
    defer { TestUserDefaults.cleanup(defaults: defaults.defaults, suiteName: defaults.suiteName) }

    let torrentsJSON = """
      [
        {
          "id": 10,
          "name": "Linux.Distro.ISO",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 5000000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 1000,
          "uploadRatio": 0.2,
          "uploadedEver": 400000000,
          "downloadedEver": 2000000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/PT",
          "addedDate": 1733000000,
          "trackerStats": [
            {
              "id": 0,
              "announce": "https://hd.example.org/announce?passkey=SECRET_KEY_XYZ",
              "host": "hd.example.org",
              "tier": 0,
              "lastAnnounceSucceeded": true,
              "lastAnnounceResult": "Success",
              "hasAnnounced": true
            }
          ]
        }
      ]
      """
    let transport = Issue53MockRPCTransport(
      torrentsJSON: torrentsJSON,
      uploadedTotal: 400_000_000,
      downloadedTotal: 2_000_000_000
    )
    let deliverer = Issue53MockNotificationDeliverer()
    let store = InMemoryTransferHistoryStore()
    let profile = ServerProfile(
      id: UUID(),
      name: "Lab",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults.defaults,
      autoStartPolling: false,
      notificationDeliverer: deliverer,
      transferHistoryStore: store
    )
    state.notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: false,
      notifyOnTrackerError: false,
      notifyOnDaemonDisconnected: false,
      notifyOnQuotaAlert: true
    )
    state.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 1_000_000_000,
      maxTorrentDownloadWithoutUploadBytes: 10_000_000_000
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)

    #expect(state.transferHistory.hourlySnapshots.count == 1)
    #expect(state.activeQuotaAlerts.count == 1)
    #expect(state.activeQuotaAlerts[0].id == "low-ratio:hd.example.org")
    #expect(deliverer.delivered.count == 1)
    #expect(deliverer.delivered[0].category == .trackerQuotaAlert)
    #expect(!deliverer.delivered[0].body.contains("SECRET_KEY_XYZ"))
  }

  // MARK: - 3. CSV & JSON Export

  @Test(
    "SeedingReportExporter handles CSV formula neutralization, non-finite ratios, and redaction")
  func testExporterCSVJSONSafetyAndRedaction() throws {
    let secretPasskey = "TOPSECRET_PASSKEY_987654"
    let secretPassword = "RPC_PASSWORD_DO_NOT_LEAK"
    let profile = ServerProfile(
      id: UUID(),
      name: "Main Server",
      host: "seedbox.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      password: secretPassword
    )

    let trickyTorrent = Self.makeTorrent(
      id: 42,
      name: "=HYPERLINK(\"http://evil.invalid\",\"Click, \"\"Here\"\"\")\nNextLine",
      uploadedEver: 5_000_000_000,
      downloadedEver: 0,
      uploadRatio: -2.0,  // infinite
      errorString: "Failed: https://user:secretpass@tracker.pt/announce?passkey=\(secretPasskey)",
      trackerStats: [
        Self.makeTrackerStat(
          announce: "https://tracker.pt/announce?passkey=\(secretPasskey)"
        )
      ]
    )
    let unknownRatioTorrent = Self.makeTorrent(
      id: 43,
      name: "+SUM(A1:A2)",
      uploadedEver: 0,
      downloadedEver: 0,
      uploadRatio: -1.0,  // unknown
      trackerStats: []
    )

    let torrents = [trickyTorrent, unknownRatioTorrent]
    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: torrents)

    // 1. Tracker Statistics JSON (no non-conforming float error for -2.0 / -1.0)
    let trackerJSONData = try SeedingReportExporter.exportData(
      scope: .trackerStatistics,
      format: .json,
      snapshot: snapshot,
      torrents: torrents,
      profile: profile
    )
    let trackerJSON = String(decoding: trackerJSONData, as: UTF8.self)
    #expect(trackerJSON.contains("tracker.pt"))
    #expect(!trackerJSON.contains(secretPasskey))
    #expect(!trackerJSON.contains(secretPassword))

    // 2. Tracker Statistics CSV
    let trackerCSVData = try SeedingReportExporter.exportData(
      scope: .trackerStatistics,
      format: .csv,
      snapshot: snapshot,
      torrents: torrents,
      profile: profile
    )
    let trackerCSV = String(decoding: trackerCSVData, as: UTF8.self)
    #expect(trackerCSV.contains("tracker_host,torrent_count"))
    #expect(trackerCSV.contains("tracker.pt"))
    #expect(!trackerCSV.contains(secretPasskey))

    // 3. Torrent Inventory CSV (formula neutralization + RFC 4180 quoting + redaction)
    let inventoryCSVData = try SeedingReportExporter.exportData(
      scope: .torrentInventory,
      format: .csv,
      snapshot: snapshot,
      torrents: torrents,
      profile: profile
    )
    let inventoryCSV = String(decoding: inventoryCSVData, as: UTF8.self)
    #expect(inventoryCSV.contains("'=HYPERLINK("))
    #expect(inventoryCSV.contains("'+SUM(A1:A2)"))
    #expect(!inventoryCSV.contains(secretPasskey))
    #expect(!inventoryCSV.contains(secretPassword))
    #expect(!inventoryCSV.contains("secretpass"))

    // 4. Torrent Inventory JSON
    let inventoryJSONData = try SeedingReportExporter.exportData(
      scope: .torrentInventory,
      format: .json,
      snapshot: snapshot,
      torrents: torrents,
      profile: profile
    )
    let inventoryJSON = String(decoding: inventoryJSONData, as: UTF8.self)
    #expect(inventoryJSON.contains("\"ratioDisplay\" : \"∞\""))
    #expect(!inventoryJSON.contains(secretPasskey))
    #expect(!inventoryJSON.contains(secretPassword))
  }

  @Test("AppState.exportSeedingReport writes atomically and shows localized notice")
  @MainActor
  func testAppStateExportReportWritesFileAndShowsNotice() throws {
    let defaults = try TestUserDefaults.makeIsolated(scope: "issue53-export")
    defer { TestUserDefaults.cleanup(defaults: defaults.defaults, suiteName: defaults.suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-export-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let state = AppState(
      userDefaults: defaults.defaults,
      autoStartPolling: false
    )
    let destination = tempDir.appendingPathComponent("report.csv")

    let success = L10n.withLanguageMode(.english) {
      state.exportSeedingReport(scope: .trackerStatistics, format: .csv, to: destination)
    }

    #expect(success == true)
    #expect(FileManager.default.fileExists(atPath: destination.path))
    #expect(state.actionNotice?.style == .success)
    #expect(state.actionNotice?.message.contains("report.csv") == true)
  }
}
