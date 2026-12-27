import Foundation
import Observation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #267 Sheet Speed-Tick Decoupling Tests")
struct Issue267SheetInvalidationTests {
  private final class SyncFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    func trigger() {
      lock.withLock { triggered = true }
    }

    var value: Bool {
      lock.withLock { triggered }
    }
  }

  private static let baseNow = Date(timeIntervalSince1970: 1_760_000_040)

  private static func makeTorrent(
    id: Int,
    transmissionID: Int? = nil,
    name: String? = nil,
    hash: String? = nil,
    downloadDir: String = "/downloads",
    addedDate: TimeInterval = 1_700_000_000,
    totalSize: Int64 = 10_000_000,
    leftUntilDone: Int64 = 0,
    status: TorrentStatus = .seed,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    eta: Int64 = -1,
    peersConnected: Int = 2,
    peersGettingFromUs: Int = 0,
    uploadRatio: Double = 2.0,
    downloadedEverOverride: Int64? = nil,
    secondsSeeding: Int64 = 86_400,
    isPrivate: Bool = true,
    trackerHost: String = "tracker.example.org",
    files: [TorrentFile]? = nil
  ) -> Torrent {
    let resolvedHash = hash ?? String(format: "%040x", id)
    let resolvedName = name ?? "Release.\(id).1080p"
    let resolvedFiles =
      files
      ?? [
        TorrentFile(
          name: "\(resolvedName).mkv",
          length: totalSize,
          bytesCompleted: max(0, totalSize - leftUntilDone)
        )
      ]
    return Torrent(
      id: TorrentID("h:\(resolvedHash)"),
      transmissionID: transmissionID ?? id,
      name: resolvedName,
      status: status,
      percentDone: totalSize > 0 ? Double(totalSize - leftUntilDone) / Double(totalSize) : 1.0,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: downloadedEverOverride ?? max(0, totalSize - leftUntilDone),
      eta: eta,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: [
        TrackerStat(
          id: id,
          announce: "https://\(trackerHost)/announce",
          host: trackerHost,
          tier: 0,
          seederCount: 12
        )
      ],
      files: resolvedFiles,
      hashString: resolvedHash,
      isPrivate: isPrivate,
      isPrivateUnknown: false,
      sizeWhenDone: totalSize,
      recheckProgress: 0,
      peersConnected: peersConnected,
      peersSendingToUs: rateDownload > 0 ? 1 : 0,
      peersGettingFromUs: peersGettingFromUs,
      secondsSeeding: secondsSeeding,
      doneDate: baseNow.addingTimeInterval(-30 * 86_400).timeIntervalSince1970,
      activityDate: baseNow.addingTimeInterval(-20 * 86_400).timeIntervalSince1970,
      queuePosition: id
    )
  }

  @MainActor
  private static func makeAppState(scope: String) throws -> (AppState, () -> Void) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { baseNow }
    )
    state.connectionState = .connected
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 24, targetRatio: 1.0, conditionMode: .both)
    )
    state.reclaimCriteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 0,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )
    return (state, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
  }

  @Test("RemovalSafetyKey ignores speed-only ticks even on a cold fingerprint cache")
  @MainActor
  func removalSafetyKeyIgnoresSpeedOnlyTicks() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-safety-speed")
    defer { cleanup() }

    let t1 = Self.makeTorrent(id: 1, addedDate: .nan, rateUpload: 1_000, peersGettingFromUs: 1)
    let t2 = Self.makeTorrent(id: 2, rateUpload: 2_000, peersGettingFromUs: 1)
    state.torrents = [t1, t2]

    let request = PendingRemovalRequest(torrentIDs: [t1.id], defaultDeleteLocalData: true)
    let baselineSafetyRev = state.removalSafetyRevision
    let baselinePayloadRev = state.payloadGroupingRevision
    let baselineWarningRev = state.hitAndRunWarningRevision
    let baselineRecomputeCount = state.removalSafetyFingerprintRecomputeCountForTesting

    // Do NOT prime `removalSafetyKey` before tracking — cold cache must not observe `torrents`.
    var baselineKey: RemovalSafetyKey?
    let changed = SyncFlag()
    withObservationTracking {
      baselineKey = state.removalSafetyKey(for: request)
    } onChange: {
      changed.trigger()
    }
    #expect(state.removalSafetyFingerprintRecomputeCountForTesting == baselineRecomputeCount + 1)

    // Apply a speed-only delta tick across all torrents.
    let updatedT1 = Self.makeTorrent(
      id: 1,
      addedDate: .nan,
      rateDownload: 50_000,
      rateUpload: 250_000,
      eta: 120,
      peersConnected: 18,
      peersGettingFromUs: 6
    )
    let updatedT2 = Self.makeTorrent(
      id: 2,
      rateUpload: 900_000,
      peersConnected: 30,
      peersGettingFromUs: 10
    )
    state.applyDeltaTorrentsForTesting(
      [updatedT1, updatedT2],
      changedTorrents: [updatedT1, updatedT2]
    )

    #expect(changed.value == false)
    #expect(state.removalSafetyRevision == baselineSafetyRev)
    #expect(state.payloadGroupingRevision == baselinePayloadRev)
    #expect(state.hitAndRunWarningRevision == baselineWarningRev)
    #expect(state.removalSafetyFingerprintRecomputeCountForTesting == baselineRecomputeCount + 1)
    #expect(state.removalSafetyKey(for: request) == baselineKey)

    // Structural change while both sheets are closed clears the cache; cold re-entry stays clean.
    let t3 = Self.makeTorrent(id: 3, rateUpload: 500, peersGettingFromUs: 1)
    state.torrents = [updatedT1, updatedT2, t3]
    let coldAfterStructural = SyncFlag()
    var keyAfterStructural: RemovalSafetyKey?
    withObservationTracking {
      keyAfterStructural = state.removalSafetyKey(for: request)
    } onChange: {
      coldAfterStructural.trigger()
    }
    #expect(keyAfterStructural != baselineKey)
    let fasterT3 = Self.makeTorrent(id: 3, rateUpload: 9_000_000, peersGettingFromUs: 8)
    state.applyDeltaTorrentsForTesting(
      [updatedT1, updatedT2, fasterT3],
      changedTorrents: [fasterT3]
    )
    #expect(coldAfterStructural.value == false)
  }

  @Test("RemovalSafetyKey invalidates on structural, metadata, reorder, and target removals")
  @MainActor
  func removalSafetyKeyInvalidatesOnStructuralChanges() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-safety-structural")
    defer { cleanup() }

    let t1 = Self.makeTorrent(id: 1)
    let t2 = Self.makeTorrent(id: 2)
    state.torrents = [t1, t2]
    let request = PendingRemovalRequest(torrentIDs: [t1.id], defaultDeleteLocalData: true)

    var lastKey = state.removalSafetyKey(for: request)

    // 1. transmissionID change via delta tick.
    let renumberedT2 = Self.makeTorrent(id: 2, transmissionID: 99)
    state.applyDeltaTorrentsForTesting([t1, renumberedT2], changedTorrents: [renumberedT2])
    let afterTransmissionID = state.removalSafetyKey(for: request)
    #expect(afterTransmissionID != lastKey)
    lastKey = afterTransmissionID

    // 2. addedDate change via delta tick.
    let redatedT2 = Self.makeTorrent(id: 2, transmissionID: 99, addedDate: 1_700_000_999)
    state.applyDeltaTorrentsForTesting([t1, redatedT2], changedTorrents: [redatedT2])
    let afterAddedDate = state.removalSafetyKey(for: request)
    #expect(afterAddedDate != lastKey)
    lastKey = afterAddedDate

    // 3. totalSize change via delta tick.
    let resizedT2 = Self.makeTorrent(
      id: 2, transmissionID: 99, addedDate: 1_700_000_999, totalSize: 20_000_000
    )
    state.applyDeltaTorrentsForTesting([t1, resizedT2], changedTorrents: [resizedT2])
    let afterTotalSize = state.removalSafetyKey(for: request)
    #expect(afterTotalSize != lastKey)
    lastKey = afterTotalSize

    // 4. Reordering via full sync invalidates removalSafetyRevision (for index-based estimates).
    state.torrents = [resizedT2, t1]
    let afterReorder = state.removalSafetyKey(for: request)
    #expect(afterReorder != lastKey)
    lastKey = afterReorder

    // 5. File path change invalidates both payloadGroupingRevision and RemovalSafetyKey.
    let oldPayloadRev = state.payloadGroupingRevision
    let movedFileT2 = Self.makeTorrent(
      id: 2,
      transmissionID: 99,
      addedDate: 1_700_000_999,
      totalSize: 20_000_000,
      files: [TorrentFile(name: "different.mkv", length: 20_000_000, bytesCompleted: 20_000_000)]
    )
    state.applyDeltaTorrentsForTesting([movedFileT2, t1], changedTorrents: [movedFileT2])
    #expect(state.payloadGroupingRevision != oldPayloadRev)
    let afterFileChange = state.removalSafetyKey(for: request)
    #expect(afterFileChange != lastKey)
    lastKey = afterFileChange

    // 6. Disappearing target invalidates immediately.
    let payloadBeforeRemoval = state.payloadGroupingRevision
    state.applyDeltaTorrentsForTesting([movedFileT2], changedTorrents: [], removedIDs: [t1.id])
    #expect(state.payloadGroupingRevision != payloadBeforeRemoval)
    #expect(state.removalSafetyKey(for: request) != lastKey)
  }

  @Test("H&R warning flip invalidates target key without affecting unrelated targets")
  @MainActor
  func hitAndRunWarningFlipBehavior() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-hr-flip")
    defer { cleanup() }

    // t1 is satisfied; t2 is incomplete with 0 bytes downloaded (requiresRemovalWarning: false).
    let t1 = Self.makeTorrent(id: 1, uploadRatio: 2.0, secondsSeeding: 86_400)
    let t2 = Self.makeTorrent(
      id: 2,
      leftUntilDone: 10_000_000,
      status: .download,
      uploadRatio: 0.0,
      secondsSeeding: 0
    )
    state.torrents = [t1, t2]

    let t1Request = PendingRemovalRequest(torrentIDs: [t1.id], defaultDeleteLocalData: true)
    let t2Request = PendingRemovalRequest(torrentIDs: [t2.id], defaultDeleteLocalData: true)
    let t1KeyBefore = state.removalSafetyKey(for: t1Request)
    let t2KeyBefore = state.removalSafetyKey(for: t2Request)
    #expect(t1KeyBefore.requiresWarning == false)
    #expect(t2KeyBefore.requiresWarning == false)

    let observationFired = SyncFlag()
    withObservationTracking {
      _ = state.removalSafetyKey(for: t2Request)
    } onChange: {
      observationFired.trigger()
    }

    // t2 downloads 1 MB (incomplete: isProtected stays false, requiresRemovalWarning flips true).
    let t2Downloading = Self.makeTorrent(
      id: 2,
      leftUntilDone: 9_000_000,
      status: .download,
      uploadRatio: 0.0,
      secondsSeeding: 0
    )
    let warningRevBefore = state.hitAndRunWarningRevision
    state.applyDeltaTorrentsForTesting([t1, t2Downloading], changedTorrents: [t2Downloading])

    #expect(state.hitAndRunWarningRevision != warningRevBefore)
    #expect(observationFired.value == true)

    let t1KeyAfter = state.removalSafetyKey(for: t1Request)
    let t2KeyAfter = state.removalSafetyKey(for: t2Request)
    #expect(t2KeyAfter.requiresWarning == true)
    #expect(t2KeyAfter != t2KeyBefore)
    // Unrelated t1 stays valid!
    #expect(t1KeyAfter == t1KeyBefore)
  }

  @Test("DiskReclaimerSheet inputs ignore speed-only ticks and react to target removal")
  @MainActor
  func diskReclaimerInputsIgnoreSpeedOnlyTicks() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-reclaimer-obs")
    defer { cleanup() }

    let t1 = Self.makeTorrent(
      id: 1, downloadDir: "/movies", rateUpload: 1_000, peersGettingFromUs: 1
    )
    let t2 = Self.makeTorrent(id: 2, downloadDir: "/movies")
    state.torrents = [t1, t2]

    let speedChanged = SyncFlag()
    var initialKey: AppState.ReclaimReportRequestKey?
    var initialPath: String?
    withObservationTracking {
      initialKey = state.currentReclaimReportRequestKey()
      initialPath = DiskReclaimerSheet.primaryStoragePath(
        sessionDownloadDir: state.sessionConfig?.downloadDir,
        discoveredDirectories: state.discoveredDownloadDirs,
        presets: state.downloadDirPresetsForActiveServer
      )
    } onChange: {
      speedChanged.trigger()
    }
    #expect(initialPath == "/movies")

    // Speed-only delta tick must NOT trigger any DiskReclaimerSheet observation.
    let fasterT1 = Self.makeTorrent(
      id: 1, downloadDir: "/movies", rateUpload: 5_000_000, peersGettingFromUs: 12
    )
    state.applyDeltaTorrentsForTesting([fasterT1, t2], changedTorrents: [fasterT1])
    #expect(speedChanged.value == false)
    #expect(state.currentReclaimReportRequestKey() == initialKey)

    // Removing a torrent bumps payloadGroupingRevision and fires DiskReclaimerSheet observation.
    let removalChanged = SyncFlag()
    let revBeforeRemoval = state.payloadGroupingRevision
    withObservationTracking {
      _ = state.currentReclaimReportRequestKey()
    } onChange: {
      removalChanged.trigger()
    }
    state.applyDeltaTorrentsForTesting([fasterT1], changedTorrents: [], removedIDs: [t2.id])
    #expect(removalChanged.value == true)
    #expect(state.payloadGroupingRevision != revBeforeRemoval)
  }

  @Test("DiskReclaimerSheet.primaryStoragePath resolves session, discovered, then presets")
  @MainActor
  func primaryStoragePathPrecedence() {
    let discovered = [
      DiscoveredDownloadDirectory(path: "/data/movies", torrentCount: 5, latestAddedDate: 100),
      DiscoveredDownloadDirectory(path: "/data/tv", torrentCount: 2, latestAddedDate: 200),
    ]
    #expect(
      DiskReclaimerSheet.primaryStoragePath(
        sessionDownloadDir: "  /session/dir  ",
        discoveredDirectories: discovered,
        presets: ["/preset"]
      ) == "/session/dir"
    )
    #expect(
      DiskReclaimerSheet.primaryStoragePath(
        sessionDownloadDir: "   ",
        discoveredDirectories: discovered,
        presets: ["/preset"]
      ) == "/data/movies"
    )
    #expect(
      DiskReclaimerSheet.primaryStoragePath(
        sessionDownloadDir: nil,
        discoveredDirectories: [],
        presets: ["  ", "/preset/fallback"]
      ) == "/preset/fallback"
    )
    #expect(
      DiskReclaimerSheet.primaryStoragePath(
        sessionDownloadDir: nil,
        discoveredDirectories: [],
        presets: []
      ) == nil
    )
  }

  @Test("CandidateSnapshotCache memoizes sorts/filters and invalidates on real input changes")
  @MainActor
  func candidateSnapshotCacheMemoization() {
    let torrents = [
      Self.makeTorrent(
        id: 1,
        name: "Alpha.Movie",
        downloadDir: "/vol1",
        totalSize: 5_000_000,
        trackerHost: "alpha.example.org"
      ),
      Self.makeTorrent(
        id: 2,
        name: "Beta.Series",
        downloadDir: "/vol2",
        totalSize: 20_000_000,
        trackerHost: "beta.example.org"
      ),
      Self.makeTorrent(
        id: 3,
        name: "Gamma.Doc",
        downloadDir: "/vol1",
        totalSize: 10_000_000,
        trackerHost: "gamma.example.org"
      ),
    ]
    let policy = HitAndRunPolicy(isEnabled: false)
    let criteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 0,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )
    let report = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: policy,
      criteria: criteria,
      now: Self.baseNow
    )

    let cache = DiskReclaimerSheet.CandidateSnapshotCache()
    let first = cache.snapshot(
      for: report,
      reportRevision: 1,
      sortOption: .size,
      sortAscending: false,
      trimmedSearchQuery: ""
    )
    #expect(cache.sortRecomputeCount == 1)
    #expect(cache.filterRecomputeCount == 1)
    #expect(
      first.visibleCandidates.map(\.torrent.name) == [
        "Beta.Series", "Gamma.Doc", "Alpha.Movie",
      ])
    #expect(first.validVisibleIDs.count == 3)

    // Repeated call with identical inputs hits cache without re-sorting or re-filtering.
    let second = cache.snapshot(
      for: report,
      reportRevision: 1,
      sortOption: .size,
      sortAscending: false,
      trimmedSearchQuery: ""
    )
    #expect(second == first)
    #expect(cache.sortRecomputeCount == 1)
    #expect(cache.filterRecomputeCount == 1)

    // Changing search query re-filters without re-sorting.
    let filtered = cache.snapshot(
      for: report,
      reportRevision: 1,
      sortOption: .size,
      sortAscending: false,
      trimmedSearchQuery: "vol1"
    )
    #expect(cache.sortRecomputeCount == 1)
    #expect(cache.filterRecomputeCount == 2)
    #expect(filtered.visibleCandidates.map(\.torrent.name) == ["Gamma.Doc", "Alpha.Movie"])
    #expect(filtered.validVisibleIDs == Set(filtered.visibleCandidates.map(\.id)))

    // Changing sort direction re-sorts and re-filters.
    let resorted = cache.snapshot(
      for: report,
      reportRevision: 1,
      sortOption: .size,
      sortAscending: true,
      trimmedSearchQuery: "vol1"
    )
    #expect(cache.sortRecomputeCount == 2)
    #expect(cache.filterRecomputeCount == 3)
    #expect(resorted.visibleCandidates.map(\.torrent.name) == ["Alpha.Movie", "Gamma.Doc"])

    // Incrementing reportRevision invalidates immediately.
    let updatedReport = cache.snapshot(
      for: report,
      reportRevision: 2,
      sortOption: .size,
      sortAscending: true,
      trimmedSearchQuery: "vol1"
    )
    #expect(updatedReport == resorted)
    #expect(cache.sortRecomputeCount == 3)
    #expect(cache.filterRecomputeCount == 4)

    // Nil report returns empty without recomputing.
    #expect(
      cache.snapshot(
        for: nil,
        reportRevision: 2,
        sortOption: .size,
        sortAscending: true,
        trimmedSearchQuery: "vol1"
      ) == .empty
    )
    #expect(cache.sortRecomputeCount == 3)
    #expect(cache.filterRecomputeCount == 4)

    // Reset forces recomputation on next call.
    cache.reset()
    _ = cache.snapshot(
      for: report,
      reportRevision: 2,
      sortOption: .size,
      sortAscending: true,
      trimmedSearchQuery: "vol1"
    )
    #expect(cache.sortRecomputeCount == 4)
    #expect(cache.filterRecomputeCount == 5)
  }

  @Test("Cross-seed sibling refresh ignores speed ticks and updates on sibling H&R flips")
  @MainActor
  func collisionSiblingRefreshObservation() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-sibling-refresh")
    defer { cleanup() }

    let sharedFile = TorrentFile(name: "shared.mkv", length: 10_000_000, bytesCompleted: 0)
    let target = Self.makeTorrent(
      id: 1,
      rateUpload: 1_000,
      peersGettingFromUs: 1,
      files: [sharedFile]
    )
    let sibling = Self.makeTorrent(
      id: 2,
      leftUntilDone: 10_000_000,
      status: .download,
      rateDownload: 1_000,
      peersConnected: 5,
      uploadRatio: 0.0,
      downloadedEverOverride: 0,
      secondsSeeding: 0,
      files: [sharedFile]
    )
    state.torrents = [target, sibling]
    let rawReport = state.crossSeedCollisions(for: [target])
    #expect(rawReport.hasCollisions)

    // Speed-only delta tick must not invalidate sibling refresh lookup.
    let speedChanged = SyncFlag()
    withObservationTracking {
      _ = RemoveTorrentConfirmationSheet.refreshedCollisionReport(
        from: rawReport,
        appState: state
      )
    } onChange: {
      speedChanged.trigger()
    }
    let fasterSibling = Self.makeTorrent(
      id: 2,
      leftUntilDone: 10_000_000,
      status: .download,
      rateDownload: 500_000,
      peersConnected: 20,
      uploadRatio: 0.0,
      downloadedEverOverride: 0,
      secondsSeeding: 0,
      files: [sharedFile]
    )
    state.applyDeltaTorrentsForTesting([target, fasterSibling], changedTorrents: [fasterSibling])
    #expect(speedChanged.value == false)

    // Flipping sibling's downloadedEver 0 -> >0 with completedBytes unchanged still fires H&R.
    let hrChanged = SyncFlag()
    let reclaimRevBefore = state.reclaimInputsRevision
    let warningRevBefore = state.hitAndRunWarningRevision
    withObservationTracking {
      _ = RemoveTorrentConfirmationSheet.refreshedCollisionReport(
        from: rawReport,
        appState: state
      )
    } onChange: {
      hrChanged.trigger()
    }
    let siblingWithData = Self.makeTorrent(
      id: 2,
      leftUntilDone: 10_000_000,
      status: .download,
      rateDownload: 500_000,
      peersConnected: 20,
      uploadRatio: 0.0,
      downloadedEverOverride: 1_000_000,
      secondsSeeding: 0,
      files: [sharedFile]
    )
    state.applyDeltaTorrentsForTesting(
      [target, siblingWithData],
      changedTorrents: [siblingWithData]
    )
    #expect(state.reclaimInputsRevision == reclaimRevBefore)
    #expect(state.hitAndRunWarningRevision != warningRevBefore)
    #expect(hrChanged.value == true)
    let refreshed = RemoveTorrentConfirmationSheet.refreshedCollisionReport(
      from: rawReport,
      appState: state
    )
    let refreshedSibling = try #require(refreshed.collisions.first?.siblingTorrent)
    #expect(state.hitAndRunEvaluation(for: refreshedSibling).requiresRemovalWarning == true)
  }

  @Test("removalReclaimEstimateKey ignores speed ticks and updates on completedBytes delta")
  @MainActor
  func removalReclaimEstimateKeyObservation() throws {
    let (state, cleanup) = try Self.makeAppState(scope: "issue267-estimate-key")
    defer { cleanup() }

    let downloading = Self.makeTorrent(
      id: 1,
      totalSize: 10_000_000,
      leftUntilDone: 4_000_000,
      status: .download,
      rateDownload: 50_000,
      peersConnected: 4,
      uploadRatio: 0.0,
      secondsSeeding: 0
    )
    state.torrents = [downloading]
    let request = PendingRemovalRequest(torrentIDs: [downloading.id], defaultDeleteLocalData: true)
    let safetyKey = state.removalSafetyKey(for: request)
    let groupingKey = RemovalReclaimGroupingKey(safety: safetyKey, filesByTorrentID: [:])
    let groups = try RemovalReclaimGroups(
      key: groupingKey,
      torrents: state.torrents,
      filesByTorrentID: [:]
    )

    let speedChanged = SyncFlag()
    var initialEstimateKey: RemovalReclaimEstimateKey?
    withObservationTracking {
      initialEstimateKey = state.removalReclaimEstimateKey(for: groups, liveKey: groupingKey)
    } onChange: {
      speedChanged.trigger()
    }
    #expect(initialEstimateKey?.completedBytes == [6_000_000])

    // Speed-only delta tick keeps completedBytes unchanged and must not invalidate observation.
    let faster = Self.makeTorrent(
      id: 1,
      totalSize: 10_000_000,
      leftUntilDone: 4_000_000,
      status: .download,
      rateDownload: 900_000,
      eta: 15,
      peersConnected: 25,
      uploadRatio: 0.0,
      secondsSeeding: 0
    )
    state.applyDeltaTorrentsForTesting([faster], changedTorrents: [faster])
    #expect(speedChanged.value == false)
    #expect(
      state.removalReclaimEstimateKey(for: groups, liveKey: groupingKey) == initialEstimateKey)

    // completedBytes delta invalidates observation and updates the estimate key immediately.
    let bytesChanged = SyncFlag()
    withObservationTracking {
      _ = state.removalReclaimEstimateKey(for: groups, liveKey: groupingKey)
    } onChange: {
      bytesChanged.trigger()
    }
    let progressed = Self.makeTorrent(
      id: 1,
      totalSize: 10_000_000,
      leftUntilDone: 2_000_000,
      status: .download,
      rateDownload: 900_000,
      eta: 10,
      peersConnected: 25,
      uploadRatio: 0.0,
      secondsSeeding: 0
    )
    state.applyDeltaTorrentsForTesting([progressed], changedTorrents: [progressed])
    #expect(bytesChanged.value == true)
    let updatedEstimateKey = state.removalReclaimEstimateKey(for: groups, liveKey: groupingKey)
    #expect(updatedEstimateKey?.completedBytes == [8_000_000])
    #expect(updatedEstimateKey != initialEstimateKey)
  }
}
