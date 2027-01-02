import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #346 Hit & Run Forecast AppState Integration")
struct Issue346HitAndRunForecastAppTests {
  private func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    uploadRatio: Double = 0.2,
    secondsSeeding: Int64 = 70 * 3_600,
    totalSize: Int64 = 5_000_000_000
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: percentDone >= 1.0 ? 0 : totalSize / 2,
      rateDownload: 0,
      rateUpload: status == .seed ? 512 : 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: percentDone >= 1.0 ? totalSize : totalSize / 2,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [TrackerStat(id: 0, announce: "https://tracker.example.org/announce")],
      isPrivate: true,
      secondsSeeding: secondsSeeding
    )
  }

  @Test("Links forecast group to filtered tasks, clears search, and updates hasFilteredTorrents")
  func linksGroupToFilteredTasks() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue346-filter")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let appState = AppState(userDefaults: isolated.defaults, autoStartPolling: false)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    appState.connectionState = .connected
    appState.lastUpdatedAt = now
    appState.lastSuccessfulSyncAt = now

    let t1 = makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Due Today",
      secondsSeeding: 71 * 3_600
    )
    let t2 = makeTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "Paused Later",
      status: .stopped,
      secondsSeeding: 20 * 3_600
    )
    appState.torrents = [t1, t2]
    appState.searchQuery = "nonexistent-query"

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    let snapshot = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)

    appState.applyHitAndRunForecastFilter(for: .today, snapshot: snapshot)
    #expect(appState.searchQuery.isEmpty)
    #expect(appState.hitAndRunForecastFilterBucket == .today)
    #expect(appState.filteredTorrents.map(\.id) == [t1.id])
    #expect(appState.hasFilteredTorrents)

    // Empty forecast filter must flip hasFilteredTorrents to false even on .status(.all).
    appState.applyHitAndRunForecastFilter(for: .tomorrow, snapshot: snapshot)
    #expect(appState.filteredTorrents.isEmpty)
    #expect(!appState.hasFilteredTorrents)

    // Clearing via clearHitAndRunForecastFilter restores all torrents.
    appState.clearHitAndRunForecastFilter()
    #expect(appState.hitAndRunForecastFilterBucket == nil)
    #expect(appState.filteredTorrents.count == 2)
    #expect(appState.hasFilteredTorrents)

    // Changing sidebarFilter clears an active forecast filter automatically.
    appState.applyHitAndRunForecastFilter(for: .today, snapshot: snapshot)
    appState.sidebarFilter = .status(.paused)
    #expect(appState.hitAndRunForecastFilterBucket == nil)
    #expect(appState.hitAndRunForecastFilterIDs == nil)
  }

  @Test("Forecast updates after rule change, pause, and reconnect without duplicating alerts")
  func updatesWithoutDuplicateNotifications() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue346-notifications")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let appState = AppState(userDefaults: isolated.defaults, autoStartPolling: false)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt

    let hash = "cccccccccccccccccccccccccccccccccccccccc"
    appState.connectionState = .connected
    appState.lastSuccessfulSyncAt = now
    appState.torrents = [
      makeTorrent(hash: hash, name: "Milestone Task", secondsSeeding: 10 * 3_600)
    ]

    let initial = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(initial.totalCount == 1)

    // Rule change: disabling protection hides all pending milestones.
    appState.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    let disabled = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(!disabled.isPolicyEnabled)
    #expect(disabled.totalCount == 0)

    // Re-enable policy and verify pause moves task into unknown.
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )
    appState.hitAndRunPolicy = policy
    let paused = makeTorrent(
      hash: hash,
      name: "Milestone Task",
      status: .stopped,
      secondsSeeding: 10 * 3_600
    )
    appState.torrents = [paused]
    let afterPause = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(afterPause.group(for: .unknown)?.items.first?.isPaused == true)

    // Disconnected -> reconnected flips staleness explicitly.
    appState.connectionState = .disconnected("Offline")
    let disconnected = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(disconnected.group(for: .unknown)?.items.first?.isTelemetryStale == true)
    appState.connectionState = .connected
    let reconnected = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(reconnected.group(for: .unknown)?.items.first?.isTelemetryStale == false)

    // Stale lastUpdatedAt must NOT leak when lastSuccessfulSyncAt is nil.
    appState.lastUpdatedAt = now
    appState.lastSuccessfulSyncAt = nil
    let noSync = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    #expect(noSync.group(for: .unknown)?.items.first?.observedAt == nil)
    #expect(noSync.group(for: .unknown)?.items.first?.isTelemetryStale == true)

    var tracker = PushNotificationEventTracker()
    var settings = PushNotificationSettings(
      isEnabled: true,
      channels: [PushChannelConfig(name: "Hook", kind: .genericWebhook)]
    )
    settings.triggers.notifyOnHitAndRunSatisfied = true
    let serverID = appState.selectedProfile.id

    _ = tracker.processTorrentSnapshot(
      [paused],
      serverID: serverID,
      profileName: "Local",
      hitAndRunPolicy: policy,
      settings: settings,
      now: now
    )
    _ = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    _ = appState.buildHitAndRunForecastSnapshot(now: now.addingTimeInterval(30), calendar: calendar)

    let satisfied = makeTorrent(hash: hash, name: "Milestone Task", secondsSeeding: 73 * 3_600)
    let firstEvents = tracker.processTorrentSnapshot(
      [satisfied],
      serverID: serverID,
      profileName: "Local",
      hitAndRunPolicy: policy,
      settings: settings,
      now: now.addingTimeInterval(60)
    )
    #expect(firstEvents.filter { $0.eventType == .hitAndRunSatisfied }.count == 1)

    let repeatEvents = tracker.processTorrentSnapshot(
      [satisfied],
      serverID: serverID,
      profileName: "Local",
      hitAndRunPolicy: policy,
      settings: settings,
      now: now.addingTimeInterval(120)
    )
    #expect(repeatEvents.isEmpty)

    L10n.withLanguageMode(.english) {
      #expect(HitAndRunForecastBucket.today.localizedTitle == "Today")
      #expect(HitAndRunForecastBucket.unknown.localizedTitle == "Unknown")
    }
  }

  @Test("Uses lockedHitAndRun reclaim estimates and leaves shared cross-seeds unverified")
  func usesLockedReclaimEstimatesSafely() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue346-reclaim")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let appState = AppState(userDefaults: isolated.defaults, autoStartPolling: false)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    appState.connectionState = .connected
    appState.lastSuccessfulSyncAt = now

    let solo = makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Solo Locked",
      secondsSeeding: 70 * 3_600,
      totalSize: 8_000_000_000
    )
    let shared = makeTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "Shared Cross-Seed",
      secondsSeeding: 70 * 3_600,
      totalSize: 12_000_000_000
    )
    let sibling = makeTorrent(
      hash: "3333333333333333333333333333333333333333",
      name: "Cross-Seed Sibling",
      secondsSeeding: 70 * 3_600,
      totalSize: 12_000_000_000
    )
    let incomplete = makeTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "Incomplete",
      status: .download,
      percentDone: 0.5,
      totalSize: 4_000_000_000
    )
    appState.torrents = [solo, shared, sibling, incomplete]

    let report = SeedingReclaimer.evaluate(
      torrents: [solo, shared, sibling, incomplete],
      hitAndRunPolicy: appState.hitAndRunPolicy,
      criteria: ReclaimCriteria(),
      now: now,
      precomputedPayloadGroups: [
        solo.id: solo.id,
        shared.id: shared.id,
        sibling.id: shared.id,
      ]
    )
    let previousRevision = appState.cachedReclaimReportRevision
    appState.cachedReclaimReport = CachedReclaimReport(
      key: ReclaimReportRequestKey(
        profileID: appState.selectedProfile.id,
        connectionEpoch: appState.connectionEpoch,
        payloadGroupingRevision: appState.payloadGroupingRevision,
        reclaimInputsRevision: appState.reclaimInputsRevision,
        criteria: ReclaimCriteria(),
        hitAndRunPolicy: appState.hitAndRunPolicy,
        referenceNow: now
      ),
      report: report
    )
    #expect(appState.cachedReclaimReportRevision > previousRevision)

    let verified = appState.verifiedReclaimableBytesByTorrentID(for: appState.selectedProfile.id)
    #expect(verified[solo.id] == 8_000_000_000)
    #expect(verified[shared.id] == nil)
    #expect(verified[incomplete.id] == nil)

    // Mismatched payloadGroupingRevision invalidates cached reclaim estimates.
    appState.payloadGroupingRevision &+= 1
    #expect(appState.verifiedReclaimableBytesByTorrentID(for: appState.selectedProfile.id).isEmpty)
  }

  @Test("Includes monitored background servers and marks missing H&R evidence unavailable")
  func includesBackgroundFleetServers() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue346-fleet")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let appState = AppState(userDefaults: isolated.defaults, autoStartPolling: false)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let remoteID = UUID()
    let remoteProfile = ServerProfile(
      id: remoteID,
      name: "Seedbox B",
      host: "10.0.0.2",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    appState.profiles.append(remoteProfile)
    appState.connectionState = .connected
    appState.lastSuccessfulSyncAt = now
    appState.torrents = []

    let missingEvidenceSummary = FleetTorrentSummary(
      id: TorrentID("5555555555555555555555555555555555555555"),
      name: "Remote Without H&R Evidence",
      status: .seed,
      percentDone: 1.0,
      totalSize: 3_000_000_000,
      rateDownload: 0,
      rateUpload: 500,
      hasError: false,
      uploadRatio: nil,
      secondsSeeding: nil,
      isPrivate: nil,
      isCompleted: nil,
      hasTrackerEvidence: false
    )
    let publicNoSeedTimeSummary = FleetTorrentSummary(
      id: TorrentID("6666666666666666666666666666666666666666"),
      name: "Public Remote Torrent",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000_000_000,
      rateDownload: 0,
      rateUpload: 200,
      hasError: false,
      uploadRatio: 0.1,
      secondsSeeding: nil,
      isPrivate: false,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    let satisfiedRatioSummary = FleetTorrentSummary(
      id: TorrentID("7777777777777777777777777777777777777777"),
      name: "Satisfied Ratio Remote Torrent",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000_000_000,
      rateDownload: 0,
      rateUpload: 200,
      hasError: false,
      uploadRatio: 1.5,
      secondsSeeding: nil,
      isPrivate: true,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    appState.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "and-remote.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .both
          )
        )
      ]
    )
    let andRuleWithHost = FleetTorrentSummary(
      id: TorrentID("8888888888888888888888888888888888888888"),
      name: "AND Rule Missing Seed Time",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4_000_000_000,
      rateDownload: 0,
      rateUpload: 200,
      hasError: false,
      primaryTrackerHost: "and-remote.example",
      allTrackerHosts: ["and-remote.example"],
      uploadRatio: 0.2,
      secondsSeeding: nil,
      isPrivate: true,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    appState.backgroundFleetSnapshots[remoteID] = FleetServerSnapshot(
      id: remoteID,
      profileName: "Seedbox B",
      displayAddress: "10.0.0.2:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 500,
      activeTorrentCount: 4,
      totalTorrentCount: 4,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      torrentSummaries: [
        missingEvidenceSummary,
        publicNoSeedTimeSummary,
        satisfiedRatioSummary,
        andRuleWithHost,
      ]
    )

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    let snapshot = appState.buildHitAndRunForecastSnapshot(now: now, calendar: calendar)
    let unknownItems = snapshot.group(for: .unknown)?.items ?? []
    #expect(unknownItems.count == 2)
    for item in unknownItems {
      #expect(item.serverName == "Seedbox B")
      #expect(item.uncertaintyReasons.contains(.unavailableSnapshot))
      #expect(item.projectedDate == nil)
    }
    #expect(
      snapshot.filteredTorrentIDs(for: .unknown, serverID: appState.selectedProfile.id).isEmpty
    )
  }
}
