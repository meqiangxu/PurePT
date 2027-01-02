import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #614 Fleet Rebuild Rate Patch Preservation")
struct Issue614FleetRebuildRatePatchTests {
  private static func canonicalID(_ index: Int) -> TorrentID {
    TorrentID(String(format: "%040x", index))
  }

  private static func makeTorrent(
    id: TorrentID,
    name: String,
    rateDownload: Int64,
    rateUpload: Int64 = 0,
    percentDone: Double = 0.5,
    peersConnected: Int = 4
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: nil,
      name: name,
      status: .download,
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

  @Test("Initial gated build merges 0 to positive patch and reconciles active sort")
  @MainActor
  func initialBuildPreservesRatePatch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.initial")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let initialRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()

    let rebuildTask = Task {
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
    #expect(coordinator.lastDatasetKey == nil)
    #expect(coordinator.isLoading)

    let patch = FleetBrowserRatePatch(
      rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
      rateDownload: 10_000,
      rateUpload: 0
    )
    coordinator.applyRatePatches([patch], filter: filter, freezeSortOrder: false)

    await gate.open()
    await rebuildTask.value

    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])
    #expect(coordinator.rows.first?.summary.rateDownload == 10_000)
    #expect(coordinator.availabilityCounts.liveDownloadSpeed == 10_500)
    #expect(coordinator.ratePatchCountForTesting == 1)
  }

  @Test("Later gated rebuild preserves 0 to positive patch instead of reverting")
  @MainActor
  func laterRebuildPreservesRatePatch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.later")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now.addingTimeInterval(30))
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    await coordinator.rebuild(
      key: key1,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, snapshotRows, nil) }
    )
    #expect(coordinator.rows.map(\.summary.id) == [idB])

    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key2,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    #expect(coordinator.lastDatasetKey == key1)
    #expect(coordinator.isLoading)

    let patch = FleetBrowserRatePatch(
      rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
      rateDownload: 10_000,
      rateUpload: 0
    )
    coordinator.applyRatePatches([patch], filter: filter, freezeSortOrder: false)
    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])

    await gate.open()
    await rebuildTask.value

    #expect(coordinator.lastDatasetKey == key2)
    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])
    #expect(coordinator.rows.first?.summary.rateDownload == 10_000)
    #expect(coordinator.availabilityCounts.liveDownloadSpeed == 10_500)
  }

  @Test("Later rebuild with non-volatile sort refreshes patched rate values")
  @MainActor
  func laterRebuildRefreshesNonVolatileSortRates() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.name")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now.addingTimeInterval(30))
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .name,
      sortAscending: true
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    await coordinator.rebuild(
      key: key1,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, snapshotRows, nil) }
    )

    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key2,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    let patch = FleetBrowserRatePatch(
      rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
      rateDownload: 2_500,
      rateUpload: 0
    )
    coordinator.applyRatePatches([patch], filter: filter, freezeSortOrder: false)
    await gate.open()
    await rebuildTask.value

    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])
    #expect(coordinator.rows.first?.summary.rateDownload == 2_500)
    #expect(coordinator.availabilityCounts.liveDownloadSpeed == 3_000)
  }

  @Test("Patch from mismatched connection generation does not corrupt rebuilt row")
  @MainActor
  func mismatchedGenerationPatchIgnored() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.gen")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let idA = Self.canonicalID(1)
    let torrents = [Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0)]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: 2,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .name,
      sortAscending: true
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    let staleGenPatch = FleetBrowserRatePatch(
      rowID: FleetRowID(serverID: profile.id, connectionGeneration: 1, torrentID: idA),
      rateDownload: 99_999,
      rateUpload: 0
    )
    coordinator.applyRatePatches([staleGenPatch], filter: filter, freezeSortOrder: false)
    await gate.open()
    await rebuildTask.value

    #expect(coordinator.rows.first?.summary.rateDownload == 0)
    #expect(coordinator.ratePatchCountForTesting == 0)
  }

  @Test("Unconsumed patches drained via consumePendingRatePatches merge at commit")
  @MainActor
  func unconsumedPatchesDrainedAtCommit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.pull")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    var pending: [FleetBrowserRatePatch] = []
    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: filter,
        consumePendingRatePatches: {
          let drained = pending
          pending.removeAll()
          return drained
        },
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    pending = [
      FleetBrowserRatePatch(
        rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
        rateDownload: 8_000,
        rateUpload: 0
      )
    ]
    await gate.open()
    await rebuildTask.value

    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])
    #expect(coordinator.rows.first?.summary.rateDownload == 8_000)
    #expect(coordinator.availabilityCounts.liveDownloadSpeed == 8_500)
  }

  @Test("Multiple patches for one row merge optional progress and peer fields")
  @MainActor
  func multiplePatchesMergeOptionalFields() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.merge")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let idA = Self.canonicalID(1)
    let torrents = [Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0, percentDone: 0.2)]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(activity: .all, sortColumn: .name, sortAscending: true)
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    let rowID = FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA)
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: rowID,
          rateDownload: 1_000,
          rateUpload: 100,
          percentDone: 0.75,
          peersConnected: 12
        )
      ],
      filter: filter,
      freezeSortOrder: false
    )
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: rowID,
          rateDownload: 2_000,
          rateUpload: 200,
          percentDone: nil,
          peersConnected: nil
        )
      ],
      filter: filter,
      freezeSortOrder: false
    )
    await gate.open()
    await rebuildTask.value

    let updated = try #require(coordinator.rows.first)
    #expect(updated.summary.rateDownload == 2_000)
    #expect(updated.summary.rateUpload == 200)
    #expect(updated.summary.percentDone == 0.75)
    #expect(updated.summary.peersConnected == 12)
  }

  @Test("Hover-frozen rebuild preserves surviving order and appends newly active row")
  @MainActor
  func hoverFrozenRebuildMergesActivePatch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.frozen")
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
    let torrents = [
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
      Self.makeTorrent(id: idC, name: "Gamma", rateDownload: 300),
    ]
    state.torrents = torrents

    let now = Date()
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now.addingTimeInterval(30))
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    await coordinator.rebuild(
      key: key1,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, snapshotRows, nil) }
    )
    #expect(coordinator.rows.map(\.summary.id) == [idB, idC])

    coordinator.setSortOrderFrozen(true, filter: filter)
    let gate = Issue614BuildGate()
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key2,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
          rateDownload: 10_000,
          rateUpload: 0
        )
      ],
      filter: filter,
      freezeSortOrder: true
    )
    await gate.open()
    await rebuildTask.value

    #expect(coordinator.rows.map(\.summary.id) == [idB, idC, idA])
    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.id) == [idA, idB, idC])
  }

  @Test("Cancelled rebuild discards buffered rate patches before next build")
  @MainActor
  func cancelledRebuildDiscardsBufferedPatches() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let idA = Self.canonicalID(1)
    let torrents = [Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0)]
    state.torrents = torrents

    let now = Date()
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now.addingTimeInterval(30))
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(activity: .all, sortColumn: .name, sortAscending: true)
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    var firstIsCurrent = true
    let rebuild1 = Task {
      await coordinator.rebuild(
        key: key1,
        makeInput: { input },
        filter: filter,
        isCurrent: { firstIsCurrent },
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        }
      )
    }

    await gate.waitUntilEntered()
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
          rateDownload: 50_000,
          rateUpload: 0
        )
      ],
      filter: filter,
      freezeSortOrder: false
    )
    firstIsCurrent = false
    await gate.open()
    await rebuild1.value
    #expect(coordinator.lastDatasetKey == nil)

    await coordinator.rebuild(
      key: key2,
      makeInput: { input },
      filter: filter,
      runner: { _, _ in (dataset, snapshotRows, nil) }
    )
    #expect(coordinator.rows.first?.summary.rateDownload == 0)
  }

  @Test("Failed rate reconcile filterRunner keeps appliedFilter active rows and defers")
  @MainActor
  func failedRateReconcileSameFilterDefersAndReconciles() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.nilSame")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
    )

    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    let filterCounter = Issue614FilterCounter()
    let deferredDone = Issue614BuildGate()

    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: filter,
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        },
        filterRunner: { ds, requested in
          let call = await filterCounter.next()
          if call == 1 {
            return nil
          }
          let rows = FleetBrowserEngine.filterAndSort(dataset: ds, filter: requested)
          await deferredDone.open()
          return rows
        }
      )
    }

    await gate.waitUntilEntered()
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idA),
          rateDownload: 10_000,
          rateUpload: 0
        )
      ],
      filter: filter,
      freezeSortOrder: false
    )
    await gate.open()
    await rebuildTask.value

    await deferredDone.wait()
    await Self.waitUntil { coordinator.rows.map(\.summary.id) == [idA, idB] }

    #expect(coordinator.rows.map(\.summary.id) == [idA, idB])
    #expect(coordinator.rows.first?.summary.rateDownload == 10_000)
  }

  @Test("Failed rate reconcile with changed filter uses appliedFilter activity")
  @MainActor
  func failedRateReconcileChangedFilterUsesAppliedActivity() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue614.nilChanged")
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
      Self.makeTorrent(id: idA, name: "Alpha", rateDownload: 0),
      Self.makeTorrent(id: idB, name: "Beta", rateDownload: 500),
    ]
    state.torrents = torrents

    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let input = state.makeFleetBrowserBuildInput(now: now)
    let generation = input.activeConnectionGeneration
    let dataset = try Self.makeDataset(
      profileID: profile.id,
      profileName: profile.name,
      generation: generation,
      torrents: torrents,
      now: now
    )
    let initialFilter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let changedFilter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let snapshotRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: initialFilter)
    )

    var activeFilter = initialFilter
    let coordinator = FleetBrowserCoordinator()
    let gate = Issue614BuildGate()
    let deferredDone = Issue614BuildGate()
    let filterCounter = Issue614FilterCounter()

    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { input },
        filter: initialFilter,
        currentFilter: { activeFilter },
        runner: { _, _ in
          await gate.wait()
          return (dataset, snapshotRows, nil)
        },
        filterRunner: { ds, requested in
          let call = await filterCounter.next()
          if call == 1 {
            return nil
          }
          let rows = FleetBrowserEngine.filterAndSort(dataset: ds, filter: requested)
          await deferredDone.open()
          return rows
        }
      )
    }

    await gate.waitUntilEntered()
    activeFilter = changedFilter
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(
          rowID: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: idB),
          rateDownload: 1_500,
          rateUpload: 0
        )
      ],
      filter: initialFilter,
      freezeSortOrder: false
    )
    await gate.open()
    await rebuildTask.value

    await deferredDone.wait()
    await Self.waitUntil {
      coordinator.rows.map(\.summary.id) == [idB, idA]
        && coordinator.rows.first?.summary.rateDownload == 1_500
    }

    // Inactive idA must remain visible because appliedFilter.activity stayed .all.
    #expect(coordinator.rows.map(\.summary.id) == [idB, idA])
    #expect(coordinator.rows.first?.summary.rateDownload == 1_500)
  }

  @MainActor
  private static func waitUntil(
    maxAttempts: Int = 200,
    condition: () -> Bool
  ) async {
    for _ in 0..<maxAttempts {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

private actor Issue614FilterCounter {
  private var count = 0

  func next() -> Int {
    count += 1
    return count
  }
}

private actor Issue614BuildGate {
  private var entered = false
  private var opened = false
  private var enterWaiters: [CheckedContinuation<Void, Never>] = []
  private var openWaiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    entered = true
    for waiter in enterWaiters { waiter.resume() }
    enterWaiters.removeAll()
    if opened { return }
    await withCheckedContinuation { openWaiters.append($0) }
  }

  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { enterWaiters.append($0) }
  }

  func open() {
    opened = true
    for waiter in openWaiters { waiter.resume() }
    openWaiters.removeAll()
  }
}
