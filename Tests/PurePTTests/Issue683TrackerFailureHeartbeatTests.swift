import Foundation
import Testing
import os

@testable import PurePT
@testable import PurePTCore

@Suite("Issue 683 Tracker Failure Heartbeat Optimization")
@MainActor
struct Issue683TrackerFailureHeartbeatTests {
  private static func makeInfoHash(index: Int) -> String {
    String(format: "%040x", index + 1)
  }

  private static func makeTorrent(
    index: Int,
    name: String? = nil,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    eta: Int64 = -1,
    error: Int = 0,
    errorString: String = "",
    host: String = "tracker.example.org",
    announce: String? = nil,
    hasAnnounced: Bool = true,
    succeeded: Bool = true,
    result: String = "Success",
    lastAnnounceTime: TimeInterval = 1_700_000_000
  ) -> Torrent {
    let hash = makeInfoHash(index: index)
    let resolvedAnnounce = announce ?? "https://\(host)/announce"
    return Torrent(
      id: TorrentID(hash),
      transmissionID: index + 1,
      name: name ?? "Torrent \(index)",
      status: status,
      percentDone: percentDone,
      totalSize: 2_048,
      leftUntilDone: status == .seed ? 0 : 1_024,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.0,
      uploadedEver: 2_048,
      downloadedEver: 2_048,
      eta: eta,
      error: error,
      errorString: errorString,
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: resolvedAnnounce,
          host: host,
          lastAnnounceSucceeded: succeeded,
          lastAnnounceResult: result,
          lastAnnounceTime: lastAnnounceTime,
          hasAnnounced: hasAnnounced
        )
      ]
    )
  }

  @Test("Unchanged and rate-only heartbeats skip rebuild; later recovery resolves incident")
  func unchangedAndRateOnlyHeartbeatsSkipRebuildAndLaterRecoveryResolves() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-heartbeat")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let clock = OSAllocatedUnfairLock(initialState: t0)
    let profile = ServerProfile(name: "Main Box", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.withLock { $0 } }
    )

    let total = 500
    let failingIndices: Set<Int> = [0, 1, 2]
    let initial = (0..<total).map { index in
      if failingIndices.contains(index) {
        return Self.makeTorrent(
          index: index,
          succeeded: false,
          result: "HTTP 502 Bad Gateway",
          lastAnnounceTime: t0.timeIntervalSince1970
        )
      }
      return Self.makeTorrent(index: index, lastAnnounceTime: t0.timeIntervalSince1970)
    }
    state.torrents = initial
    #expect(!state.isTrackerFailureGroupsSheetPresented)

    // Initial baseline evaluation builds the outage group once.
    let baseline = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)
    #expect(baseline.groups.count == 1)
    let groupKey = baseline.groups[0].id
    #expect(baseline.groups[0].incidentKind == .siteOutage)
    #expect(baseline.groups[0].affectedCount == 3)
    #expect(baseline.groups[0].firstObservedAt == t0)
    #expect(baseline.groups[0].lastObservedAt == t0)

    // Repeated unchanged heartbeats with sheet closed skip full rebuilds.
    for tick in 1...5 {
      let tickTime = t0.addingTimeInterval(Double(tick * 2))
      clock.withLock { $0 = tickTime }
      let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: tickTime)
      #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)
      #expect(snapshot.groups.count == 1)
      #expect(snapshot.groups[0].firstObservedAt == t0)
    }

    // Repeated rate-only deltas skip rebuilds while keeping observation history intact.
    for tick in 6...10 {
      let tickTime = t0.addingTimeInterval(Double(tick * 2))
      clock.withLock { $0 = tickTime }
      var updated = state.torrents
      let changedA = Self.makeTorrent(
        index: 0,
        rateUpload: Int64(tick * 1_024),
        eta: Int64(tick),
        succeeded: false,
        result: "HTTP 502 Bad Gateway",
        lastAnnounceTime: t0.timeIntervalSince1970
      )
      let changedB = Self.makeTorrent(
        index: 42,
        rateDownload: Int64(tick * 2_048),
        rateUpload: Int64(tick * 512),
        eta: Int64(100 - tick),
        lastAnnounceTime: t0.timeIntervalSince1970
      )
      updated[0] = changedA
      updated[42] = changedB
      state.applyDeltaTorrentsForTesting(
        updated,
        changedTorrents: [changedA, changedB],
        removedIDs: []
      )
      let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: tickTime)
      #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)
      #expect(snapshot.groups.count == 1)
      #expect(snapshot.groups[0].id == groupKey)
    }

    // Opening the sheet refreshes immediately and preserves firstObservedAt.
    let sheetOpenedAt = t0.addingTimeInterval(30)
    clock.withLock { $0 = sheetOpenedAt }
    state.openTrackerFailureGroupsSheet()
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)
    #expect(state.activeTrackerFailureSnapshot.groups.first?.firstObservedAt == t0)
    #expect(state.activeTrackerFailureSnapshot.groups.first?.lastObservedAt == sheetOpenedAt)

    // Dismissing the sheet resumes skipping unchanged ticks.
    state.dismissTrackerFailureGroupsSheet()
    let pausedAt = t0.addingTimeInterval(32)
    clock.withLock { $0 = pausedAt }
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: pausedAt)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)

    // Recovery delta resolves the incident cleanly even with the sheet closed.
    let recoveredAt = t0.addingTimeInterval(60)
    clock.withLock { $0 = recoveredAt }
    var recoveredList = state.torrents
    var recoveredChanges: [Torrent] = []
    for index in failingIndices.sorted() {
      let fixed = Self.makeTorrent(
        index: index,
        succeeded: true,
        result: "Success",
        lastAnnounceTime: recoveredAt.timeIntervalSince1970
      )
      recoveredList[index] = fixed
      recoveredChanges.append(fixed)
    }
    state.applyDeltaTorrentsForTesting(
      recoveredList,
      changedTorrents: recoveredChanges,
      removedIDs: []
    )
    let resolved = state.refreshTrackerFailureGroupsIfNeeded(now: recoveredAt)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 3)
    #expect(resolved.groups.isEmpty)
    #expect(resolved.resolvedGroupKeys == [groupKey])
  }

  @Test("Full refresh assignment with rate-only changes skips rebuild")
  func fullRefreshWithRateOnlyChangesSkipsRebuild() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-full-rate")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Main Box", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let initial = (0..<200).map { index in
      Self.makeTorrent(index: index, lastAnnounceTime: t0.timeIntervalSince1970)
    }
    state.torrents = initial
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Assign a full array where only transfer rates changed.
    var rateUpdated = initial
    rateUpdated[5] = Self.makeTorrent(
      index: 5,
      rateDownload: 4_096,
      rateUpload: 2_048,
      eta: 12,
      lastAnnounceTime: t0.timeIntervalSince1970
    )
    state.torrents = rateUpdated
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0.addingTimeInterval(5))
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)
  }

  @Test("Profile switch and locale changes trigger rebuild even when evidence is clean")
  func profileAndLocaleChangesTriggerRebuild() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-invalidation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(name: "Main Box", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "Backup Box", host: "127.0.0.1", port: 9092)
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    state.torrents = [
      Self.makeTorrent(
        index: 1,
        succeeded: false,
        result: "HTTP 502 Bad Gateway",
        lastAnnounceTime: t0.timeIntervalSince1970
      )
    ]

    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    state.selectProfile(profileB.id)
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0.addingTimeInterval(5))
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)

    L10n.withLanguageMode(.simplifiedChinese) {
      _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0.addingTimeInterval(10))
    }
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 3)
  }

  @Test("evidenceMatches ignores volatile fields and detects failure-evidence changes")
  func evidenceMatchesDetectsAllRelevantFieldChanges() {
    let base = Self.makeTorrent(index: 7, rateDownload: 100, rateUpload: 50, eta: 30)
    let volatile = Self.makeTorrent(
      index: 7,
      status: .download,
      percentDone: 0.4,
      rateDownload: 99_999,
      rateUpload: 88_888,
      eta: 5
    )
    #expect(TrackerFailureTracker.evidenceMatches(base, volatile))

    #expect(!TrackerFailureTracker.evidenceMatches(base, Self.makeTorrent(index: 7, name: "New")))
    #expect(!TrackerFailureTracker.evidenceMatches(base, Self.makeTorrent(index: 7, error: 3)))
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, errorString: "Disk full")
      )
    )
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, succeeded: false)
      )
    )
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, result: "HTTP 503")
      )
    )
    // A healthy-only announce timestamp advance does not invalidate failure grouping.
    #expect(
      TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, lastAnnounceTime: 1_700_000_999)
      )
    )
    // A failing announce timestamp change still invalidates evidence matching.
    let failingBase = Self.makeTorrent(
      index: 7,
      succeeded: false,
      result: "HTTP 502",
      lastAnnounceTime: 1_700_000_000
    )
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        failingBase,
        Self.makeTorrent(
          index: 7,
          succeeded: false,
          result: "HTTP 502",
          lastAnnounceTime: 1_700_000_999
        )
      )
    )
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, hasAnnounced: false)
      )
    )
    #expect(
      !TrackerFailureTracker.evidenceMatches(
        base,
        Self.makeTorrent(index: 7, host: "other.example.org")
      )
    )
  }

  @Test("Missing lastAnnounceTime credits last skipped healthy poll before failure")
  func missingAnnounceTimeCreditsSkippedHealthyPollBeforeFailure() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-qbit-skipped")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "qBit Box", host: "127.0.0.1", port: 8080)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let lastHealthy = t0.addingTimeInterval(3_600)
    let failedAt = t0.addingTimeInterval(3_660)

    state.torrents = [
      Self.makeTorrent(index: 0, succeeded: true, result: "Success", lastAnnounceTime: 0)
    ]
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Unchanged healthy heartbeats are skipped while tracking the latest healthy observation.
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0.addingTimeInterval(1_800))
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: lastHealthy)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // When the torrent later fails, lastSucceededAt reflects the last skipped healthy poll.
    let failing = Self.makeTorrent(
      index: 0,
      succeeded: false,
      result: "HTTP 502 Bad Gateway",
      lastAnnounceTime: 0
    )
    state.applyDeltaTorrentsForTesting([failing], changedTorrents: [failing], removedIDs: [])
    let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: failedAt)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)
    #expect(snapshot.groups.count == 1)
    #expect(snapshot.groups[0].lastSucceededAt == lastHealthy)
  }

  @Test("Healthy-only announce time update records success without full group rebuild")
  func healthyOnlyAnnounceTimeUpdateSkipsFullRebuild() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-healthy-time")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Main Box", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = t0.addingTimeInterval(1_800)
    let t2 = t0.addingTimeInterval(1_860)

    state.torrents = [
      Self.makeTorrent(
        index: 0,
        succeeded: true,
        result: "Success",
        lastAnnounceTime: t0.timeIntervalSince1970
      )
    ]
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Routine healthy reannounce advances lastAnnounceTime without rebuilding groups.
    let reannounced = Self.makeTorrent(
      index: 0,
      succeeded: true,
      result: "Success",
      lastAnnounceTime: t1.timeIntervalSince1970
    )
    state.applyDeltaTorrentsForTesting(
      [reannounced],
      changedTorrents: [reannounced],
      removedIDs: []
    )
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t1)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // A later failure displays the incrementally recorded t1 success timestamp.
    let failed = Self.makeTorrent(
      index: 0,
      succeeded: false,
      result: "HTTP 503 Service Unavailable",
      lastAnnounceTime: t2.timeIntervalSince1970
    )
    state.applyDeltaTorrentsForTesting([failed], changedTorrents: [failed], removedIDs: [])
    let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: t2)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)
    #expect(snapshot.groups.count == 1)
    #expect(snapshot.groups[0].lastSucceededAt == t1)
  }

  @Test("Multi-tracker healthy time advance does not stamp sibling with missing announce time")
  func multiTrackerHealthyAdvanceDoesNotCrossContaminateSibling() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-multitracker")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Main Box", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let tSiblingAdvance = t0.addingTimeInterval(3_600)
    let tFailed = t0.addingTimeInterval(3_660)
    let hash = Self.makeInfoHash(index: 10)

    func makeMulti(siteATime: TimeInterval, siteBTime: TimeInterval, siteBFailed: Bool) -> Torrent {
      Torrent(
        id: TorrentID(hash),
        transmissionID: 11,
        name: "Multi Release",
        status: .seed,
        percentDone: 1.0,
        totalSize: 2_048,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 0,
        uploadRatio: 1.0,
        uploadedEver: 2_048,
        downloadedEver: 2_048,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/data",
        addedDate: 1_700_000_000,
        trackerStats: [
          TrackerStat(
            id: 0,
            announce: "https://alpha.example.org/announce",
            host: "alpha.example.org",
            lastAnnounceSucceeded: true,
            lastAnnounceResult: "Success",
            lastAnnounceTime: siteATime,
            hasAnnounced: true
          ),
          TrackerStat(
            id: 1,
            announce: "https://beta.example.org/announce",
            host: "beta.example.org",
            lastAnnounceSucceeded: !siteBFailed,
            lastAnnounceResult: siteBFailed ? "HTTP 502 Bad Gateway" : "Success",
            lastAnnounceTime: siteBTime,
            hasAnnounced: true
          ),
        ]
      )
    }

    state.torrents = [
      makeMulti(siteATime: t0.timeIntervalSince1970, siteBTime: 0, siteBFailed: false)
    ]
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Alpha advances to tSiblingAdvance while beta still has lastAnnounceTime == 0.
    let alphaAdvanced = makeMulti(
      siteATime: tSiblingAdvance.timeIntervalSince1970,
      siteBTime: 0,
      siteBFailed: false
    )
    state.applyDeltaTorrentsForTesting(
      [alphaAdvanced],
      changedTorrents: [alphaAdvanced],
      removedIDs: []
    )
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0.addingTimeInterval(60))
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Beta fails; its lastSucceededAt must remain t0 + 60 (not alpha's t0 + 3600).
    let betaFailed = makeMulti(
      siteATime: tSiblingAdvance.timeIntervalSince1970,
      siteBTime: 0,
      siteBFailed: true
    )
    state.applyDeltaTorrentsForTesting(
      [betaFailed],
      changedTorrents: [betaFailed],
      removedIDs: []
    )
    let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: tFailed)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)
    #expect(snapshot.groups.count == 1)
    #expect(snapshot.groups[0].site == "beta.example.org")
    #expect(snapshot.groups[0].lastSucceededAt == t0.addingTimeInterval(60))
  }

  @Test("Count-changing full refresh credits last skipped healthy poll before failure")
  func countChangingFullRefreshCreditsSkippedHealthyPoll() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue683-count-full")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "qBit Box", host: "127.0.0.1", port: 8080)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let lastHealthy = t0.addingTimeInterval(3_600)
    let failedAt = t0.addingTimeInterval(3_660)

    state.torrents = [
      Self.makeTorrent(index: 0, succeeded: true, result: "Success", lastAnnounceTime: 0)
    ]
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: t0)
    _ = state.refreshTrackerFailureGroupsIfNeeded(now: lastHealthy)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 1)

    // Full sync adds a new torrent while torrent 0 transitions from healthy to failing.
    state.torrents = [
      Self.makeTorrent(
        index: 0,
        succeeded: false,
        result: "HTTP 502 Bad Gateway",
        lastAnnounceTime: 0
      ),
      Self.makeTorrent(index: 1, succeeded: true, result: "Success", lastAnnounceTime: 0),
    ]
    let snapshot = state.refreshTrackerFailureGroupsIfNeeded(now: failedAt)
    #expect(state.fleetBridge.trackerFailureRebuildCountForTesting == 2)
    #expect(snapshot.groups.count == 1)
    #expect(snapshot.groups[0].lastSucceededAt == lastHealthy)
  }
}
