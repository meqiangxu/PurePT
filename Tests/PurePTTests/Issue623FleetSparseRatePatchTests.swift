import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #623 Sparse Fleet Speed Updates")
struct Issue623FleetSparseRatePatchTests {
  private static func makeTorrent(
    id: TorrentID,
    name: String,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    status: TorrentStatus = .download,
    percentDone: Double = 0.5,
    peersConnected: Int = 5,
    transmissionID: Int? = nil
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: 1_000_000,
      leftUntilDone: Int64(Double(1_000_000) * (1.0 - percentDone)),
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.0,
      uploadedEver: 500_000,
      downloadedEver: 500_000,
      eta: 60,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      peersConnected: peersConnected
    )
  }

  private static func canonicalID(_ index: Int) -> TorrentID {
    TorrentID(String(format: "%040x", index))
  }

  @MainActor
  private static func rebuildCoordinator(
    _ coordinator: FleetBrowserCoordinator,
    state: AppState,
    filter: FleetBrowserFilter
  ) async throws {
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let summaries = state.torrents.map { FleetTorrentSummary(torrent: $0) }
    let snapshot = FleetServerSnapshot(
      id: state.selectedProfileID,
      profileName: state.selectedProfile.name,
      displayAddress: "127.0.0.1:9091",
      engine: state.selectedProfile.engine,
      isSelected: true,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: summaries.reduce(0) { $0 + $1.rateDownload },
      uploadSpeed: summaries.reduce(0) { $0 + $1.rateUpload },
      activeTorrentCount: summaries.filter(\.isActive).count,
      totalTorrentCount: summaries.count,
      errorTorrentCount: summaries.filter(\.hasError).count,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: input.activeConnectionGeneration,
      torrentSummaries: summaries
    )
    let activeInput = FleetBrowserServerInput(
      snapshot: snapshot,
      connectionToken: input.activeConnectionToken,
      connectionGeneration: input.activeConnectionGeneration,
      availability: .live
    )
    let dataset = try #require(
      FleetBrowserEngine.buildDataset(
        from: [activeInput] + input.otherServerInputs,
        hitAndRunPolicy: input.hitAndRunPolicy,
        trackerProfiles: input.trackerProfiles
      )
    )
    let rows = try #require(FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter))
    await coordinator.rebuild(
      key: key,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, rows, nil) }
    )
  }

  @Test("Single-row delta emits one patch and avoids rebuilding caches or visible index")
  @MainActor
  func singleRowSparsePatchUnfrozenAndFrozen() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.single")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let count = 500
    let initial = (1...count).map { index in
      Self.makeTorrent(
        id: Self.canonicalID(index),
        name: "Torrent \(index)",
        rateDownload: Int64(index * 10),
        rateUpload: 100
      )
    }
    state.torrents = initial

    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(sortColumn: .name, sortAscending: true)
    try await Self.rebuildCoordinator(coordinator, state: state, filter: filter)

    let initialIndexRebuilds = coordinator.visibleIndexRebuildCountForTesting
    let targetID = Self.canonicalID(42)
    let targetRowID = try #require(coordinator.rows.first { $0.summary.id == targetID }?.id)
    let initialLiveDown = coordinator.availabilityCounts.liveDownloadSpeed

    // First volatile tick: builds empty unique-ID cache once and patches only 1 row.
    var merged1 = state.torrents
    let changed1 = Self.makeTorrent(
      id: targetID,
      name: "Torrent 42",
      rateDownload: 50_000,
      rateUpload: 100
    )
    merged1[41] = changed1
    let revBefore1 = state.fleetBrowserRateRevision
    state.applyDeltaTorrentsForTesting(merged1, changedTorrents: [changed1])
    #expect(state.fleetBrowserRateRevision == revBefore1 &+ 1)

    let patches1 = state.consumeActiveFleetRatePatches()
    #expect(patches1.count == 1)
    #expect(state.fleetBridge.activeFleetRatePatchRowCountForTesting == 1)
    #expect(state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting == 1)

    coordinator.applyRatePatches(patches1, filter: filter, freezeSortOrder: false)
    #expect(coordinator.visibleRow(for: targetRowID)?.summary.rateDownload == 50_000)
    #expect(
      coordinator.availabilityCounts.liveDownloadSpeed == initialLiveDown + (50_000 - 420)
    )
    #expect(coordinator.visibleIndexRebuildCountForTesting == initialIndexRebuilds)

    // Second volatile tick while hover-frozen: zero cache or visible-index rebuilds.
    var merged2 = state.torrents
    let changed2 = Self.makeTorrent(
      id: targetID,
      name: "Torrent 42",
      rateDownload: 60_000,
      rateUpload: 100
    )
    merged2[41] = changed2
    state.applyDeltaTorrentsForTesting(merged2, changedTorrents: [changed2])

    let patches2 = state.consumeActiveFleetRatePatches()
    #expect(patches2.count == 1)
    #expect(state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting == 1)

    coordinator.applyRatePatches(patches2, filter: filter, freezeSortOrder: true)
    #expect(coordinator.visibleRow(for: targetRowID)?.summary.rateDownload == 60_000)
    #expect(coordinator.visibleIndexRebuildCountForTesting == initialIndexRebuilds)
    #expect(state.consumeActiveFleetRatePatches().isEmpty)
  }

  @Test("Coalesced rate ticks accumulate all changed IDs before drain")
  @MainActor
  func coalescedRateTicksAccumulate() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.coalesce")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    state.torrents = (1...5).map { index in
      Self.makeTorrent(
        id: Self.canonicalID(index),
        name: "T\(index)",
        rateDownload: Int64(index * 100)
      )
    }

    var merged1 = state.torrents
    let t1 = Self.makeTorrent(id: Self.canonicalID(1), name: "T1", rateDownload: 1_111)
    merged1[0] = t1
    state.applyDeltaTorrentsForTesting(merged1, changedTorrents: [t1])

    var merged2 = state.torrents
    let t3 = Self.makeTorrent(id: Self.canonicalID(3), name: "T3", rateDownload: 3_333)
    merged2[2] = t3
    state.applyDeltaTorrentsForTesting(merged2, changedTorrents: [t3])

    let patches = state.consumeActiveFleetRatePatches()
    #expect(patches.count == 2)
    let patchByTorrentID = Dictionary(
      uniqueKeysWithValues: patches.map { ($0.rowID.torrentID, $0) }
    )
    #expect(patchByTorrentID[Self.canonicalID(1)]?.rateDownload == 1_111)
    #expect(patchByTorrentID[Self.canonicalID(3)]?.rateDownload == 3_333)
  }

  @Test("Duplicate canonical and colliding fallback IDs preserve exact disambiguators")
  @MainActor
  func duplicateAndFallbackDisambiguators() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.dups")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let dupHash = Self.canonicalID(999)
    let fallbackID = TorrentID.fallback(transmissionID: 7)
    let uniqueHash = Self.canonicalID(1000)

    state.torrents = [
      Self.makeTorrent(
        id: dupHash,
        name: "Dup A",
        rateDownload: 100,
        transmissionID: nil
      ),
      Self.makeTorrent(
        id: dupHash,
        name: "Dup B",
        rateDownload: 200,
        transmissionID: 1
      ),
      Self.makeTorrent(
        id: dupHash,
        name: "Dup C",
        rateDownload: 300,
        transmissionID: nil
      ),
      Self.makeTorrent(
        id: fallbackID,
        name: "Fallback A",
        rateDownload: 400,
        transmissionID: 7
      ),
      Self.makeTorrent(
        id: fallbackID,
        name: "Fallback B",
        rateDownload: 500,
        transmissionID: 7
      ),
      Self.makeTorrent(
        id: uniqueHash,
        name: "Unique",
        rateDownload: 600,
        transmissionID: 10
      ),
    ]

    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(sortColumn: .name, sortAscending: true)
    try await Self.rebuildCoordinator(coordinator, state: state, filter: filter)

    let datasetIDs = Set(coordinator.rows.map(\.id))
    let fullPatches = state.makeActiveFleetRatePatches(for: nil)
    #expect(fullPatches.count == coordinator.rows.count)
    #expect(Set(fullPatches.map(\.rowID)) == datasetIDs)

    // Updating one duplicate torrent emits only patches for that duplicate ID's occurrences.
    var merged = state.torrents
    let updatedDup = Self.makeTorrent(
      id: dupHash,
      name: "Dup C",
      rateDownload: 9_999,
      transmissionID: nil
    )
    merged[2] = updatedDup
    state.applyDeltaTorrentsForTesting(merged, changedTorrents: [updatedDup])

    let sparsePatches = state.consumeActiveFleetRatePatches()
    #expect(sparsePatches.count == 3)
    #expect(Set(sparsePatches.map(\.rowID)).isSubset(of: datasetIDs))

    let initialIndexRebuilds = coordinator.visibleIndexRebuildCountForTesting
    coordinator.applyRatePatches(sparsePatches, filter: filter, freezeSortOrder: true)
    #expect(coordinator.visibleIndexRebuildCountForTesting == initialIndexRebuilds)

    let dupARow = try #require(coordinator.rows.first { $0.summary.name == "Dup A" })
    let dupBRow = try #require(coordinator.rows.first { $0.summary.name == "Dup B" })
    let dupCRow = try #require(coordinator.rows.first { $0.summary.name == "Dup C" })
    #expect(dupARow.summary.rateDownload == 100)
    #expect(dupBRow.summary.rateDownload == 200)
    #expect(dupCRow.summary.rateDownload == 9_999)
    #expect(state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting == 1)

    // Structural change (transmissionID edit) invalidates the cached disambiguator map.
    var structuralMerged = state.torrents
    let structuralChange = Self.makeTorrent(
      id: dupHash,
      name: "Dup C",
      rateDownload: 9_999,
      transmissionID: 55
    )
    structuralMerged[2] = structuralChange
    let browserRevBefore = state.fleetBrowserRevision
    state.applyDeltaTorrentsForTesting(structuralMerged, changedTorrents: [structuralChange])
    #expect(state.fleetBrowserRevision == browserRevBefore &+ 1)
    #expect(state.fleetBridge.cachedActiveFleetDisambiguators == nil)
  }

  @Test("Frozen active filter removes newly inactive row and skips rebuild for non-visible tick")
  @MainActor
  func frozenActiveMembershipAndNonVisibleTick() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.frozen")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    state.torrents = [
      Self.makeTorrent(
        id: Self.canonicalID(1),
        name: "Alpha",
        rateDownload: 1_000,
        status: .download
      ),
      Self.makeTorrent(
        id: Self.canonicalID(2),
        name: "Beta",
        rateDownload: 500,
        status: .download
      ),
      Self.makeTorrent(
        id: Self.canonicalID(3),
        name: "Gamma",
        rateDownload: 0,
        status: .stopped
      ),
    ]

    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    try await Self.rebuildCoordinator(coordinator, state: state, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])

    // Value-only rate swap while frozen keeps order and avoids rebuilding visible indices.
    let betaRowID = try #require(coordinator.rows.first { $0.summary.name == "Beta" }?.id)
    let indexRebuildsBefore = coordinator.visibleIndexRebuildCountForTesting
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: betaRowID, rateDownload: 5_000, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: true
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.visibleRow(for: betaRowID)?.summary.rateDownload == 5_000)
    #expect(coordinator.visibleIndexRebuildCountForTesting == indexRebuildsBefore)

    // Non-visible stopped row rate tweak does not rebuild visible index.
    let gammaRowID = FleetRowID(
      serverID: profile.id,
      connectionGeneration: state.fleetConnectionGeneration(for: profile.id),
      torrentID: Self.canonicalID(3)
    )
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: gammaRowID, rateDownload: 0, rateUpload: 0, peersConnected: 1)],
      filter: filter,
      freezeSortOrder: true
    )
    #expect(coordinator.visibleIndexRebuildCountForTesting == indexRebuildsBefore)

    // Active row dropping to zero rate removes it from visible rows and rebuilds the index.
    let alphaRowID = try #require(coordinator.rows.first { $0.summary.name == "Alpha" }?.id)
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: alphaRowID, rateDownload: 0, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: true
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])
    #expect(coordinator.visibleRow(for: alphaRowID) == nil)
    #expect(coordinator.visibleIndexRebuildCountForTesting == indexRebuildsBefore + 1)
  }

  @Test("20,000-row single-torrent delta path stays sparse and avoids visible-index rebuilds")
  @MainActor
  func twentyThousandRowSparsePathBenchmark() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.bench20k")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Big", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let total = 20_000
    state.torrents = (1...total).map { index in
      Self.makeTorrent(
        id: Self.canonicalID(index),
        name: "Torrent \(index)",
        rateDownload: Int64(index)
      )
    }

    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(sortColumn: .name, sortAscending: true)
    try await Self.rebuildCoordinator(coordinator, state: state, filter: filter)
    #expect(coordinator.rows.count == total)

    // Warm up the unique-ID disambiguator cache on tick 0.
    let targetID = Self.canonicalID(10_001)
    var warmupMerged = state.torrents
    let warmupTorrent = Self.makeTorrent(
      id: targetID,
      name: "Torrent 10001",
      rateDownload: 123_456
    )
    warmupMerged[10_000] = warmupTorrent
    state.applyDeltaTorrentsForTesting(warmupMerged, changedTorrents: [warmupTorrent])
    let warmupPatches = state.consumeActiveFleetRatePatches()
    coordinator.applyRatePatches(warmupPatches, filter: filter, freezeSortOrder: true)

    let indexRebuildsBefore = coordinator.visibleIndexRebuildCountForTesting
    let disambiguatorRebuildsBefore =
      state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting
    let targetRowID = try #require(
      coordinator.rows.first { $0.summary.id == targetID }?.id
    )

    let clock = ContinuousClock()
    let iterations = 50
    let start = clock.now
    for step in 1...iterations {
      var merged = state.torrents
      let updated = Self.makeTorrent(
        id: targetID,
        name: "Torrent 10001",
        rateDownload: Int64(200_000 + step)
      )
      merged[10_000] = updated
      state.applyDeltaTorrentsForTesting(merged, changedTorrents: [updated])
      let patches = state.consumeActiveFleetRatePatches()
      #expect(patches.count == 1)
      coordinator.applyRatePatches(patches, filter: filter, freezeSortOrder: true)
    }
    let elapsed = clock.now - start
    #expect(coordinator.visibleRow(for: targetRowID)?.summary.rateDownload == 200_050)
    #expect(coordinator.visibleIndexRebuildCountForTesting == indexRebuildsBefore)
    #expect(
      state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting
        == disambiguatorRebuildsBefore
    )
    print("Issue623 20k-row sparse delta (\(iterations) ticks): \(elapsed)")
  }

  @Test("Overflow flips to full patch once and resets for subsequent sparse ticks")
  @MainActor
  func overflowToFullPatchAndReset() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.overflow")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let total = 300
    state.torrents = (1...total).map { index in
      Self.makeTorrent(
        id: Self.canonicalID(index),
        name: "T\(index)",
        rateDownload: Int64(index * 10)
      )
    }

    // Threshold is max(128, total / 2) == 150. Recording 151 IDs overflows to full patch.
    let overflowIDs = (1...151).map { Self.canonicalID($0) }
    state.fleetBridge.recordPendingFleetRateChanges(overflowIDs, totalTorrentCount: total)
    #expect(state.fleetBridge.pendingFleetRateRequiresFullPatch)
    #expect(state.fleetBridge.pendingFleetRateChangedIDs.isEmpty)

    let fullPatches = state.consumeActiveFleetRatePatches()
    #expect(fullPatches.count == total)
    #expect(!state.fleetBridge.pendingFleetRateRequiresFullPatch)
    #expect(state.fleetBridge.pendingFleetRateChangedIDs.isEmpty)

    // Subsequent single-row delta stays sparse again (1 patch, not 300).
    var merged = state.torrents
    let updated = Self.makeTorrent(
      id: Self.canonicalID(10),
      name: "T10",
      rateDownload: 99_999
    )
    merged[9] = updated
    state.applyDeltaTorrentsForTesting(merged, changedTorrents: [updated])
    let sparsePatches = state.consumeActiveFleetRatePatches()
    #expect(sparsePatches.count == 1)
    #expect(sparsePatches[0].rowID.torrentID == Self.canonicalID(10))
    #expect(sparsePatches[0].rateDownload == 99_999)
  }

  @Test("Stale duplicate-index cache triggers rebuild and emits valid disambiguated patches")
  @MainActor
  func staleDuplicateIndexRecovery() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.staleDup")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let dupHash = Self.canonicalID(555)
    let otherHash = Self.canonicalID(556)
    let dupA = Self.makeTorrent(id: dupHash, name: "Dup A", rateDownload: 100, transmissionID: 1)
    let dupB = Self.makeTorrent(id: dupHash, name: "Dup B", rateDownload: 200, transmissionID: 2)
    let other = Self.makeTorrent(id: otherHash, name: "Other", rateDownload: 300)
    state.torrents = [dupA, dupB, other]

    // Warm the duplicate disambiguator cache at indices [0, 1] for dupHash.
    _ = state.makeActiveFleetRatePatches(for: [dupHash])
    #expect(state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting == 1)

    // Reorder without changing count or transmissionID so cached indices [0, 1] go stale.
    let reorderedDupA = Self.makeTorrent(
      id: dupHash,
      name: "Dup A",
      rateDownload: 100,
      transmissionID: 1
    )
    let reordered = [other, reorderedDupA, dupB]
    state.applyDeltaTorrentsForTesting(reordered, changedTorrents: [])

    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(sortColumn: .name, sortAscending: true)
    try await Self.rebuildCoordinator(coordinator, state: state, filter: filter)
    let expectedIDs = Set(coordinator.rows.map(\.id))

    let recovered = state.makeActiveFleetRatePatches(for: [dupHash])
    #expect(recovered.count == state.torrents.count)
    #expect(Set(recovered.map(\.rowID)) == expectedIDs)
    #expect(state.fleetBridge.activeFleetDisambiguatorRebuildCountForTesting == 2)
  }

  @Test("Rebuild commit clears pending rate changes only when rate revision is unchanged")
  @MainActor
  func rebuildCommitClearsPendingRateChangesConditionally() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue623.commitClear")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    state.torrents = (1...10).map { index in
      Self.makeTorrent(
        id: Self.canonicalID(index),
        name: "T\(index)",
        rateDownload: Int64(index * 10)
      )
    }

    // Overflow pending rate changes, then commit with unchanged rate revision -> cleared.
    state.fleetBridge.pendingFleetRateRequiresFullPatch = true
    let startRev = state.fleetBrowserRateRevision
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(sortColumn: .name, sortAscending: true)
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    await coordinator.rebuild(
      key: key,
      makeInput: { input },
      filter: filter,
      onCommitted: {
        if state.fleetBrowserRateRevision == startRev {
          state.clearPendingFleetRateChanges()
        }
      },
      runner: { _, _ in (.empty, [], nil) }
    )
    #expect(!state.fleetBridge.pendingFleetRateRequiresFullPatch)
    #expect(state.fleetBridge.pendingFleetRateChangedIDs.isEmpty)

    // Mid-rebuild volatile tick bumps rate revision -> pending ID preserved on commit.
    let midRev = state.fleetBrowserRateRevision
    var merged = state.torrents
    let changed = Self.makeTorrent(id: Self.canonicalID(3), name: "T3", rateDownload: 7_777)
    merged[2] = changed
    state.applyDeltaTorrentsForTesting(merged, changedTorrents: [changed])
    #expect(state.fleetBrowserRateRevision != midRev)

    await coordinator.rebuild(
      key: key,
      makeInput: { input },
      filter: filter,
      onCommitted: {
        if state.fleetBrowserRateRevision == midRev {
          state.clearPendingFleetRateChanges()
        }
      },
      runner: { _, _ in (.empty, [], nil) }
    )
    #expect(state.fleetBridge.pendingFleetRateChangedIDs.contains(Self.canonicalID(3)))
  }
}
