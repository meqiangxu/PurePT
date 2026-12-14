import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class AnalyticsMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var sessionStatsResult: String
  private var torrentsJSON: String
  private var shouldFail: Bool = false

  init(sessionStatsResult: String, torrentsJSON: String) {
    self.sessionStatsResult = sessionStatsResult
    self.torrentsJSON = torrentsJSON
  }

  func setShouldFail(_ fail: Bool) {
    lock.withLock { shouldFail = fail }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""

    let (statsJSON, torrentsStr, failNow) = lock.withLock {
      (sessionStatsResult, torrentsJSON, shouldFail)
    }

    if failNow {
      throw URLError(.cannotConnectToHost)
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
      let json = Data(#"{"result":"success","arguments":\#(statsJSON)}"#.utf8)
      return (json, okResponse)
    case "torrent-get":
      let json = Data(#"{"result":"success","arguments":{"torrents":\#(torrentsStr)}}"#.utf8)
      return (json, okResponse)
    case "session-get":
      let json = Data(
        """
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
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Seeding Analytics Tests")
struct SeedingAnalyticsTests {
  private static func makeTorrent(
    id: Int,
    name: String = "Release",
    status: TorrentStatus = .seed,
    totalSize: Int64 = 1_000_000_000,
    sizeWhenDone: Int64? = nil,
    leftUntilDone: Int64 = 0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    uploadedEver: Int64 = 0,
    downloadedEver: Int64 = 0,
    error: Int = 0,
    errorString: String = "",
    trackerStats: [TrackerStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: leftUntilDone == 0 ? 1.0 : 0.5,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: downloadedEver > 0 ? Double(uploadedEver) / Double(downloadedEver) : 0,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/Volumes/PT",
      addedDate: 1_733_000_000,
      trackerStats: trackerStats,
      sizeWhenDone: sizeWhenDone
    )
  }

  private static func makeTrackerStat(
    announce: String,
    host: String = "",
    lastAnnounceSucceeded: Bool = true,
    hasAnnounced: Bool = true
  ) -> TrackerStat {
    TrackerStat(
      id: 0,
      announce: announce,
      host: host,
      tier: 0,
      lastAnnounceSucceeded: lastAnnounceSucceeded,
      lastAnnounceResult: lastAnnounceSucceeded ? "Success" : "Tracker timeout",
      hasAnnounced: hasAnnounced
    )
  }

  @Test("Lifetime and current session metrics map cumulative and current UsageStats")
  func testLifetimeAndCurrentSessionMetrics() {
    let stats = SessionStats(
      activeTorrentCount: 3,
      downloadSpeed: 1_500_000,
      pausedTorrentCount: 1,
      torrentCount: 12,
      uploadSpeed: 25_000_000,
      cumulativeStats: UsageStats(
        uploadedBytes: 50_000_000_000_000,
        downloadedBytes: 10_000_000_000_000,
        filesAdded: 1_240,
        sessionCount: 42,
        secondsActive: 9_000_000
      ),
      currentStats: UsageStats(
        uploadedBytes: 250_000_000_000,
        downloadedBytes: 500_000_000_000,
        filesAdded: 8,
        sessionCount: 1,
        secondsActive: 86_400
      )
    )

    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: stats, torrents: [])

    #expect(snapshot.cumulative?.uploadedBytes == 50_000_000_000_000)
    #expect(snapshot.cumulative?.downloadedBytes == 10_000_000_000_000)
    #expect(snapshot.cumulative?.ratio == 5.0)
    #expect(snapshot.cumulative?.netBufferBytes == 40_000_000_000_000)
    #expect(snapshot.cumulative?.sessionCount == 42)
    #expect(snapshot.cumulative?.filesAdded == 1_240)
    #expect(snapshot.cumulative?.secondsActive == 9_000_000)

    #expect(snapshot.currentSession?.uploadedBytes == 250_000_000_000)
    #expect(snapshot.currentSession?.downloadedBytes == 500_000_000_000)
    #expect(snapshot.currentSession?.ratio == 0.5)
    #expect(snapshot.currentSession?.netBufferBytes == -250_000_000_000)
    #expect(snapshot.currentSession?.filesAdded == 8)
    #expect(snapshot.currentSession?.secondsActive == 86_400)

    #expect(snapshot.liveUploadSpeed == 25_000_000)
    #expect(snapshot.liveDownloadSpeed == 1_500_000)
  }

  @Test("Nil SessionStats yields nil usage summaries and falls back to torrent live speeds")
  func testNilSessionStatsFallback() {
    let t1 = Self.makeTorrent(
      id: 1,
      status: .seed,
      rateDownload: 0,
      rateUpload: 400_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://tracker.one/announce")]
    )
    let t2 = Self.makeTorrent(
      id: 2,
      status: .download,
      leftUntilDone: 100,
      rateDownload: 250_000,
      rateUpload: 100_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://tracker.one/announce")]
    )

    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: [t1, t2])
    #expect(snapshot.cumulative == nil)
    #expect(snapshot.currentSession == nil)
    #expect(snapshot.liveUploadSpeed == 500_000)
    #expect(snapshot.liveDownloadSpeed == 250_000)
  }

  @Test("Weighted ratio differs from arithmetic mean and handles zero-byte edge cases")
  func testWeightedRatioAccuracyAndEdgeCases() {
    let tracker = [Self.makeTrackerStat(announce: "https://alpha.pt/announce")]
    let smallHighRatio = Self.makeTorrent(
      id: 1,
      uploadedEver: 100_000_000,
      downloadedEver: 10_000_000,
      trackerStats: tracker
    )
    let largeLowRatio = Self.makeTorrent(
      id: 2,
      uploadedEver: 50_000_000_000,
      downloadedEver: 100_000_000_000,
      trackerStats: tracker
    )

    let snapshot = SeedingAnalyticsBuilder.build(
      sessionStats: nil,
      torrents: [smallHighRatio, largeLowRatio]
    )
    let row = snapshot.trackerBreakdown.first
    #expect(row != nil)
    // Weighted ratio = 50.1 GB / 100.01 GB (~0.50095), NOT arithmetic mean (5.25).
    let expectedWeighted = 50_100_000_000.0 / 100_010_000_000.0
    #expect(abs((row?.weightedRatio ?? 0) - expectedWeighted) < 0.0001)
    #expect(abs(snapshot.loadedWeightedRatio - expectedWeighted) < 0.0001)

    #expect(SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 0, downloadedBytes: 1_000) == 0.0)
    #expect(
      Formatters.ratio(
        SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 0, downloadedBytes: 1_000)
      ) == "0.00"
    )
    #expect(
      SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 5_000, downloadedBytes: 0) == -2.0
    )
    #expect(
      Formatters.ratio(
        SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 5_000, downloadedBytes: 0)
      ) == "∞"
    )
    #expect(SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 0, downloadedBytes: 0) == -1.0)
    #expect(
      Formatters.ratio(
        SeedingAnalyticsBuilder.weightedRatio(uploadedBytes: 0, downloadedBytes: 0)
      ) == "—"
    )
  }

  @Test("Seeding footprint counts only seed and seedWait torrents and respects sizeWhenDone")
  func testSeedingFootprintOnDisk() {
    let tracker = [Self.makeTrackerStat(announce: "https://seed.pt/announce")]

    // Partial selection seeding torrent: sizeWhenDone = 4 GB out of 10 GB totalSize.
    let partialSeed = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: 10_000_000_000,
      sizeWhenDone: 4_000_000_000,
      leftUntilDone: 0,
      downloadedEver: 0,
      trackerStats: tracker
    )
    // Cross-seeded seedWait torrent with downloadedEver == 0.
    let seedWaitCrossSeed = Self.makeTorrent(
      id: 2,
      status: .seedWait,
      totalSize: 6_000_000_000,
      sizeWhenDone: 6_000_000_000,
      leftUntilDone: 0,
      downloadedEver: 0,
      trackerStats: tracker
    )
    // Downloading, stopped, and verifying torrents must contribute 0 to seedingFootprintBytes.
    let downloading = Self.makeTorrent(
      id: 3,
      status: .download,
      totalSize: 8_000_000_000,
      sizeWhenDone: 8_000_000_000,
      leftUntilDone: 2_000_000_000,
      trackerStats: tracker
    )
    let stopped = Self.makeTorrent(
      id: 4,
      status: .stopped,
      totalSize: 5_000_000_000,
      leftUntilDone: 0,
      trackerStats: tracker
    )
    let verifying = Self.makeTorrent(
      id: 5,
      status: .check,
      totalSize: 3_000_000_000,
      leftUntilDone: 0,
      trackerStats: tracker
    )

    let snapshot = SeedingAnalyticsBuilder.build(
      sessionStats: nil,
      torrents: [partialSeed, seedWaitCrossSeed, downloading, stopped, verifying]
    )

    #expect(snapshot.totalTorrentCount == 5)
    #expect(snapshot.seedingTorrentCount == 2)
    #expect(snapshot.pausedTorrentCount == 1)
    #expect(snapshot.totalSeedingFootprintBytes == 10_000_000_000)
    #expect(snapshot.totalLoadedSizeBytes == 26_000_000_000)

    let row = snapshot.trackerBreakdown.first
    #expect(row?.torrentCount == 5)
    #expect(row?.seedingTorrentCount == 2)
    #expect(row?.seedingFootprintBytes == 10_000_000_000)
    #expect(row?.totalSizeBytes == 26_000_000_000)
  }

  @Test("Per-tracker active, seeding, error counts, upload throughput, and shares sum to 1.0")
  func testMultiTrackerAggregationAndShares() {
    let t1 = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: 3_000,
      rateUpload: 600,
      uploadedEver: 9_000,
      downloadedEver: 3_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://tracker-a.org/announce")]
    )
    let t2 = Self.makeTorrent(
      id: 2,
      status: .seed,
      totalSize: 1_000,
      rateUpload: 0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      error: 2,
      errorString: "Unregistered torrent",
      trackerStats: [
        Self.makeTrackerStat(
          announce: "https://tracker-a.org/announce",
          lastAnnounceSucceeded: false
        )
      ]
    )
    let t3 = Self.makeTorrent(
      id: 3,
      status: .seed,
      totalSize: 4_000,
      rateUpload: 1_200,
      uploadedEver: 10_000,
      downloadedEver: 5_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://tracker-b.org/announce")]
    )

    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: [t1, t2, t3])
    #expect(snapshot.knownTrackerCount == 2)
    #expect(snapshot.activeTorrentCount == 2)

    let byHost = Dictionary(
      uniqueKeysWithValues: snapshot.trackerBreakdown.map { ($0.displayHost, $0) }
    )
    let trackerA = byHost["tracker-a.org"]
    let trackerB = byHost["tracker-b.org"]

    #expect(trackerA?.torrentCount == 2)
    #expect(trackerA?.activeTorrentCount == 1)
    #expect(trackerA?.seedingTorrentCount == 2)
    #expect(trackerA?.errorCount == 1)
    #expect(trackerA?.uploadRateBytesPerSecond == 600)
    #expect(trackerA?.seedingShare == 0.5)
    #expect(trackerA?.uploadShare == 0.5)

    #expect(trackerB?.torrentCount == 1)
    #expect(trackerB?.activeTorrentCount == 1)
    #expect(trackerB?.errorCount == 0)
    #expect(trackerB?.uploadRateBytesPerSecond == 1_200)
    #expect(trackerB?.seedingShare == 0.5)
    #expect(trackerB?.uploadShare == 0.5)

    let totalSeedingShare = snapshot.trackerBreakdown.reduce(0.0) { $0 + $1.seedingShare }
    let totalUploadShare = snapshot.trackerBreakdown.reduce(0.0) { $0 + $1.uploadShare }
    #expect(abs(totalSeedingShare - 1.0) < 0.0001)
    #expect(abs(totalUploadShare - 1.0) < 0.0001)
  }

  @Test("Empty and malformed tracker hosts group into unknown bucket without collision")
  func testUnknownTrackerBucketing() {
    let noTracker = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: 2_000,
      uploadedEver: 4_000,
      downloadedEver: 1_000,
      trackerStats: []
    )
    let malformedTracker = Self.makeTorrent(
      id: 2,
      status: .seed,
      totalSize: 3_000,
      uploadedEver: 6_000,
      downloadedEver: 2_000,
      trackerStats: [Self.makeTrackerStat(announce: "://not a valid host", host: "")]
    )
    // Real host literally named "unknown" or similar must remain distinct from .unknown.
    let namedNoTracker = Self.makeTorrent(
      id: 3,
      status: .seed,
      totalSize: 1_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://no-tracker.example/announce")]
    )

    let snapshot = SeedingAnalyticsBuilder.build(
      sessionStats: nil,
      torrents: [noTracker, malformedTracker, namedNoTracker]
    )

    #expect(snapshot.knownTrackerCount == 1)
    #expect(snapshot.trackerBreakdown.count == 2)

    let unknownBucket = snapshot.trackerBreakdown.first { $0.id == .unknown }
    #expect(unknownBucket?.trackerHost == nil)
    #expect(unknownBucket?.displayHost == "No Tracker")
    #expect(unknownBucket?.isUnknownTracker == true)
    #expect(unknownBucket?.torrentCount == 2)
    #expect(unknownBucket?.seedingFootprintBytes == 5_000)
    #expect(unknownBucket?.uploadedBytes == 10_000)

    let knownBucket = snapshot.trackerBreakdown.first { $0.id == .host("no-tracker.example") }
    #expect(knownBucket?.trackerHost == "no-tracker.example")
    #expect(knownBucket?.isUnknownTracker == false)
    #expect(knownBucket?.torrentCount == 1)
  }

  @Test("Tracker aggregation redacts passkeys and sensitive query tokens")
  func testPasskeyRedactionInvariant() {
    let secretAnnounce =
      "https://User:SecretPass@Private.PT.Example:8443/announce.php"
      + "?passkey=TOP_SECRET_PASSKEY_999&token=SECRET_TOKEN"
    let torrent = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: 5_000_000,
      uploadedEver: 10_000_000,
      downloadedEver: 5_000_000,
      trackerStats: [Self.makeTrackerStat(announce: secretAnnounce)]
    )

    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: [torrent])
    let row = snapshot.trackerBreakdown.first
    #expect(row?.trackerHost == "private.pt.example")
    #expect(row?.displayHost == "private.pt.example")
    #expect(!(row?.displayHost.contains("TOP_SECRET_PASSKEY_999") ?? false))
    #expect(!(row?.displayHost.contains("SECRET_TOKEN") ?? false))
    #expect(!(row?.displayHost.contains("SecretPass") ?? false))
  }

  @Test("Sorting supports all sort options ascending and descending including ratio tiers")
  func testSortingAndRatioOrdering() {
    let tInf = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: 100,
      rateUpload: 50,
      uploadedEver: 500,
      downloadedEver: 0,
      trackerStats: [Self.makeTrackerStat(announce: "https://zeta.pt/announce")]
    )
    let tFiniteHigh = Self.makeTorrent(
      id: 2,
      status: .seed,
      totalSize: 400,
      rateUpload: 300,
      uploadedEver: 2_000,
      downloadedEver: 500,
      trackerStats: [Self.makeTrackerStat(announce: "https://alpha.pt/announce")]
    )
    let tFiniteZero = Self.makeTorrent(
      id: 3,
      status: .seed,
      totalSize: 300,
      rateUpload: 100,
      uploadedEver: 0,
      downloadedEver: 1_000,
      trackerStats: [Self.makeTrackerStat(announce: "https://beta.pt/announce")]
    )
    let tDash = Self.makeTorrent(
      id: 4,
      status: .stopped,
      totalSize: 200,
      rateUpload: 0,
      uploadedEver: 0,
      downloadedEver: 0,
      trackerStats: []
    )
    let tAlphaSecond = Self.makeTorrent(
      id: 5,
      status: .seed,
      totalSize: 100,
      rateUpload: 100,
      uploadedEver: 1_000,
      downloadedEver: 500,
      trackerStats: [Self.makeTrackerStat(announce: "https://alpha.pt/announce")]
    )

    let snapshot = SeedingAnalyticsBuilder.build(
      sessionStats: nil,
      torrents: [tInf, tFiniteHigh, tFiniteZero, tDash, tAlphaSecond]
    )

    // Ratio descending: ∞ (zeta) > 3.00 (alpha) > 0.00 (beta) > — (unknown)
    let ratioDesc = snapshot.sortedTrackerBreakdown(by: .weightedRatio, ascending: false)
      .map(\.displayHost)
    #expect(ratioDesc == ["zeta.pt", "alpha.pt", "beta.pt", "No Tracker"])

    // Ratio ascending: — (unknown) < 0.00 (beta) < 3.00 (alpha) < ∞ (zeta)
    let ratioAsc = snapshot.sortedTrackerBreakdown(by: .weightedRatio, ascending: true)
      .map(\.displayHost)
    #expect(ratioAsc == ["No Tracker", "beta.pt", "alpha.pt", "zeta.pt"])

    // Seeding footprint descending: alpha (500) > beta (300) > zeta (100) > unknown (0)
    let sizeDesc = snapshot.sortedTrackerBreakdown(by: .seedingFootprint, ascending: false)
      .map(\.displayHost)
    #expect(sizeDesc == ["alpha.pt", "beta.pt", "zeta.pt", "No Tracker"])

    // Uploaded ascending: beta (0) & unknown (0), then zeta (500), then alpha (3000)
    let uploadedAsc = snapshot.sortedTrackerBreakdown(by: .uploadedBytes, ascending: true)
      .map(\.displayHost)
    #expect(uploadedAsc.last == "alpha.pt")

    // Upload speed descending: alpha (400) > beta (100) > zeta (50) > unknown (0)
    let speedDesc = snapshot.sortedTrackerBreakdown(by: .uploadSpeed, ascending: false)
      .map(\.displayHost)
    #expect(speedDesc == ["alpha.pt", "beta.pt", "zeta.pt", "No Tracker"])

    // Torrent count descending: alpha (2) first
    let countDesc = snapshot.sortedTrackerBreakdown(by: .torrentCount, ascending: false)
      .map(\.displayHost)
    #expect(countDesc.first == "alpha.pt")

    // Tracker alphabetical ascending places unknown last
    let trackerAsc = snapshot.sortedTrackerBreakdown(by: .tracker, ascending: true)
      .map(\.displayHost)
    #expect(trackerAsc == ["alpha.pt", "beta.pt", "zeta.pt", "No Tracker"])
  }

  @Test("Negative values clamp to zero and extreme byte totals do not overflow")
  func testNegativeClampingAndOverflowSafety() {
    let huge = Int64.max - 10
    let t1 = Self.makeTorrent(
      id: 1,
      status: .seed,
      totalSize: huge,
      sizeWhenDone: huge,
      leftUntilDone: 0,
      rateDownload: -50,
      rateUpload: -100,
      uploadedEver: huge,
      downloadedEver: -200,
      trackerStats: [Self.makeTrackerStat(announce: "https://huge.pt/announce")]
    )
    let t2 = Self.makeTorrent(
      id: 2,
      status: .seed,
      totalSize: 5_000,
      sizeWhenDone: 5_000,
      leftUntilDone: 0,
      rateDownload: -10,
      rateUpload: -20,
      uploadedEver: 5_000,
      downloadedEver: -1,
      trackerStats: [Self.makeTrackerStat(announce: "https://huge.pt/announce")]
    )
    let negativeStats = SessionStats(
      downloadSpeed: -500,
      uploadSpeed: -1_000,
      cumulativeStats: UsageStats(
        uploadedBytes: -100,
        downloadedBytes: -200,
        filesAdded: -3,
        sessionCount: -1,
        secondsActive: -400
      )
    )

    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: negativeStats, torrents: [t1, t2])
    #expect(snapshot.liveUploadSpeed == 0)
    #expect(snapshot.liveDownloadSpeed == 0)
    #expect(snapshot.cumulative?.uploadedBytes == 0)
    #expect(snapshot.cumulative?.downloadedBytes == 0)
    #expect(snapshot.cumulative?.filesAdded == 0)
    #expect(snapshot.cumulative?.sessionCount == 0)
    #expect(snapshot.cumulative?.secondsActive == 0)
    #expect(snapshot.totalSeedingFootprintBytes == Int64.max)
    #expect(snapshot.totalLoadedUploadedBytes == Int64.max)
    #expect(snapshot.totalLoadedDownloadedBytes == 0)
  }

  @Test("Uptime and signed byte delta formatters format boundary values cleanly")
  func testUptimeAndSignedBytesDeltaFormatters() {
    #expect(Formatters.uptime(-5) == "0m")
    #expect(Formatters.uptime(0) == "0m")
    #expect(Formatters.uptime(45) == "45s")
    #expect(Formatters.uptime(720) == "12m")
    #expect(Formatters.uptime(3 * 3_600 + 15 * 60) == "3h 15m")
    #expect(Formatters.uptime(5 * 86_400) == "5d")
    #expect(Formatters.uptime(5 * 86_400 + 4 * 3_600) == "5d 4h")
    #expect(Formatters.uptime(365 * 86_400) == "1y")
    #expect(Formatters.uptime(2 * 365 * 86_400 + 30 * 86_400) == "2y 30d")

    #expect(Formatters.signedBytesDelta(0) == "0 B")
    #expect(Formatters.signedBytesDelta(1_048_576).hasPrefix("+"))
    #expect(Formatters.signedBytesDelta(-1_048_576).hasPrefix("-"))
    #expect(Formatters.signedBytesDelta(Int64.min).hasPrefix("-"))
  }

  @Test("AppState seedingAnalytics integrates refresh, focusTracker, and disconnect fallback")
  @MainActor
  func testAppStateSeedingAnalyticsIntegration() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "seedingAnalytics")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let statsJSON = """
      {
        "activeTorrentCount": 1,
        "downloadSpeed": 0,
        "pausedTorrentCount": 0,
        "torrentCount": 1,
        "uploadSpeed": 750000,
        "cumulative-stats": {
          "uploadedBytes": 500000000000,
          "downloadedBytes": 100000000000,
          "filesAdded": 25,
          "sessionCount": 4,
          "secondsActive": 172800
        },
        "current-stats": {
          "uploadedBytes": 10000000000,
          "downloadedBytes": 2000000000,
          "filesAdded": 1,
          "sessionCount": 1,
          "secondsActive": 3600
        }
      }
      """
    let torrentsJSON = """
      [
        {
          "id": 101,
          "name": "Linux.ISO.2026",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 4000000000,
          "sizeWhenDone": 4000000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 750000,
          "uploadRatio": 5.0,
          "uploadedEver": 10000000000,
          "downloadedEver": 2000000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/PT",
          "addedDate": 1733000000,
          "trackerStats": [
            {
              "id": 0,
              "announce": "https://Tracker.Example.ORG/announce?passkey=hidden_secret",
              "host": "https://tracker.example.org:443",
              "tier": 0,
              "lastAnnounceSucceeded": true,
              "hasAnnounced": true
            }
          ]
        }
      ]
      """

    let profile = ServerProfile(name: "Seedbox", host: "192.168.1.50", port: 9091)
    let transport = AnalyticsMockTransport(
      sessionStatsResult: statsJSON,
      torrentsJSON: torrentsJSON
    )
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)

    let analytics = state.seedingAnalytics
    #expect(analytics.cumulative?.uploadedBytes == 500_000_000_000)
    #expect(analytics.currentSession?.uploadedBytes == 10_000_000_000)
    #expect(analytics.totalSeedingFootprintBytes == 4_000_000_000)
    #expect(analytics.trackerBreakdown.count == 1)
    #expect(analytics.trackerBreakdown.first?.trackerHost == "tracker.example.org")

    state.focusTracker("https://Tracker.Example.ORG/announce?passkey=hidden_secret")
    #expect(state.sidebarFilter == .tracker("tracker.example.org"))

    transport.setShouldFail(true)
    await state.refresh(forceSessionFetch: false)

    #expect(state.sessionStats == nil)
    #expect(state.seedingAnalytics.cumulative == nil)
    #expect(state.seedingAnalytics.currentSession == nil)
  }
}
