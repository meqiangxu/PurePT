import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #632 Fleet Peer Count Patch Clearing")
struct Issue632FleetPeerCountPatchTests {
  private static func canonicalID(_ index: Int) -> TorrentID {
    TorrentID(String(format: "%040x", index))
  }

  private static func makeTorrent(
    id: TorrentID,
    name: String,
    rateDownload: Int64 = 100,
    rateUpload: Int64 = 0,
    peersConnected: Int?
  ) throws -> Torrent {
    var payload: [String: Any] = [
      "hashString": id.rawValue,
      "name": name,
      "status": 4,
      "percentDone": 0.5,
      "totalSize": 1_000_000,
      "leftUntilDone": 500_000,
      "rateDownload": rateDownload,
      "rateUpload": rateUpload,
      "uploadRatio": 1.0,
      "uploadedEver": 500_000,
      "downloadedEver": 500_000,
      "eta": 60,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1_700_000_000,
    ]
    if let peersConnected {
      payload["peersConnected"] = peersConnected
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return try JSONDecoder().decode(Torrent.self, from: data)
  }

  private static func makeDataset(
    profileID: UUID,
    profileName: String,
    generation: UInt64,
    torrents: [Torrent],
    now: Date = Date()
  ) throws -> FleetBrowserDataset {
    let summaries = torrents.map { FleetTorrentSummary(torrent: $0) }
    let snapshot = FleetServerSnapshot(
      id: profileID,
      profileName: profileName,
      displayAddress: "127.0.0.1:9091",
      engine: .transmission,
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
      connectionGeneration: generation,
      torrentSummaries: summaries
    )
    let input = FleetBrowserServerInput(
      snapshot: snapshot,
      connectionToken: "gen-\(generation)",
      connectionGeneration: generation,
      availability: .live
    )
    return try #require(FleetBrowserEngine.buildDataset(from: [input]))
  }

  @Test("FleetTorrentSummary.updatingRates distinguishes keep, clear, and set")
  func summaryUpdatingRatesSemantics() throws {
    let torrent = try Self.makeTorrent(
      id: Self.canonicalID(1),
      name: "Alpha",
      peersConnected: 7
    )
    let initial = FleetTorrentSummary(torrent: torrent)
    #expect(initial.peersConnected == 7)

    let keptOmitted = initial.updatingRates(rateDownload: 200, rateUpload: 10)
    #expect(keptOmitted.peersConnected == 7)

    let keptLiteralNil = initial.updatingRates(
      rateDownload: 250,
      rateUpload: 20,
      peersConnected: nil
    )
    #expect(keptLiteralNil.peersConnected == 7)

    let cleared = initial.updatingRates(
      rateDownload: 300,
      rateUpload: 30,
      peersConnected: .some(nil)
    )
    #expect(cleared.peersConnected == nil)

    let clamped = cleared.updatingRates(
      rateDownload: 350,
      rateUpload: 35,
      peersConnected: .some(-4)
    )
    #expect(clamped.peersConnected == 0)

    let restored = cleared.updatingRates(
      rateDownload: 400,
      rateUpload: 40,
      peersConnected: .some(3)
    )
    #expect(restored.peersConnected == 3)
  }

  @Test("Dataset patch reports change only when peer evidence transitions")
  func datasetApplyRatePatchesPeerTransitions() throws {
    let profileID = UUID()
    let idA = Self.canonicalID(1)
    let torrentA = try Self.makeTorrent(id: idA, name: "Alpha", peersConnected: 7)
    var dataset = try Self.makeDataset(
      profileID: profileID,
      profileName: "Active",
      generation: 1,
      torrents: [torrentA]
    )
    let rowID = FleetRowID(serverID: profileID, connectionGeneration: 1, torrentID: idA)

    let untouched = dataset.applyRatePatchesWithActivity([
      FleetBrowserRatePatch(rowID: rowID, rateDownload: 100, rateUpload: 0)
    ])
    #expect(untouched.changedIDs.isEmpty)
    #expect(dataset.rows.first?.summary.peersConnected == 7)

    let explicitClear = dataset.applyRatePatchesWithActivity([
      FleetBrowserRatePatch(
        rowID: rowID,
        rateDownload: 100,
        rateUpload: 0,
        peersConnected: .some(nil)
      )
    ])
    #expect(explicitClear.changedIDs == [rowID])
    #expect(dataset.rows.first?.summary.peersConnected == nil)

    let redundantClear = dataset.applyRatePatchesWithActivity([
      FleetBrowserRatePatch(
        rowID: rowID,
        rateDownload: 100,
        rateUpload: 0,
        peersConnected: .some(nil)
      )
    ])
    #expect(redundantClear.changedIDs.isEmpty)
    #expect(dataset.rows.first?.summary.peersConnected == nil)

    let restored = dataset.applyRatePatchesWithActivity([
      FleetBrowserRatePatch(
        rowID: rowID,
        rateDownload: 100,
        rateUpload: 0,
        peersConnected: .some(3)
      )
    ])
    #expect(restored.changedIDs == [rowID])
    #expect(dataset.rows.first?.summary.peersConnected == 3)
  }

  @Test("AppState patch transitions known to unknown to known with sorting and display marker")
  @MainActor
  func knownUnknownKnownPeerCountLifecycle() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue632.lifecycle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let idA = Self.canonicalID(1)
    let idB = Self.canonicalID(2)
    let idC = Self.canonicalID(3)
    let initialTorrents = [
      try Self.makeTorrent(id: idA, name: "Alpha", peersConnected: 7),
      try Self.makeTorrent(id: idB, name: "Beta", peersConnected: 5),
      try Self.makeTorrent(id: idC, name: "Gamma", peersConnected: 1),
    ]
    state.torrents = initialTorrents

    let now = Date()
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: initialTorrents,
      now: now
    )
    let coordinator = FleetBrowserCoordinator()
    var filter = FleetBrowserFilter.defaultFilter
    filter.sortColumn = .peers
    filter.sortAscending = false
    let initialRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    await coordinator.rebuild(
      key: key,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, initialRows, nil) }
    )

    // Initial known state: Alpha(7), Beta(5), Gamma(1).
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])
    let initialAlpha = try #require(coordinator.rows.first)
    #expect(initialAlpha.summary.peersConnected == 7)
    #expect(FleetBrowserTableView.peerCountDisplayText(initialAlpha.summary.peersConnected) == "7")

    // Transition Alpha from known (7) to unknown (daemon stopped reporting peersConnected).
    let alphaUnknown = try Self.makeTorrent(id: idA, name: "Alpha", peersConnected: nil)
    #expect(!alphaUnknown.hasPeerCountEvidence)
    state.torrents = [alphaUnknown, initialTorrents[1], initialTorrents[2]]

    let unknownPatches = state.makeActiveFleetRatePatches(for: [idA])
    #expect(unknownPatches.count == 1)
    #expect(unknownPatches[0].peersConnected == .some(nil))

    coordinator.applyRatePatches(unknownPatches, filter: filter, freezeSortOrder: false)

    // Unknown peer count sorts last in both descending and ascending order.
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Gamma", "Alpha"])
    let clearedAlpha = try #require(coordinator.rows.first { $0.summary.id == idA })
    #expect(clearedAlpha.summary.peersConnected == nil)
    #expect(FleetBrowserTableView.peerCountDisplayText(clearedAlpha.summary.peersConnected) == "—")

    filter.sortAscending = true
    await coordinator.refilter(filter: filter, debounceNanoseconds: 0)
    #expect(coordinator.rows.map(\.summary.name) == ["Gamma", "Beta", "Alpha"])

    // Transition Alpha back from unknown (nil) to known (3).
    let alphaRestored = try Self.makeTorrent(id: idA, name: "Alpha", peersConnected: 3)
    #expect(alphaRestored.hasPeerCountEvidence)
    state.torrents = [alphaRestored, initialTorrents[1], initialTorrents[2]]

    let restoredPatches = state.makeActiveFleetRatePatches(for: [idA])
    coordinator.applyRatePatches(restoredPatches, filter: filter, freezeSortOrder: false)

    // Ascending: Gamma(1), Alpha(3), Beta(5).
    #expect(coordinator.rows.map(\.summary.name) == ["Gamma", "Alpha", "Beta"])
    let restoredAlpha = try #require(coordinator.rows.first { $0.summary.id == idA })
    #expect(restoredAlpha.summary.peersConnected == 3)
    #expect(FleetBrowserTableView.peerCountDisplayText(restoredAlpha.summary.peersConnected) == "3")

    filter.sortAscending = false
    await coordinator.refilter(filter: filter, debounceNanoseconds: 0)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha", "Gamma"])
  }

  @Test("Pending rebuild patch merge preserves untouched peer counts and applies explicit clears")
  @MainActor
  func pendingBuildMergesDoubleOptionalPeerPatches() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue632.merge")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let idA = Self.canonicalID(1)
    let idB = Self.canonicalID(2)
    let torrents = [
      try Self.makeTorrent(id: idA, name: "Alpha", peersConnected: 7),
      try Self.makeTorrent(id: idB, name: "Beta", peersConnected: 9),
    ]
    state.torrents = torrents

    let now = Date()
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter.defaultFilter
    let initialRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let gate = AsyncTestGate()

    let rebuildTask = Task { @MainActor in
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, initialRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    let rowA = FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA)
    let rowB = FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idB)

    // Row A: known 7 -> explicit clear (.some(nil)) must win after rebuild finishes.
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: rowA,
          rateDownload: 200,
          rateUpload: 0,
          peersConnected: .some(nil)
        )
      ],
      filter: filter,
      freezeSortOrder: false
    )
    // Row B: two untouched patches (nil + nil) must NOT promote to .some(nil) and wipe 9.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: rowB, rateDownload: 300, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: rowB, rateDownload: 400, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )

    await gate.open()
    await rebuildTask.value

    let finalA = try #require(coordinator.rows.first { $0.summary.id == idA })
    let finalB = try #require(coordinator.rows.first { $0.summary.id == idB })
    #expect(finalA.summary.peersConnected == nil)
    #expect(finalA.summary.rateDownload == 200)
    #expect(finalB.summary.peersConnected == 9)
    #expect(finalB.summary.rateDownload == 400)
  }

  private actor AsyncTestGate {
    private var isEntered = false
    private var isOpen = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
      if !isEntered {
        isEntered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
      }
      if isOpen { return }
      await withCheckedContinuation { continuation in
        openWaiters.append(continuation)
      }
    }

    func waitUntilEntered() async {
      if isEntered { return }
      await withCheckedContinuation { continuation in
        enterWaiters.append(continuation)
      }
    }

    func open() {
      isOpen = true
      let waiters = openWaiters
      openWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
    }
  }
}
