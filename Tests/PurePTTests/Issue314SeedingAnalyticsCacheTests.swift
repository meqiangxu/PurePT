import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #314 Seeding Analytics Cache")
struct Issue314SeedingAnalyticsCacheTests {
  private static func makeProfile(name: String, port: Int) -> ServerProfile {
    ServerProfile(
      name: name,
      host: "127.0.0.1",
      port: port,
      rpcPath: "/transmission/rpc",
      useHTTPS: false
    )
  }

  private static func makeTorrent(
    id: Int,
    name: String = "Release",
    status: TorrentStatus = .seed,
    totalSize: Int64 = 1_000_000_000,
    uploadedEver: Int64 = 2_000_000_000,
    downloadedEver: Int64 = 1_000_000_000,
    rateUpload: Int64 = 100_000,
    rateDownload: Int64 = 0,
    trackerHost: String? = "tracker-a.example"
  ) -> Torrent {
    let trackerStats: [TrackerStat] =
      trackerHost.map { host in
        [
          TrackerStat(
            id: 0,
            announce: "https://\(host)/announce",
            host: host,
            tier: 0,
            lastAnnounceSucceeded: true,
            lastAnnounceResult: "Success",
            lastAnnounceTime: 1_700_000_000,
            nextAnnounceTime: 1_700_001_800,
            seederCount: 5,
            leecherCount: 1,
            downloadCount: 20
          )
        ]
      } ?? []
    let completed = status.isSeedingGroup ? totalSize : 0
    let hash = String(format: "%040x", id)
    return Torrent(
      id: TorrentID(hash),
      transmissionID: id,
      name: "\(name)-\(id)",
      status: status,
      percentDone: status.isSeedingGroup ? 1.0 : 0.5,
      totalSize: totalSize,
      leftUntilDone: totalSize - completed,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: downloadedEver > 0 ? Double(uploadedEver) / Double(downloadedEver) : 0,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats,
      hashString: hash,
      isPrivate: true,
      sizeWhenDone: totalSize,
      peersConnected: 3,
      peersSendingToUs: rateDownload > 0 ? 1 : 0,
      peersGettingFromUs: rateUpload > 0 ? 1 : 0,
      secondsSeeding: 10_000,
      secondsDownloading: 100,
      doneDate: status.isSeedingGroup ? 1_700_000_100 : 0,
      activityDate: 1_700_000_500,
      queuePosition: id
    )
  }

  private static func makeSessionStats(
    uploadSpeed: Int64,
    downloadSpeed: Int64,
    cumulativeUploaded: Int64 = 10_000_000_000,
    cumulativeDownloaded: Int64 = 5_000_000_000
  ) -> SessionStats {
    SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: downloadSpeed,
      pausedTorrentCount: 0,
      torrentCount: 2,
      uploadSpeed: uploadSpeed,
      cumulativeStats: UsageStats(
        uploadedBytes: cumulativeUploaded,
        downloadedBytes: cumulativeDownloaded,
        filesAdded: 2,
        sessionCount: 1,
        secondsActive: 3_600
      ),
      currentStats: UsageStats(
        uploadedBytes: 1_000_000,
        downloadedBytes: 500_000,
        filesAdded: 1,
        sessionCount: 1,
        secondsActive: 600
      )
    )
  }

  @Test("Repeated visible statistics reads reuse aggregation across speed-only ticks")
  @MainActor
  func repeatedReadsAcrossSpeedOnlyTicks() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-speed-ticks")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t1 = Self.makeTorrent(id: 1, rateUpload: 1_000, trackerHost: "tracker-a.example")
    let t2 = Self.makeTorrent(id: 2, rateUpload: 2_000, trackerHost: "tracker-b.example")
    appState.torrents = [t1, t2]
    appState.sessionStats = Self.makeSessionStats(uploadSpeed: 3_000, downloadSpeed: 0)

    let initial = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 1)
    #expect(initial.liveUploadSpeed == 3_000)

    // Repeated read with no changes hits cached snapshot directly.
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 1)

    // Multiple session-only speed ticks reuse the tracker aggregation without rebuilding.
    for tick in 1...5 {
      let speed = Int64(tick) * 10_000
      appState.sessionStats = Self.makeSessionStats(uploadSpeed: speed, downloadSpeed: 500)
      let snap = appState.seedingAnalytics
      #expect(snap.liveUploadSpeed == speed)
      #expect(snap.liveDownloadSpeed == 500)
      #expect(snap.trackerBreakdown.count == 2)
    }
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 6)

    // Speed-only torrent delta updates affected bucket incrementally without full rebuild.
    let t1Fast = Self.makeTorrent(
      id: 1,
      rateUpload: 55_000,
      rateDownload: 12_000,
      trackerHost: "tracker-a.example"
    )
    appState.applyDeltaTorrentsForTesting([t1Fast, t2], changedTorrents: [t1Fast])
    let afterDelta = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsIncrementalUpdateCountForTesting == 1)
    let expected = SeedingAnalyticsBuilder.build(
      sessionStats: appState.sessionStats,
      torrents: [t1Fast, t2]
    )
    #expect(afterDelta == expected)
  }

  @Test("Real tracker change updates buckets accurately and removes empty bucket")
  @MainActor
  func realTrackerChangeUpdatesBuckets() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-tracker-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t1 = Self.makeTorrent(id: 1, uploadedEver: 5_000_000, trackerHost: "tracker-a.example")
    let t2 = Self.makeTorrent(id: 2, uploadedEver: 1_000_000, trackerHost: "tracker-b.example")
    appState.torrents = [t1, t2]
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    // Move torrent 1 from tracker-a.example to tracker-b.example via delta.
    let t1Moved = Self.makeTorrent(id: 1, uploadedEver: 5_000_000, trackerHost: "tracker-b.example")
    appState.applyDeltaTorrentsForTesting([t1Moved, t2], changedTorrents: [t1Moved])
    let afterMove = appState.seedingAnalytics
    #expect(afterMove.trackerBreakdown.count == 1)
    #expect(afterMove.trackerBreakdown.first?.trackerHost == "tracker-b.example")
    #expect(afterMove.trackerBreakdown.first?.torrentCount == 2)
    #expect(afterMove.trackerBreakdown.first?.uploadedBytes == 6_000_000)
    #expect(
      afterMove
        == SeedingAnalyticsBuilder.build(
          sessionStats: appState.sessionStats,
          torrents: [t1Moved, t2]
        )
    )
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    // Full replacement forces a fresh aggregation rebuild.
    let t3 = Self.makeTorrent(id: 3, trackerHost: "tracker-c.example")
    appState.torrents = [t3]
    let afterFull = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
    #expect(afterFull.trackerBreakdown.map(\.trackerHost) == ["tracker-c.example"])
  }

  @Test("Profile switch clears cached aggregation and rebuilds cleanly")
  @MainActor
  func profileSwitchClearsAggregation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-profile-switch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = Self.makeProfile(name: "A", port: 9091)
    let profileB = Self.makeProfile(name: "B", port: 9092)
    let appState = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    appState.torrents = [Self.makeTorrent(id: 1, trackerHost: "alpha.example")]
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    appState.selectProfile(profileB.id)
    let emptyAfterSwitch = appState.seedingAnalytics
    #expect(emptyAfterSwitch.totalTorrentCount == 0)
    #expect(emptyAfterSwitch.trackerBreakdown.isEmpty)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
  }

  @Test("SeedingAnalyticsBuilder.updating handles saturation fallback and removals")
  func builderUpdatingMatchesFullBuildAndHandlesSaturation() {
    let t1 = Self.makeTorrent(
      id: 1, uploadedEver: 4_000, downloadedEver: 2_000, trackerHost: "a.ex")
    let t2 = Self.makeTorrent(
      id: 2, uploadedEver: 1_000, downloadedEver: 2_000, trackerHost: "b.ex")
    let baseAgg = SeedingAnalyticsBuilder.buildAggregation(torrents: [t1, t2])
    let t1Updated = Self.makeTorrent(
      id: 1,
      status: .download,
      uploadedEver: 5_000,
      downloadedEver: 3_000,
      rateUpload: 500,
      rateDownload: 900,
      trackerHost: "c.ex"
    )
    let updatedAgg = SeedingAnalyticsBuilder.updating(
      aggregation: baseAgg,
      deltas: [(previous: t1, current: t1Updated)],
      removed: [t2]
    )
    #expect(updatedAgg == SeedingAnalyticsBuilder.buildAggregation(torrents: [t1Updated]))

    // Saturated aggregation returns nil so caller falls back to full rebuild.
    let overflowA = Self.makeTorrent(id: 10, uploadedEver: Int64.max, trackerHost: "a.ex")
    let overflowB = Self.makeTorrent(id: 11, uploadedEver: 10, trackerHost: "a.ex")
    let saturated = SeedingAnalyticsBuilder.buildAggregation(torrents: [overflowA, overflowB])
    #expect(saturated.didSaturate)
    #expect(
      SeedingAnalyticsBuilder.updating(
        aggregation: saturated,
        deltas: [(previous: overflowA, current: overflowA)],
        removed: []
      ) == nil
    )
  }

  @Test("Quota alerts and transfer history reflect updated live session and tracker stats")
  @MainActor
  func quotaAndHistoryCorrectnessWithSeparatedCache() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-quota-history")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now }
    )
    let t1 = Self.makeTorrent(
      id: 1,
      uploadedEver: 500_000_000,
      downloadedEver: 2_000_000_000,
      trackerHost: "hd.example.org"
    )
    appState.torrents = [t1]
    appState.sessionStats = Self.makeSessionStats(
      uploadSpeed: 10_000,
      downloadSpeed: 0,
      cumulativeUploaded: 9_000_000_000,
      cumulativeDownloaded: 4_000_000_000
    )
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    // Session-only update changes history counters without rebuilding tracker aggregation.
    appState.sessionStats = Self.makeSessionStats(
      uploadSpeed: 20_000,
      downloadSpeed: 0,
      cumulativeUploaded: 9_500_000_000,
      cumulativeDownloaded: 4_000_000_000
    )
    let snapshot = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    let history = appState.transferHistoryStore.record(
      analytics: snapshot,
      for: profile.id,
      at: now
    )
    #expect(history.hourlySnapshots.last?.uploadedBytes == 9_500_000_000)

    appState.trackerQuotaAlertPolicy = TrackerQuotaAlertPolicy(
      isEnabled: true,
      minTrackerWeightedRatio: 1.0,
      minTrackerDownloadedBytesForRatioAlert: 1_000_000_000,
      maxTorrentDownloadWithoutUploadBytes: 10_000_000_000
    )
    appState.recomputeQuotaAlerts(deliverNotifications: false)
    #expect(appState.activeQuotaAlerts.count == 1)
    #expect(appState.activeQuotaAlerts.first?.id == "low-ratio:hd.example.org")
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
  }

  @Test("Pure removal and duplicate removedIDs update aggregation incrementally")
  @MainActor
  func pureRemovalAndDuplicateRemovedIDs() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-removal")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t1 = Self.makeTorrent(id: 1, uploadedEver: 4_000_000, trackerHost: "tracker-a.example")
    let t2 = Self.makeTorrent(id: 2, uploadedEver: 2_000_000, trackerHost: "tracker-b.example")
    let t3 = Self.makeTorrent(id: 3, uploadedEver: 1_000_000, trackerHost: "tracker-b.example")
    appState.torrents = [t1, t2, t3]
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    // Remove t2 with duplicate IDs in removedIDs; must take O(D) incremental path once.
    appState.applyDeltaTorrentsForTesting(
      [t1, t3],
      changedTorrents: [],
      removedIDs: [t2.id, t2.id]
    )
    let afterRemoval = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(appState.seedingAnalyticsIncrementalUpdateCountForTesting == 1)
    #expect(
      afterRemoval
        == SeedingAnalyticsBuilder.build(
          sessionStats: appState.sessionStats,
          torrents: [t1, t3]
        )
    )
  }

  @Test("Duplicate TorrentID rows invalidate cached aggregation instead of corrupting totals")
  @MainActor
  func duplicateTorrentIDsInvalidateOnDelta() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-duplicates")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let sharedHash = String(format: "%040x", 42)
    let a1 = Torrent(
      id: TorrentID(sharedHash),
      transmissionID: 1,
      name: "Dup-1",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 100,
      uploadRatio: 1.0,
      uploadedEver: 100,
      downloadedEver: 100,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [],
      hashString: sharedHash
    )
    let a2 = Torrent(
      id: TorrentID(sharedHash),
      transmissionID: 2,
      name: "Dup-2",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 200,
      uploadRatio: 2.0,
      uploadedEver: 200,
      downloadedEver: 100,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [],
      hashString: sharedHash
    )
    let a1Updated = Torrent(
      id: TorrentID(sharedHash),
      transmissionID: 1,
      name: "Dup-1",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 200,
      uploadRatio: 2.0,
      uploadedEver: 200,
      downloadedEver: 100,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [],
      hashString: sharedHash
    )
    let b = Self.makeTorrent(id: 99, uploadedEver: 50, trackerHost: nil)

    // Without removals: updating a1 to match a2 must rebuild (300 -> 400).
    appState.torrents = [a1, a2]
    #expect(appState.seedingAnalytics.totalLoadedUploadedBytes == 300)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    appState.applyDeltaTorrentsForTesting([a1Updated, a2], changedTorrents: [a1Updated])
    let afterDupUpdate = appState.seedingAnalytics
    #expect(afterDupUpdate.totalLoadedUploadedBytes == 400)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
    #expect(
      afterDupUpdate
        == SeedingAnalyticsBuilder.build(
          sessionStats: appState.sessionStats,
          torrents: [a1Updated, a2]
        )
    )

    // With simultaneous removal of b: must invalidate and rebuild (350 -> 400).
    appState.torrents = [a1, a2, b]
    #expect(appState.seedingAnalytics.totalLoadedUploadedBytes == 350)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 3)
    appState.applyDeltaTorrentsForTesting(
      [a1Updated, a2],
      changedTorrents: [a1Updated],
      removedIDs: [b.id]
    )
    let afterDupRemoval = appState.seedingAnalytics
    #expect(afterDupRemoval.totalLoadedUploadedBytes == 400)
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 4)
    #expect(
      afterDupRemoval
        == SeedingAnalyticsBuilder.build(
          sessionStats: appState.sessionStats,
          torrents: [a1Updated, a2]
        )
    )
  }

  @Test("applyDeltaTorrents falls back to full rebuild when incremental update saturates")
  @MainActor
  func deltaSaturationFallsBackToRebuild() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue314-delta-sat")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = Self.makeProfile(name: "Primary", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t1 = Self.makeTorrent(id: 1, uploadedEver: Int64.max - 5, trackerHost: "tracker-a.example")
    let t2 = Self.makeTorrent(id: 2, uploadedEver: 20, trackerHost: "tracker-a.example")
    appState.torrents = [t1, t2]
    _ = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)

    let t2Updated = Self.makeTorrent(id: 2, uploadedEver: 30, trackerHost: "tracker-a.example")
    appState.applyDeltaTorrentsForTesting([t1, t2Updated], changedTorrents: [t2Updated])
    let afterSat = appState.seedingAnalytics
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
    #expect(appState.seedingAnalyticsIncrementalUpdateCountForTesting == 0)
    #expect(
      afterSat
        == SeedingAnalyticsBuilder.build(
          sessionStats: appState.sessionStats,
          torrents: [t1, t2Updated]
        )
    )
  }
}
