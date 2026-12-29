import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #315 Sparse Sort & Hidden Filter Preservation Tests")
struct Issue315SparseSortTests {
  private static func makeHash(_ seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeTorrent(
    index: Int,
    status: TorrentStatus = .seed,
    rateUpload: Int64 = 0,
    rateDownload: Int64 = 0,
    labels: [String] = [],
    category: String? = nil,
    downloadDir: String = "/downloads",
    transmissionID: Int? = nil,
    idOverride: TorrentID? = nil
  ) -> Torrent {
    Torrent(
      id: idOverride ?? TorrentID(makeHash(index)),
      transmissionID: transmissionID ?? index,
      name: "Torrent \(index)",
      status: status,
      percentDone: status == .download ? 0.5 : 1.0,
      totalSize: 1_048_576,
      leftUntilDone: status == .download ? 524_288 : 0,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.0,
      uploadedEver: 1_048_576,
      downloadedEver: 1_048_576,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      labels: labels,
      category: category,
      secondsSeeding: 600
    )
  }

  @MainActor
  private static func makeState(scope: String) throws -> (AppState, () -> Void) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue315-\(scope)")
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let cleanup = {
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
    }
    return (state, cleanup)
  }

  @Test("Hidden sort-key change preserves visible ordering without recompute or reorder")
  @MainActor
  func hiddenSortKeyChangePreservesVisibleOrder() throws {
    let (state, cleanup) = try Self.makeState(scope: "hidden")
    defer { cleanup() }

    var library: [Torrent] = []
    for i in 1...120 {
      let isVisible = i <= 60
      library.append(
        Self.makeTorrent(
          index: i,
          status: isVisible ? .seed : .stopped,
          rateUpload: Int64(i * 10)
        )
      )
    }
    state.sidebarFilter = .status(.seeding)
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = library

    let initialOrder = state.filteredTorrents.map(\.id)
    #expect(initialOrder.count == 60)
    let initialRecomputes = state.filteredTorrentsRecomputeCountForTesting
    let initialSparseReorders = state.filteredTorrentsSparseReorderCountForTesting

    // Change a hidden (stopped) torrent's upload speed.
    var updatedLibrary = library
    let hidden = library[90]
    let updatedHidden = Self.makeTorrent(
      index: 91,
      status: .stopped,
      rateUpload: 999_999
    )
    updatedLibrary[90] = updatedHidden

    state.applyDeltaTorrentsForTesting(
      updatedLibrary,
      changedTorrents: [updatedHidden],
      removedIDs: []
    )

    #expect(state.filteredTorrents.map(\.id) == initialOrder)
    #expect(state.filteredTorrentsRecomputeCountForTesting == initialRecomputes)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == initialSparseReorders)
    #expect(state.torrent(withID: hidden.id)?.rateUpload == 999_999)
  }

  @Test("Single sparse visible sort-key change matches full sort with deterministic ties")
  @MainActor
  func singleSparseVisibleSortKeyChange() throws {
    let (state, cleanup) = try Self.makeState(scope: "single-sparse")
    defer { cleanup() }

    let count = 200
    var library = (1...count).map { index in
      Self.makeTorrent(
        index: index,
        rateUpload: Int64((index % 5) * 1_000)
      )
    }
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = library
    _ = state.filteredTorrents

    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    let recomputesBefore = state.filteredTorrentsRecomputeCountForTesting
    let sparseBefore = state.filteredTorrentsSparseReorderCountForTesting

    // 1. Move a row from tie group 0 to 2_500 (middle).
    let midIdx = count / 2
    let midUpdated = Self.makeTorrent(index: midIdx + 1, rateUpload: 2_500)
    library[midIdx] = midUpdated
    state.applyDeltaTorrentsForTesting(library, changedTorrents: [midUpdated])

    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 1)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))

    // 2. Move the same row to the very front (highest upload speed).
    let frontUpdated = Self.makeTorrent(index: midIdx + 1, rateUpload: 99_999)
    library[midIdx] = frontUpdated
    state.applyDeltaTorrentsForTesting(library, changedTorrents: [frontUpdated])

    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 2)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))

    // 3. Move the same row into an existing tie group (3_000).
    let tieUpdated = Self.makeTorrent(index: midIdx + 1, rateUpload: 3_000)
    library[midIdx] = tieUpdated
    state.applyDeltaTorrentsForTesting(library, changedTorrents: [tieUpdated])

    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 3)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))

    // 4. Move the same row back down to 0 (rightward move).
    let backUpdated = Self.makeTorrent(index: midIdx + 1, rateUpload: 0)
    library[midIdx] = backUpdated
    state.applyDeltaTorrentsForTesting(library, changedTorrents: [backUpdated])

    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 4)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))
  }

  @Test("Multiple sparse visible sort-key changes match full sort without full recompute")
  @MainActor
  func multipleSparseVisibleSortKeyChanges() throws {
    let (state, cleanup) = try Self.makeState(scope: "multi-sparse")
    defer { cleanup() }

    let count = 200
    var library = (1...count).map { index in
      Self.makeTorrent(index: index, rateUpload: Int64((index % 10) * 500))
    }
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = library
    _ = state.filteredTorrents

    let recomputesBefore = state.filteredTorrentsRecomputeCountForTesting
    let sparseBefore = state.filteredTorrentsSparseReorderCountForTesting

    let targetIndices = [5, 42, 99, 150, 190]
    var changed: [Torrent] = []
    for (offset, idx) in targetIndices.enumerated() {
      let updated = Self.makeTorrent(
        index: idx + 1,
        rateUpload: Int64(offset == 2 ? 99_999 : (offset + 1) * 1_250)
      )
      library[idx] = updated
      changed.append(updated)
    }

    state.applyDeltaTorrentsForTesting(library, changedTorrents: changed)

    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 1)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))
  }

  @Test("Hover freeze keeps visual order on sparse speed delta and restores live order on unfreeze")
  @MainActor
  func hoverFreezePreservesOrderDuringSparseDelta() throws {
    let (state, cleanup) = try Self.makeState(scope: "hover-freeze")
    defer { cleanup() }

    var library = (1...64).map { index in
      Self.makeTorrent(index: index, rateUpload: Int64(index * 100))
    }
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = library
    let frozenOrder = state.filteredTorrents.map(\.id)
    let recomputesBefore = state.filteredTorrentsRecomputeCountForTesting

    state.setTorrentListHovered(true)
    #expect(state.isLiveSortOrderFrozen == true)

    let promoted = Self.makeTorrent(index: 1, rateUpload: 999_999)
    library[0] = promoted
    state.applyDeltaTorrentsForTesting(library, changedTorrents: [promoted])

    #expect(state.filteredTorrents.map(\.id) == frozenOrder)
    #expect(state.filteredTorrents.first(where: { $0.id == promoted.id })?.rateUpload == 999_999)
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)

    state.setTorrentListHovered(false)
    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore + 1)
  }

  @Test("Duplicate IDs and non-sparse deltas fall back cleanly to full sort")
  @MainActor
  func ambiguousAndNonSparseFallbackToFullSort() throws {
    let (state, cleanup) = try Self.makeState(scope: "fallback")
    defer { cleanup() }

    let sharedID = TorrentID(Self.makeHash(1))
    var dupLibrary = (1...32).map { index in
      Self.makeTorrent(
        index: index,
        rateUpload: Int64(index * 100),
        transmissionID: index,
        idOverride: index == 2 ? sharedID : nil
      )
    }
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = dupLibrary
    _ = state.filteredTorrents
    let recomputesDup = state.filteredTorrentsRecomputeCountForTesting
    let sparseDup = state.filteredTorrentsSparseReorderCountForTesting

    let dupUpdated = Self.makeTorrent(
      index: 1,
      rateUpload: 50_000,
      transmissionID: 1,
      idOverride: sharedID
    )
    dupLibrary[0] = dupUpdated
    state.applyDeltaTorrentsForTesting(dupLibrary, changedTorrents: [dupUpdated])

    _ = state.filteredTorrents
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseDup)
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesDup + 1)

    // Non-sparse delta (> 1/8 of list) also falls back to full sort.
    var library = (1...32).map { index in
      Self.makeTorrent(index: index, rateUpload: Int64(index * 100))
    }
    state.torrents = library
    _ = state.filteredTorrents
    let recomputesNonSparse = state.filteredTorrentsRecomputeCountForTesting
    let sparseNonSparse = state.filteredTorrentsSparseReorderCountForTesting

    var changed: [Torrent] = []
    for idx in 0..<8 {
      let updated = Self.makeTorrent(index: idx + 1, rateUpload: Int64(50_000 - idx))
      library[idx] = updated
      changed.append(updated)
    }
    state.applyDeltaTorrentsForTesting(library, changedTorrents: changed)
    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    #expect(state.filteredTorrents.map(\.id) == library.sorted(using: comparator).map(\.id))
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseNonSparse)
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesNonSparse + 1)
  }

  private static func baseAddress(of array: [Torrent]) -> UnsafeRawPointer? {
    array.withUnsafeBufferPointer { buffer in
      guard buffer.count > 0 else { return nil }
      return UnsafeRawPointer(buffer.baseAddress)
    }
  }

  @Test("Plan + applySparseInPlaceTorrentUpdate preserves backing buffers for torrents and cache")
  @MainActor
  func sparseCommitPreservesBackingBufferAddresses() throws {
    let (state, cleanup) = try Self.makeState(scope: "buffer-preservation")
    defer { cleanup() }

    let count = 200
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.torrents = (1...count).map { index in
      Self.makeTorrent(index: index, rateUpload: Int64((index % 5) * 1_000))
    }
    _ = state.filteredTorrents

    let torrentsBaseBefore = Self.baseAddress(of: state.untrackedTorrents)
    let filteredBaseBefore = state.cachedFilteredTorrents.flatMap(Self.baseAddress(of:))
    let recomputesBefore = state.filteredTorrentsRecomputeCountForTesting
    let sparseBefore = state.filteredTorrentsSparseReorderCountForTesting

    let target = state.untrackedTorrents[100]
    let updated = Self.makeTorrent(
      index: target.transmissionID ?? 101,
      rateUpload: 2_500
    )
    let plan = TorrentDeltaMerger.planSparseInPlaceUpdate(
      current: state.untrackedTorrents,
      updated: [updated],
      removedIDs: [],
      identityIndex: state.torrentDeltaIdentityIndex
    )
    #expect(plan != nil)
    #expect(plan?.didChange == true)

    if let plan, let mergeResult = state.applySparseInPlaceTorrentUpdate(plan: plan) {
      state.applyDeltaTorrents(
        mergeResult.torrents,
        changedTorrents: mergeResult.changedTorrents,
        removedIDs: mergeResult.actuallyRemovedIDs,
        reboundIdentityIndex: mergeResult.reboundIdentityIndex
      )
    }

    let torrentsBaseAfter = Self.baseAddress(of: state.untrackedTorrents)
    let filteredBaseAfter = state.cachedFilteredTorrents.flatMap(Self.baseAddress(of:))
    #expect(torrentsBaseAfter == torrentsBaseBefore)
    #expect(filteredBaseAfter == filteredBaseBefore)
    #expect(state.filteredTorrentsRecomputeCountForTesting == recomputesBefore)
    #expect(state.filteredTorrentsSparseReorderCountForTesting == sparseBefore + 1)
    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    #expect(
      state.filteredTorrents.map(\.id)
        == state.untrackedTorrents.sorted(using: comparator).map(\.id)
    )
  }

  @Test("Mixed delta, active search, H&R filter, and >64 changes behave accurately")
  @MainActor
  func mixedSearchHRAndOverThresholdCases() throws {
    // 1. Mixed visible + hidden delta reorders only the visible row.
    let (mixedState, mixedCleanup) = try Self.makeState(scope: "mixed-delta")
    defer { mixedCleanup() }
    var mixedLibrary: [Torrent] = []
    for i in 1...120 {
      mixedLibrary.append(
        Self.makeTorrent(
          index: i,
          status: i <= 60 ? .seed : .stopped,
          rateUpload: Int64(i * 10)
        )
      )
    }
    mixedState.sidebarFilter = .status(.seeding)
    mixedState.sortOption = .uploadSpeed
    mixedState.sortAscending = false
    mixedState.torrents = mixedLibrary
    _ = mixedState.filteredTorrents
    let mixedRecomputes = mixedState.filteredTorrentsRecomputeCountForTesting
    let mixedSparse = mixedState.filteredTorrentsSparseReorderCountForTesting

    let visibleUpdated = Self.makeTorrent(index: 1, status: .seed, rateUpload: 50_000)
    let hiddenUpdated = Self.makeTorrent(index: 90, status: .stopped, rateUpload: 99_999)
    mixedLibrary[0] = visibleUpdated
    mixedLibrary[89] = hiddenUpdated
    mixedState.applyDeltaTorrentsForTesting(
      mixedLibrary,
      changedTorrents: [visibleUpdated, hiddenUpdated]
    )
    let comparator = TorrentSortComparator(column: .uploadSpeed, order: .reverse)
    #expect(mixedState.filteredTorrentsRecomputeCountForTesting == mixedRecomputes)
    #expect(mixedState.filteredTorrentsSparseReorderCountForTesting == mixedSparse + 1)
    #expect(
      mixedState.filteredTorrents.map(\.id)
        == mixedLibrary.filter { $0.status == .seed }.sorted(using: comparator).map(\.id)
    )

    // 2. Active search query preserves sparse reorder when searchable fields do not change.
    let (searchState, searchCleanup) = try Self.makeState(scope: "active-search")
    defer { searchCleanup() }
    var searchLibrary = (1...120).map { i in
      Self.makeTorrent(index: i, status: .seed, rateUpload: Int64(i * 10))
    }
    searchState.searchQuery = "Torrent"
    searchState.sortOption = .uploadSpeed
    searchState.sortAscending = false
    searchState.torrents = searchLibrary
    _ = searchState.filteredTorrents
    let searchRecomputes = searchState.filteredTorrentsRecomputeCountForTesting
    let searchSparse = searchState.filteredTorrentsSparseReorderCountForTesting

    let searchPromoted = Self.makeTorrent(index: 2, status: .seed, rateUpload: 80_000)
    searchLibrary[1] = searchPromoted
    searchState.applyDeltaTorrentsForTesting(searchLibrary, changedTorrents: [searchPromoted])
    #expect(searchState.filteredTorrentsRecomputeCountForTesting == searchRecomputes)
    #expect(searchState.filteredTorrentsSparseReorderCountForTesting == searchSparse + 1)
    #expect(searchState.filteredTorrents.first?.id == searchPromoted.id)

    // 3. H&R filter preserves sparse reorder when protection status is unchanged.
    let (hrState, hrCleanup) = try Self.makeState(scope: "hr-filter")
    defer { hrCleanup() }
    var hrLibrary = (1...64).map { i in
      Self.makeTorrent(index: i, status: .seed, rateUpload: Int64(i * 10))
    }
    hrState.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 2.0),
      privateTorrentsOnly: false
    )
    hrState.sidebarFilter = .status(.hitAndRun)
    hrState.sortOption = .uploadSpeed
    hrState.sortAscending = false
    hrState.torrents = hrLibrary
    _ = hrState.filteredTorrents
    let hrRecomputes = hrState.filteredTorrentsRecomputeCountForTesting
    let hrSparse = hrState.filteredTorrentsSparseReorderCountForTesting

    let hrPromoted = Self.makeTorrent(index: 3, status: .seed, rateUpload: 75_000)
    hrLibrary[2] = hrPromoted
    hrState.applyDeltaTorrentsForTesting(hrLibrary, changedTorrents: [hrPromoted])
    #expect(hrState.filteredTorrentsRecomputeCountForTesting == hrRecomputes)
    #expect(hrState.filteredTorrentsSparseReorderCountForTesting == hrSparse + 1)
    #expect(hrState.filteredTorrents.first?.id == hrPromoted.id)

    // 4. Exceeding maxSparseReorderChangedRows (65 changes in 600 rows) falls back to full sort.
    let (overState, overCleanup) = try Self.makeState(scope: "over-threshold")
    defer { overCleanup() }
    var overLibrary = (1...600).map { i in
      Self.makeTorrent(index: i, status: .seed, rateUpload: Int64(i))
    }
    overState.sortOption = .uploadSpeed
    overState.sortAscending = false
    overState.torrents = overLibrary
    _ = overState.filteredTorrents
    let overRecomputes = overState.filteredTorrentsRecomputeCountForTesting
    let overSparse = overState.filteredTorrentsSparseReorderCountForTesting

    var overChanged: [Torrent] = []
    for idx in 0..<65 {
      let updated = Self.makeTorrent(
        index: idx + 1,
        status: .seed,
        rateUpload: Int64(100_000 - idx)
      )
      overLibrary[idx] = updated
      overChanged.append(updated)
    }
    overState.applyDeltaTorrentsForTesting(overLibrary, changedTorrents: overChanged)
    #expect(overState.filteredTorrents.map(\.id) == overLibrary.sorted(using: comparator).map(\.id))
    #expect(overState.filteredTorrentsSparseReorderCountForTesting == overSparse)
    #expect(overState.filteredTorrentsRecomputeCountForTesting == overRecomputes + 1)
  }

  @Test("qBittorrent sparse speed-only deltas reuse categoryGroups until inputs change")
  @MainActor
  func qBittorrentCategoryGroupsCacheReuseOnSparseDeltas() throws {
    let (state, cleanup) = try Self.makeState(scope: "qbit-category-cache")
    defer { cleanup() }

    let qbit = ServerProfile(name: "qBit", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    state.profiles = [qbit]
    state.selectedProfileID = qbit.id
    state.serverCategories = [
      TorrentCategory(name: "Movies", savePath: "/movies"),
      TorrentCategory(name: "TV", savePath: "/tv"),
      TorrentCategory(name: "Empty", savePath: "/empty"),
    ]

    let count = 200
    let library: [Torrent] = (1...count).map { index in
      let category: String? =
        if index <= 80 {
          "Movies"
        } else if index <= 140 {
          "TV"
        } else {
          nil
        }
      return Self.makeTorrent(
        index: index,
        rateUpload: Int64(index),
        category: category
      )
    }
    state.isSidebarCategoriesExpanded = false
    state.torrents = library

    #expect(state.categoryGroups.first(where: { $0.isUncategorized })?.torrentCount == 60)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 80)
    #expect(state.categoryGroups.first(where: { $0.name == "TV" })?.torrentCount == 60)
    #expect(state.categoryGroups.first(where: { $0.name == "Empty" })?.torrentCount == 0)
    let baselineRecomputes = state.categoryGroupsRecomputeCountForTesting
    #expect(baselineRecomputes == 1)

    func commitSparse(updated: [Torrent], removedIDs: [TorrentID] = []) throws {
      let plan = try #require(
        TorrentDeltaMerger.planSparseInPlaceUpdate(
          current: state.untrackedTorrents,
          updated: updated,
          removedIDs: removedIDs,
          identityIndex: state.torrentDeltaIdentityIndex
        )
      )
      #expect(plan.didChange)
      let mergeResult = try #require(state.applySparseInPlaceTorrentUpdate(plan: plan))
      state.applyDeltaTorrents(
        mergeResult.torrents,
        changedTorrents: mergeResult.changedTorrents,
        removedIDs: mergeResult.actuallyRemovedIDs,
        reboundIdentityIndex: mergeResult.reboundIdentityIndex
      )
    }

    // 1. Speed-only sparse delta with category section collapsed skips recompute.
    let fasterMovie = Self.makeTorrent(index: 10, rateUpload: 500_000, category: "Movies")
    try commitSparse(updated: [fasterMovie])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes)
    #expect(state.torrent(withID: fasterMovie.id)?.rateUpload == 500_000)

    // 2. Speed-only sparse delta with category section expanded also skips recompute.
    state.isSidebarCategoriesExpanded = true
    let fasterUncat = Self.makeTorrent(index: 150, rateUpload: 600_000, category: nil)
    try commitSparse(updated: [fasterUncat])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes)

    // 3. Torrent downloadDir edit updates discoveredDownloadDirs without rebuilding categories.
    let movedMovie = Self.makeTorrent(
      index: 10,
      rateUpload: 500_000,
      category: "Movies",
      downloadDir: "/fast-nvme"
    )
    try commitSparse(updated: [movedMovie])
    #expect(state.discoveredDownloadDirs.contains(where: { $0.path == "/fast-nvme" }))
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes)

    // 4. Category assignment (uncategorized -> Movies) rebuilds and updates counts.
    let assigned = Self.makeTorrent(index: 150, rateUpload: 600_000, category: "Movies")
    try commitSparse(updated: [assigned])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 1)
    #expect(state.categoryGroups.first(where: { $0.isUncategorized })?.torrentCount == 59)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 81)

    // 5. Category move (Movies -> TV) rebuilds and updates counts.
    let movedCat = Self.makeTorrent(index: 150, rateUpload: 600_000, category: "TV")
    try commitSparse(updated: [movedCat])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 2)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 80)
    #expect(state.categoryGroups.first(where: { $0.name == "TV" })?.torrentCount == 61)

    // 6. Category clear (TV -> nil) rebuilds and updates counts.
    let clearedCat = Self.makeTorrent(index: 150, rateUpload: 600_000, category: nil)
    try commitSparse(updated: [clearedCat])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 3)
    #expect(state.categoryGroups.first(where: { $0.name == "TV" })?.torrentCount == 60)
    #expect(state.categoryGroups.first(where: { $0.isUncategorized })?.torrentCount == 60)

    // 7. Removal updates counts.
    let removedID = library[0].id
    var withoutFirst = state.untrackedTorrents
    withoutFirst.removeAll { $0.id == removedID }
    state.applyDeltaTorrentsForTesting(
      withoutFirst,
      changedTorrents: [],
      removedIDs: [removedID]
    )
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 4)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 79)

    // 8. Addition updates counts.
    let added = Self.makeTorrent(index: 201, rateUpload: 100, category: "Empty")
    var withAdded = state.untrackedTorrents
    withAdded.append(added)
    state.applyDeltaTorrentsForTesting(withAdded, changedTorrents: [added], removedIDs: [])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 5)
    #expect(state.categoryGroups.first(where: { $0.name == "Empty" })?.torrentCount == 1)

    // 9. Server category savePath edit invalidates cache and updates group metadata on next delta.
    state.serverCategories = [
      TorrentCategory(name: "Movies", savePath: "/archive/movies"),
      TorrentCategory(name: "TV", savePath: "/tv"),
      TorrentCategory(name: "Empty", savePath: "/empty"),
    ]
    let speedAfterPathEdit = Self.makeTorrent(index: 201, rateUpload: 200, category: "Empty")
    try commitSparse(updated: [speedAfterPathEdit])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 6)
    #expect(
      state.categoryGroups.first(where: { $0.name == "Movies" })?.savePath == "/archive/movies")

    // 10. Subsequent speed-only delta reuses cache again.
    let speedAgain = Self.makeTorrent(index: 201, rateUpload: 300, category: "Empty")
    try commitSparse(updated: [speedAgain])
    #expect(state.categoryGroupsRecomputeCountForTesting == baselineRecomputes + 6)
  }
}
