import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue268Clock: @unchecked Sendable {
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

private final class Issue268MockNotificationDeliverer: UserNotificationDelivering,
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

private final class Issue268MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var uploadedTotal: Int64
  private var downloadedTotal: Int64
  private var uploadSpeed: Int64
  private var torrentUploadedEver: Int64
  private var torrentDownloadedEver: Int64

  init(
    uploadedTotal: Int64,
    downloadedTotal: Int64,
    uploadSpeed: Int64 = 15 * 1_048_576,
    torrentUploadedEver: Int64 = 1_500_000_000,
    torrentDownloadedEver: Int64 = 2_000_000_000
  ) {
    self.uploadedTotal = uploadedTotal
    self.downloadedTotal = downloadedTotal
    self.uploadSpeed = uploadSpeed
    self.torrentUploadedEver = torrentUploadedEver
    self.torrentDownloadedEver = torrentDownloadedEver
  }

  func update(
    uploadedTotal: Int64? = nil,
    downloadedTotal: Int64? = nil,
    uploadSpeed: Int64? = nil,
    torrentUploadedEver: Int64? = nil,
    torrentDownloadedEver: Int64? = nil
  ) {
    lock.withLock {
      if let uploadedTotal { self.uploadedTotal = uploadedTotal }
      if let downloadedTotal { self.downloadedTotal = downloadedTotal }
      if let uploadSpeed { self.uploadSpeed = uploadSpeed }
      if let torrentUploadedEver { self.torrentUploadedEver = torrentUploadedEver }
      if let torrentDownloadedEver { self.torrentDownloadedEver = torrentDownloadedEver }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let (upTotal, downTotal, upSpeed, tUp, tDown) = lock.withLock {
      (uploadedTotal, downloadedTotal, uploadSpeed, torrentUploadedEver, torrentDownloadedEver)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badServerResponse)
    }

    let args: [String: Any]
    switch method {
    case "session-get":
      args = [
        "rpc-version": 17,
        "version": "4.0.5",
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
        "download-dir": "/downloads",
      ]
    case "session-stats":
      args = [
        "activeTorrentCount": 1,
        "downloadSpeed": 0,
        "pausedTorrentCount": 0,
        "torrentCount": 1,
        "uploadSpeed": upSpeed,
        "cumulative-stats": [
          "uploadedBytes": upTotal,
          "downloadedBytes": downTotal,
          "filesAdded": 1,
          "sessionCount": 1,
          "secondsActive": 3600,
        ],
        "current-stats": [
          "uploadedBytes": upTotal,
          "downloadedBytes": downTotal,
          "filesAdded": 1,
          "sessionCount": 1,
          "secondsActive": 600,
        ],
      ]
    case "torrent-get":
      args = [
        "torrents": [
          [
            "id": 1,
            "hashString": "0123456789abcdef0123456789abcdef01234567",
            "name": "HighThroughput.ISO",
            "status": 6,
            "percentDone": 1.0,
            "totalSize": 2_000_000_000,
            "sizeWhenDone": 2_000_000_000,
            "leftUntilDone": 0,
            "rateDownload": 0,
            "rateUpload": upSpeed,
            "uploadRatio": tDown > 0 ? Double(tUp) / Double(tDown) : 0.0,
            "uploadedEver": tUp,
            "downloadedEver": tDown,
            "eta": -1,
            "error": 0,
            "errorString": "",
            "downloadDir": "/downloads",
            "addedDate": 1_733_000_000,
            "trackerStats": [
              [
                "id": 0,
                "announce": "https://hd.example.org/announce",
                "host": "hd.example.org",
                "tier": 0,
                "lastAnnounceSucceeded": true,
                "lastAnnounceResult": "Success",
                "hasAnnounced": true,
              ]
            ],
          ]
        ],
        "removed": [],
      ]
    default:
      args = [:]
    }

    let payload: [String: Any] = [
      "result": "success",
      "arguments": args,
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

@Suite("Issue #268 seeding analytics throttling & chart stability")
struct Issue268SeedingAnalyticsThrottleTests {
  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: "Gigabit Seedbox",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
  }

  private static func makeSnapshot(
    liveUploadSpeed: Int64,
    liveDownloadSpeed: Int64,
    uploadedBytes: Int64,
    trackerHosts: [String?]
  ) -> SeedingAnalyticsSnapshot {
    let rows = trackerHosts.enumerated().map { index, host in
      let bucketID: TrackerBucketID =
        if let host, !host.isEmpty {
          .host(host.lowercased())
        } else {
          .unknown
        }
      return TrackerSeedingStats(
        id: bucketID,
        trackerHost: host,
        displayHost: host ?? "No Tracker",
        torrentCount: 1,
        activeTorrentCount: 1,
        seedingTorrentCount: 1,
        errorCount: 0,
        seedingFootprintBytes: 1_000_000_000,
        totalSizeBytes: 1_000_000_000,
        uploadedBytes: uploadedBytes + Int64(index),
        downloadedBytes: 500_000_000,
        uploadRateBytesPerSecond: liveUploadSpeed,
        downloadRateBytesPerSecond: liveDownloadSpeed,
        seedingShare: 0.5,
        uploadShare: 0.5
      )
    }
    return SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(
        uploadedBytes: uploadedBytes,
        downloadedBytes: 500_000_000,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 100
      ),
      currentSession: UsageSummaryMetrics(
        uploadedBytes: uploadedBytes,
        downloadedBytes: 500_000_000,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 100
      ),
      liveUploadSpeed: liveUploadSpeed,
      liveDownloadSpeed: liveDownloadSpeed,
      totalTorrentCount: rows.count,
      activeTorrentCount: rows.count,
      seedingTorrentCount: rows.count,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: Int64(rows.count) * 1_000_000_000,
      totalLoadedSizeBytes: Int64(rows.count) * 1_000_000_000,
      totalLoadedUploadedBytes: uploadedBytes,
      totalLoadedDownloadedBytes: 500_000_000,
      trackerBreakdown: rows
    )
  }

  @Test("High-throughput 10+ MB/s polls throttle transfer history analytics rebuilds")
  @MainActor
  func highThroughputPollsThrottleHistoryRebuilds() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue268-high-throughput")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = Issue268Clock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue268MockRPCTransport(
      uploadedTotal: 1_000_000_000,
      downloadedTotal: 500_000_000,
      uploadSpeed: 15 * 1_048_576
    )
    let profile = Self.makeProfile()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now }
    )
    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(isEnabled: false)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 1)

    // Simulate 19 polls at 1.5 s cadence uploading 22.5 MiB per tick (15 MiB/s) up to 28.5 s.
    var uploaded: Int64 = 1_000_000_000
    let bytesPerPoll: Int64 = 22 * 1_048_576 + 524_288
    for _ in 0..<19 {
      clock.advance(by: 1.5)
      uploaded += bytesPerPoll
      transport.update(uploadedTotal: uploaded)
      await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    }
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 1)

    // At 30 s elapsed with significant byte delta, analytics assembles a fresh snapshot once
    // while reusing the cached tracker aggregation.
    clock.advance(by: 1.5)
    uploaded += bytesPerPoll
    transport.update(uploadedTotal: uploaded)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 2)
    #expect(appState.transferHistory.hourlySnapshots.last?.uploadedBytes == uploaded)

    // The very next 1.5 s high-throughput poll is throttled again.
    clock.advance(by: 1.5)
    uploaded += bytesPerPoll
    transport.update(uploadedTotal: uploaded)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 2)
  }

  @Test("Enabled quota alerts throttle rebuilds and flush deferred alerts after cooldown")
  @MainActor
  func quotaAlertsThrottleAndFlushDeferredChange() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue268-quota-cadence")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = Issue268Clock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue268MockRPCTransport(
      uploadedTotal: 2_500_000_000,
      downloadedTotal: 2_000_000_000,
      uploadSpeed: 12 * 1_048_576,
      torrentUploadedEver: 2_500_000_000,
      torrentDownloadedEver: 2_000_000_000
    )
    let deliverer = Issue268MockNotificationDeliverer()
    let profile = Self.makeProfile()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: deliverer,
      nowProvider: { clock.now }
    )
    appState.notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: false,
      notifyOnTrackerError: false,
      notifyOnDaemonDisconnected: false,
      notifyOnQuotaAlert: true
    )
    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 1_000_000_000,
      maxTorrentDownloadWithoutUploadBytes: 10_000_000_000
    )

    // Enabling policy triggers an immediate didSet recompute against current state.
    let baseline = appState.seedingAnalyticsRecomputeCountForTesting
    let snapshotBaseline = appState.seedingAnalyticsSnapshotCountForTesting

    // Initial full sync computes once (ratio = 1.25 -> no alert).
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 1)
    #expect(appState.activeQuotaAlerts.isEmpty)
    #expect(deliverer.delivered.isEmpty)

    // 1.5 s later, tracker ratio drops below threshold while high-throughput upload ticks arrive.
    clock.advance(by: 1.5)
    transport.update(
      uploadedTotal: 2_500_000_000 + 20 * 1_048_576,
      downloadedTotal: 4_000_000_000,
      torrentUploadedEver: 2_500_000_000,
      torrentDownloadedEver: 4_000_000_000
    )
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 1)
    #expect(appState.activeQuotaAlerts.isEmpty)

    // Subsequent ticks before 30 s remain throttled even if stats stop changing.
    clock.advance(by: 27)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 1)

    // Once cooldown elapses, the deferred change is evaluated even on an otherwise idle tick.
    clock.advance(by: 1.5)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 2)
    #expect(appState.activeQuotaAlerts.count == 1)
    #expect(appState.activeQuotaAlerts.first?.id == "low-ratio:hd.example.org")
    #expect(deliverer.delivered.count == 1)

    // Next idle tick does not recompute again.
    clock.advance(by: 1.5)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 2)
  }

  @Test("Manual refresh bypasses quota cooldown and backward clock jump does not stall")
  @MainActor
  func manualRefreshAndBackwardClockSafety() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue268-manual-clock")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = Issue268Clock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue268MockRPCTransport(
      uploadedTotal: 2_000_000_000,
      downloadedTotal: 1_000_000_000
    )
    let profile = Self.makeProfile()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now }
    )
    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(isEnabled: true)

    // Enabling policy triggers an immediate didSet recompute against current state.
    let baseline = appState.seedingAnalyticsRecomputeCountForTesting
    let snapshotBaseline = appState.seedingAnalyticsSnapshotCountForTesting

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 1)

    // Manual refresh 1.5 s later bypasses cooldown without rebuilding tracker aggregation.
    clock.advance(by: 1.5)
    transport.update(uploadedTotal: 2_000_000_000 + 1_000_000)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: true)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 2)

    // Backward clock jump >= cooldown interval still allows snapshot recomputation.
    clock.advance(by: -(AppState.quotaAlertMinRecomputeInterval + 1))
    transport.update(uploadedTotal: 2_000_000_000 + 20 * 1_048_576)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == snapshotBaseline + 3)
  }

  @Test("Toggling quota alerts off and on clears deferred cooldown state")
  @MainActor
  func toggleQuotaAlertsOffAndOnClearsDeferredState() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue268-toggle-reset")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = Issue268Clock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue268MockRPCTransport(
      uploadedTotal: 2_500_000_000,
      downloadedTotal: 2_000_000_000,
      uploadSpeed: 12 * 1_048_576,
      torrentUploadedEver: 2_500_000_000,
      torrentDownloadedEver: 2_000_000_000
    )
    let profile = Self.makeProfile()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now }
    )
    let enabledPolicy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 1_000_000_000,
      maxTorrentDownloadWithoutUploadBytes: 10_000_000_000
    )
    appState.trackerQuotaAlertPolicy = enabledPolicy
    let baseline = appState.seedingAnalyticsRecomputeCountForTesting

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)

    // 1.5 s later, trigger a deferred quota change inside the cooldown window.
    clock.advance(by: 1.5)
    transport.update(
      uploadedTotal: 2_500_000_000 + 2_000_000,
      downloadedTotal: 4_000_000_000,
      torrentUploadedEver: 2_500_000_000,
      torrentDownloadedEver: 4_000_000_000
    )
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == baseline + 1)
    #expect(appState.activeQuotaAlerts.isEmpty)

    // Toggle off then immediately back on before any poll runs while disabled.
    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(isEnabled: false)
    #expect(appState.activeQuotaAlerts.isEmpty)
    appState.trackerQuotaAlertPolicy = enabledPolicy
    #expect(appState.activeQuotaAlerts.count == 1)

    // Re-enabling evaluated the updated ratio immediately; the next idle poll must NOT
    // spuriously recompute from the stale deferred flag even after the old cooldown expires.
    let countAfterReenable = appState.seedingAnalyticsRecomputeCountForTesting
    clock.advance(by: AppState.quotaAlertMinRecomputeInterval + 1)
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == countAfterReenable)
  }

  @Test("TransferHistoryChartSection inputs stay equal across speed-only ticks")
  @MainActor
  func chartSectionInputStabilityOnSpeedOnlyTicks() {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let history = ServerTransferHistory(
      hourlySnapshots: [
        TransferHistorySnapshot(
          bucketStart: t0,
          recordedAt: t0,
          uploadedBytes: 1_000,
          downloadedBytes: 500,
          seedingFootprintBytes: 2_000,
          torrentCount: 2,
          trackers: [
            TrackerHistorySnapshot(
              trackerHost: "alpha.example.org",
              uploadedBytes: 600,
              downloadedBytes: 250,
              seedingFootprintBytes: 1_000,
              torrentCount: 1
            ),
            TrackerHistorySnapshot(
              trackerHost: "beta.example.org",
              uploadedBytes: 400,
              downloadedBytes: 250,
              seedingFootprintBytes: 1_000,
              torrentCount: 1
            ),
          ]
        )
      ],
      dailySnapshots: []
    )
    let policy = TrackerQuotaAlertPolicy(isEnabled: true, minTrackerWeightedRatio: 1.0)

    let snapshotTick1 = Self.makeSnapshot(
      liveUploadSpeed: 10_000_000,
      liveDownloadSpeed: 2_000_000,
      uploadedBytes: 1_000_000,
      trackerHosts: ["Beta.example.org", nil, "", "alpha.example.org", "Beta.example.org"]
    )
    let snapshotTick2 = Self.makeSnapshot(
      liveUploadSpeed: 85_000_000,
      liveDownloadSpeed: 500_000,
      uploadedBytes: 50_000_000,
      trackerHosts: ["alpha.example.org", "Beta.example.org"]
    )

    let hosts1 = TransferHistoryChartSection.liveTrackerHosts(from: snapshotTick1)
    let hosts2 = TransferHistoryChartSection.liveTrackerHosts(from: snapshotTick2)
    #expect(hosts1 == ["alpha.example.org", "Beta.example.org"])
    #expect(hosts1 == hosts2)

    let section1 = TransferHistoryChartSection(
      history: history,
      liveTrackerHosts: hosts1,
      alertPolicy: policy
    )
    let section2 = TransferHistoryChartSection(
      history: history,
      liveTrackerHosts: hosts2,
      alertPolicy: policy
    )
    #expect(section1 == section2)

    // Merged hosts match ServerTransferHistory.availableTrackerHosts(merging:) ordering.
    let snapshotWithNewHost = Self.makeSnapshot(
      liveUploadSpeed: 10_000_000,
      liveDownloadSpeed: 0,
      uploadedBytes: 1_000_000,
      trackerHosts: ["gamma.example.org", "alpha.example.org"]
    )
    let newHosts = TransferHistoryChartSection.liveTrackerHosts(from: snapshotWithNewHost)
    #expect(
      TransferHistoryChartSection.mergedTrackerHosts(history: history, liveTrackerHosts: newHosts)
        == history.availableTrackerHosts(merging: snapshotWithNewHost)
    )

    let sectionWithNewHost = TransferHistoryChartSection(
      history: history,
      liveTrackerHosts: newHosts,
      alertPolicy: policy
    )
    #expect(section1 != sectionWithNewHost)

    let sectionWithChangedPolicy = TransferHistoryChartSection(
      history: history,
      liveTrackerHosts: hosts1,
      alertPolicy: TrackerQuotaAlertPolicy(isEnabled: true, minTrackerWeightedRatio: 1.5)
    )
    #expect(section1 != sectionWithChangedPolicy)
  }
}
