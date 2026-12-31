import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #337 Cross-Server Fleet Browser App Integration")
struct Issue337FleetBrowserAppTests {
  @Test("AppState bumps connection generation on A -> B -> A edits and rejects stale updates")
  @MainActor
  func connectionGenerationMonotonicAndStaleRejection() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.gen")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let active = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let remote = ServerProfile(
      id: UUID(),
      name: "Remote",
      host: "10.0.0.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let state = AppState(
      profiles: [active, remote],
      selectedProfileID: active.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let gen1 = state.fleetConnectionGeneration(for: remote.id)
    #expect(gen1 == 1)

    var editedB = remote
    editedB.host = "10.0.0.20"
    _ = state.updateProfile(editedB)
    let gen2 = state.fleetConnectionGeneration(for: remote.id)
    #expect(gen2 > gen1)

    // Returning to endpoint A must yield a brand-new generation, not reuse gen1.
    var editedBackToA = editedB
    editedBackToA.host = "10.0.0.10"
    _ = state.updateProfile(editedBackToA)
    let gen3 = state.fleetConnectionGeneration(for: remote.id)
    #expect(gen3 > gen2)

    // Never implicitly enables monitoring for opt-out profiles.
    let optOut = ServerProfile(
      name: "OptOut",
      host: "10.0.0.30",
      port: 9091,
      fleetMonitoringEnabled: false
    )
    state.addProfile(optOut)
    let buildInput = state.makeFleetBrowserBuildInput(now: Date())
    let optOutInput = buildInput.otherServerInputs.first { $0.snapshot.id == optOut.id }
    #expect(optOutInput?.availability == .unmonitored)
    #expect(
      state.profiles.first { $0.id == optOut.id }?.fleetMonitoringEnabled == false
    )
  }

  @Test(
    "openFleetBrowserRow opens on owning server and rejects stale connection or reused fallback")
  @MainActor
  func openFleetBrowserRowSafety() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.open")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let serverA = ServerProfile(name: "A", host: "127.0.0.1", port: 9091)
    let serverB = ServerProfile(
      name: "B",
      host: "10.0.0.2",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let hash = TorrentID("cccccccccccccccccccccccccccccccccccccccc")
    let validGen = state.fleetConnectionGeneration(for: serverB.id)
    let validRow = FleetBrowserRow(
      id: FleetRowID(serverID: serverB.id, connectionGeneration: validGen, torrentID: hash),
      serverID: serverB.id,
      serverName: serverB.name,
      serverEngine: serverB.engine,
      serverAvailability: .live,
      connectionToken: serverB.fleetConnectionToken,
      connectionGeneration: validGen,
      summary: FleetTorrentSummary(
        id: hash,
        name: "Remote Release",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1000,
        rateDownload: 0,
        rateUpload: 50,
        hasError: false
      ),
      hitAndRunState: .unknown,
      sameHashServerCount: 1
    )

    // Stale generation row must NOT switch servers.
    let staleRow = FleetBrowserRow(
      id: FleetRowID(serverID: serverB.id, connectionGeneration: validGen + 99, torrentID: hash),
      serverID: serverB.id,
      serverName: serverB.name,
      serverEngine: serverB.engine,
      serverAvailability: .live,
      connectionToken: serverB.fleetConnectionToken,
      connectionGeneration: validGen + 99,
      summary: validRow.summary,
      hitAndRunState: .unknown,
      sameHashServerCount: 1
    )
    state.openFleetOverview(tab: .torrents)
    state.openFleetBrowserRow(staleRow)
    #expect(state.selectedProfileID == serverA.id)
    #expect(state.actionNotice?.style == .info)

    // Valid row switches to serverB and schedules deferred jump with token + generation.
    state.openFleetBrowserRow(validRow, openInspector: true)
    #expect(state.selectedProfileID == serverB.id)
    #expect(!state.isFleetOverviewActive)
    #expect(state.pendingJumpTarget?.profileID == serverB.id)
    #expect(state.pendingJumpTarget?.expectedConnectionGeneration == validGen)
    #expect(state.pendingJumpTarget?.expectedConnectionToken == serverB.fleetConnectionToken)
  }

  @Test(
    "FleetBrowserCoordinator keeps selection stable on rate patches and drops on fallback rename")
  @MainActor
  func coordinatorSelectionStability() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.coord")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let coordinator = FleetBrowserCoordinator()
    let now = Date()
    let hash = TorrentID("dddddddddddddddddddddddddddddddddddddddd")
    let fallbackID = TorrentID.fallback(transmissionID: 42)
    let key = FleetBrowserDatasetKey.current(in: state, now: now)

    func makeDataset(fallbackName: String, generation: UInt64, downSpeed: Int64)
      -> FleetBrowserDataset?
    {
      let snap = FleetServerSnapshot(
        id: server.id,
        profileName: server.name,
        displayAddress: server.displayAddress,
        isSelected: true,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: downSpeed,
        uploadSpeed: 0,
        activeTorrentCount: 2,
        totalTorrentCount: 2,
        errorTorrentCount: 0,
        isPTSafe: true,
        lastUpdatedAt: now,
        connectionGeneration: generation,
        torrentSummaries: [
          FleetTorrentSummary(
            id: hash,
            name: "Canonical Movie",
            status: .download,
            percentDone: 0.4,
            totalSize: 5000,
            rateDownload: downSpeed,
            rateUpload: 0,
            hasError: false
          ),
          FleetTorrentSummary(
            id: fallbackID,
            name: fallbackName,
            status: .seed,
            percentDone: 1.0,
            totalSize: 2000,
            rateDownload: 0,
            rateUpload: 100,
            hasError: false,
            transmissionID: 42
          ),
        ]
      )
      return FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: snap,
          connectionToken: server.fleetConnectionToken,
          connectionGeneration: generation,
          availability: .live
        )
      ])
    }

    let ds1 = try #require(makeDataset(fallbackName: "Task One", generation: 1, downSpeed: 100))
    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: .defaultFilter,
      runner: { _, filter in
        guard let filtered = FleetBrowserEngine.filterAndSort(dataset: ds1, filter: filter) else {
          return nil
        }
        return (ds1, filtered, nil)
      }
    )

    let hashRowID = try #require(coordinator.rows.first { $0.summary.id == hash }?.id)
    let fallbackRowID = try #require(coordinator.rows.first { $0.summary.id == fallbackID }?.id)
    coordinator.selection = [hashRowID, fallbackRowID]

    // Speed-only patch preserves both selections identically.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: hashRowID, rateDownload: 9999, rateUpload: 500)],
      filter: .defaultFilter,
      freezeSortOrder: true
    )
    #expect(coordinator.selection == [hashRowID, fallbackRowID])
    #expect(coordinator.row(for: hashRowID)?.summary.rateDownload == 9999)

    // Reusing fallback numeric ID 42 for a different task drops only the fallback selection.
    let ds2 = try #require(makeDataset(fallbackName: "Task Two", generation: 1, downSpeed: 9999))
    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: .defaultFilter,
      runner: { _, filter in
        guard let filtered = FleetBrowserEngine.filterAndSort(dataset: ds2, filter: filter) else {
          return nil
        }
        return (ds2, filtered, nil)
      }
    )
    #expect(coordinator.selection == [hashRowID])
  }

  @Test("AccessibilityFormatter localizes availability, H&R, and row summaries")
  func accessibilityLabelsAcrossLocales() {
    let row = FleetBrowserRow(
      id: FleetRowID(
        serverID: UUID(),
        connectionGeneration: 1,
        torrentID: TorrentID("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")
      ),
      serverID: UUID(),
      serverName: "NAS",
      serverEngine: .qbittorrent,
      serverAvailability: .stale,
      connectionToken: "tok",
      connectionGeneration: 1,
      summary: FleetTorrentSummary(
        id: TorrentID("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"),
        name: "Archive",
        status: .seed,
        percentDone: 1.0,
        totalSize: 4096,
        rateDownload: 0,
        rateUpload: 120,
        hasError: false
      ),
      hitAndRunState: .unknown,
      sameHashServerCount: 2
    )

    L10n.withLanguageMode(.english) {
      #expect(AccessibilityFormatter.fleetAvailabilityLabel(.stale) == "Stale")
      #expect(AccessibilityFormatter.fleetAvailabilityLabel(.unmonitored) == "Monitoring Off")
      #expect(AccessibilityFormatter.fleetHitAndRunLabel(.unknown) == "Unknown")
      let label = AccessibilityFormatter.fleetBrowserRowLabel(row: row)
      #expect(label.contains("Archive"))
      #expect(label.contains("NAS"))
      #expect(label.contains("Stale"))
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(!AccessibilityFormatter.fleetAvailabilityLabel(.stale).isEmpty)
      #expect(!AccessibilityFormatter.fleetHitAndRunLabel(.protected).isEmpty)
      #expect(AccessibilityFormatter.fleetBrowserRowValue(row: row).contains("H&R"))
    }
  }

  @Test("applyBackgroundFleetSnapshotUpdate rejects pre-edit A -> B -> A updates")
  @MainActor
  func rejectsPreEditRoundTripUpdates() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.aba")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let active = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let remote = ServerProfile(
      id: UUID(),
      name: "Remote",
      host: "10.0.0.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let tokenA = remote.fleetConnectionToken

    let state = AppState(
      profiles: [active, remote],
      selectedProfileID: active.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let initialSnap = FleetServerSnapshot(
      id: remote.id,
      profileName: remote.name,
      displayAddress: remote.displayAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 100,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: Date(),
      connectionGeneration: 1
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(
      FleetSnapshotUpdate(
        sequence: 1,
        connectionToken: tokenA,
        connectionGeneration: 1,
        snapshot: initialSnap
      )
    )
    #expect(state.backgroundFleetSnapshots[remote.id]?.downloadSpeed == 100)

    // Edit A -> B -> A without running reconcile in between.
    var editedB = remote
    editedB.host = "10.0.0.20"
    _ = state.updateProfile(editedB)
    var editedA = editedB
    editedA.host = "10.0.0.10"
    _ = state.updateProfile(editedA)
    #expect(state.pendingFleetResetProfileIDs.contains(remote.id))

    // Late response from original A (matching tokenA, higher seq, older generation 1) rejected.
    let staleSnap = FleetServerSnapshot(
      id: remote.id,
      profileName: remote.name,
      displayAddress: remote.displayAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 9999,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: Date(),
      connectionGeneration: 1
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(
      FleetSnapshotUpdate(
        sequence: 2,
        connectionToken: tokenA,
        connectionGeneration: 1,
        snapshot: staleSnap
      )
    )
    #expect(state.backgroundFleetSnapshots[remote.id] == nil)

    // Fresh response after reset (generation 2) is accepted.
    let freshSnap = FleetServerSnapshot(
      id: remote.id,
      profileName: remote.name,
      displayAddress: remote.displayAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 500,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: Date(),
      connectionGeneration: 2
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(
      FleetSnapshotUpdate(
        sequence: 3,
        connectionToken: tokenA,
        connectionGeneration: 2,
        snapshot: freshSnap
      )
    )
    #expect(state.backgroundFleetSnapshots[remote.id]?.downloadSpeed == 500)
  }

  @Test("consumePendingJumpTargetIfReady rejects reused fallback ID when name changed")
  @MainActor
  func deferredJumpRejectsReusedFallbackTaskName() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.fallbackjump")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let active = ServerProfile(name: "Active", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [active],
      selectedProfileID: active.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let fallbackID = TorrentID.fallback(transmissionID: 9)
    let gen = state.fleetConnectionGeneration(for: active.id)
    let newTask = Torrent(
      id: fallbackID,
      transmissionID: 9,
      name: "Completely New Task",
      status: .download,
      percentDone: 0.1,
      totalSize: 1000,
      leftUntilDone: 900,
      rateDownload: 10,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 100,
      eta: 90,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 0,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: []
    )
    state.applyDeltaTorrentsForTesting([newTask], changedTorrents: [newTask])
    state.hasCompletedFullTorrentSync = true
    state.pendingJumpTarget = PendingFleetJumpTarget(
      profileID: active.id,
      torrentID: fallbackID,
      openInspector: true,
      expectedConnectionToken: active.fleetConnectionToken,
      expectedConnectionGeneration: gen,
      expectedFallbackName: "Old Task"
    )
    state.consumePendingJumpTargetIfReady()
    #expect(state.selectedTorrentIDs.isEmpty)
    #expect(!state.isInspectorPresented)
    #expect(state.actionNotice?.style == .info)
  }

  @Test("Editing tracker profile in place bumps trackerProfilesRevision and dataset key")
  @MainActor
  func trackerProfileEditInvalidatesDatasetKey() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.trackerrev")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = TrackerProfile(
      displayName: "Alpha",
      hostRules: [TrackerHostRule(host: "alpha.example")]
    )
    state.trackerProfiles = [profile]
    let now = Date()
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)

    var updated = profile
    updated.hostRules = [TrackerHostRule(host: "beta.example")]
    state.trackerProfiles = [updated]
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now)

    #expect(key1 != key2)
    #expect(key2.trackerProfilesRevision > key1.trackerProfilesRevision)
  }

  @Test(
    "Coordinator keeps rows consistent across overlapping rebuild/refilter and filters selection")
  @MainActor
  func coordinatorRaceAndVisibleSelection() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let now = Date()
    let hashA = TorrentID("1111111111111111111111111111111111111111")
    let hashB = TorrentID("2222222222222222222222222222222222222222")
    let ds = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: server.id,
            profileName: server.name,
            displayAddress: server.displayAddress,
            isSelected: true,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: 2,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            connectionGeneration: 1,
            torrentSummaries: [
              FleetTorrentSummary(
                id: hashA,
                name: "Alpha",
                status: .seed,
                percentDone: 1.0,
                totalSize: 100,
                rateDownload: 0,
                rateUpload: 0,
                hasError: false
              ),
              FleetTorrentSummary(
                id: hashB,
                name: "Beta",
                status: .seed,
                percentDone: 1.0,
                totalSize: 200,
                rateDownload: 0,
                rateUpload: 0,
                hasError: false
              ),
            ]
          ),
          connectionToken: server.fleetConnectionToken,
          connectionGeneration: 1,
          availability: .live
        )
      ])
    )

    let coordinator = FleetBrowserCoordinator()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    var latestFilter = FleetBrowserFilter.defaultFilter
    let rebuildGate = AsyncGate()

    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { latestFilter },
        runner: { _, filter in
          await rebuildGate.wait()
          return (
            ds,
            FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [],
            nil
          )
        }
      )
    }

    await rebuildGate.waitUntilEntered()
    // Start a refilter while rebuild is in flight.
    latestFilter = FleetBrowserFilter(query: "Beta")
    let refilterTask = Task {
      await coordinator.refilter(filter: latestFilter, debounceNanoseconds: 0)
    }
    try await Task.sleep(for: .milliseconds(20))
    await rebuildGate.open()
    await rebuildTask.value
    await refilterTask.value

    // Rebuild must honor the newer "Beta" filter instead of overwriting with defaultFilter.
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])

    // Selecting a hidden row ID must not appear in visibleSelectedRows.
    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    coordinator.selection = [alphaID, betaID]
    #expect(coordinator.visibleSelectedRows.map(\.summary.name) == ["Beta"])
    #expect(coordinator.visibleRow(for: alphaID) == nil)
    #expect(coordinator.visibleRow(for: betaID)?.summary.name == "Beta")
  }

  @Test("refilter capturing stale dataset during rebuild is discarded after rebuild commits")
  @MainActor
  func refilterFromStaleDatasetDiscardedAfterRebuild() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue337.stalerefilter")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let now = Date()
    let hashA = TorrentID("3333333333333333333333333333333333333333")

    func makeDataset(generation: UInt64, name: String) -> FleetBrowserDataset? {
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: server.id,
            profileName: server.name,
            displayAddress: server.displayAddress,
            isSelected: true,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: 1,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            connectionGeneration: generation,
            torrentSummaries: [
              FleetTorrentSummary(
                id: hashA,
                name: name,
                status: .seed,
                percentDone: 1.0,
                totalSize: 100,
                rateDownload: 0,
                rateUpload: 0,
                hasError: false
              )
            ]
          ),
          connectionToken: server.fleetConnectionToken,
          connectionGeneration: generation,
          availability: .live
        )
      ])
    }

    let ds1 = try #require(makeDataset(generation: 1, name: "Beta-OldGen"))
    let ds2 = try #require(makeDataset(generation: 2, name: "Beta-NewGen"))
    let coordinator = FleetBrowserCoordinator()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)

    // Seed coordinator with ds1.
    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: .defaultFilter,
      runner: { _, filter in
        (ds1, FleetBrowserEngine.filterAndSort(dataset: ds1, filter: filter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.connectionGeneration) == [1])

    let rebuildGate = AsyncGate()
    let refilterGate = AsyncGate()
    var activeFilter = FleetBrowserFilter.defaultFilter

    // Start rebuild to ds2 and pause it while in flight.
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { activeFilter },
        runner: { _, filter in
          await rebuildGate.wait()
          return (ds2, FleetBrowserEngine.filterAndSort(dataset: ds2, filter: filter) ?? [], nil)
        }
      )
    }
    await rebuildGate.waitUntilEntered()

    // Start refilter while rebuild is suspended; refilter captures ds1 (stale version).
    activeFilter = FleetBrowserFilter(query: "Beta")
    let refilterTask = Task {
      await coordinator.refilter(
        filter: activeFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, filter in
          await refilterGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: filter)
        }
      )
    }
    await refilterGate.waitUntilEntered()

    // Complete rebuild first (commits ds2 and bumps committedDatasetVersion).
    await rebuildGate.open()
    await rebuildTask.value
    #expect(coordinator.rows.map(\.connectionGeneration) == [2])
    #expect(coordinator.rows.map(\.summary.name) == ["Beta-NewGen"])

    // Now allow the stale refilter (built from ds1) to finish — it must be discarded.
    await refilterGate.open()
    await refilterTask.value
    #expect(coordinator.rows.map(\.connectionGeneration) == [2])
    #expect(coordinator.rows.map(\.summary.name) == ["Beta-NewGen"])
  }

  @Test(
    "Issue #525: first build applies filter changed via currentFilter without refilter call")
  @MainActor
  func firstBuildAppliesCurrentFilterChangeWithoutRefilter() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue525.currentfilter")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, server, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha Release",
      betaName: "Beta Release"
    )
    let now = Date()
    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha Release" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta Release" }?.id)

    let coordinator = FleetBrowserCoordinator()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let rebuildGate = AsyncGate()
    let filterCalls = FilterCallRecorder()
    var liveFilter = FleetBrowserFilter.defaultFilter

    // Pre-select both rows to assert selection actions only see filtered visible rows.
    coordinator.selection = [alphaID, betaID]

    #expect(coordinator.lastDatasetKey == nil)
    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { liveFilter },
        runner: { _, filter in
          await rebuildGate.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        },
        filterRunner: { dataset, filter in
          await filterCalls.record(filter)
          return FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
        }
      )
    }

    await rebuildGate.waitUntilEntered()
    // Simulate typing into the search bar during the first build without calling refilter().
    liveFilter = FleetBrowserFilter(query: "Beta")
    await rebuildGate.open()
    await rebuildTask.value

    #expect(coordinator.lastDatasetKey == key)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta Release"])
    #expect(coordinator.visibleSelectedRows.map(\.summary.name) == ["Beta Release"])
    #expect(coordinator.visibleRow(for: alphaID) == nil)
    #expect(coordinator.visibleRow(for: betaID)?.summary.name == "Beta Release")
    #expect(await filterCalls.queries() == ["Beta"])
    _ = server
  }

  @Test(
    "Issue #525: first build applies queued pending filter and skips redundant revert")
  @MainActor
  func firstBuildPendingFilterAndRevertSkip() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue525.pending")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha Release",
      betaName: "Beta Release"
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)

    // Case 1: recordPendingFilter applies when currentFilter is nil (matching early-exit path).
    let coordinator1 = FleetBrowserCoordinator()
    let gate1 = AsyncGate()
    let calls1 = FilterCallRecorder()
    let rebuild1 = Task {
      await coordinator1.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: nil,
        runner: { _, filter in
          await gate1.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        },
        filterRunner: { dataset, filter in
          await calls1.record(filter)
          return FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
        }
      )
    }
    await gate1.waitUntilEntered()
    coordinator1.recordPendingFilter(FleetBrowserFilter(query: "Alpha"))
    await gate1.open()
    await rebuild1.value

    #expect(coordinator1.rows.map(\.summary.name) == ["Alpha Release"])
    #expect(await calls1.queries() == ["Alpha"])

    // Case 2: changing filter and reverting back to default skips redundant refiltering.
    let coordinator2 = FleetBrowserCoordinator()
    let gate2 = AsyncGate()
    let calls2 = FilterCallRecorder()
    var liveFilter2 = FleetBrowserFilter.defaultFilter
    let rebuild2 = Task {
      await coordinator2.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { liveFilter2 },
        runner: { _, filter in
          await gate2.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        },
        filterRunner: { dataset, filter in
          await calls2.record(filter)
          return FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
        }
      )
    }
    await gate2.waitUntilEntered()
    liveFilter2 = FleetBrowserFilter(query: "Beta")
    coordinator2.recordPendingFilter(liveFilter2)
    liveFilter2 = .defaultFilter
    coordinator2.recordPendingFilter(liveFilter2)
    await gate2.open()
    await rebuild2.value

    #expect(coordinator2.rows.count == 2)
    #expect(await calls2.queries().isEmpty)
  }

  @Test("Issue #525: first build applies non-query filter change and handles nil filter result")
  @MainActor
  func firstBuildNonQueryFilterAndNilResult() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue525.nonquery")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Healthy",
      betaName: "Broken",
      betaHasError: true
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)

    // Non-query filter (errorsOnly) changed during first build.
    let coordinator1 = FleetBrowserCoordinator()
    let gate1 = AsyncGate()
    var liveFilter = FleetBrowserFilter.defaultFilter
    let rebuild1 = Task {
      await coordinator1.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { liveFilter },
        runner: { _, filter in
          await gate1.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        }
      )
    }
    await gate1.waitUntilEntered()
    liveFilter.errorsOnly = true
    await gate1.open()
    await rebuild1.value

    #expect(coordinator1.rows.map(\.summary.name) == ["Broken"])

    // Filter runner returning nil stops cleanly without looping.
    let coordinator2 = FleetBrowserCoordinator()
    let gate2 = AsyncGate()
    let nilCalls = FilterCallRecorder()
    var failingFilter = FleetBrowserFilter.defaultFilter
    let rebuild2 = Task {
      await coordinator2.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { failingFilter },
        runner: { _, filter in
          await gate2.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        },
        filterRunner: { _, filter in
          await nilCalls.record(filter)
          return nil
        }
      )
    }
    await gate2.waitUntilEntered()
    failingFilter = FleetBrowserFilter(query: "Broken")
    await gate2.open()
    await rebuild2.value

    #expect(coordinator2.lastDatasetKey == key)
    #expect(!coordinator2.isLoading)
    #expect(await nilCalls.queries() == ["Broken"])
  }

  @Test("Issue #525: rapid edits exceeding rebuild refilter cap still converge via catch-up")
  @MainActor
  func firstBuildRapidEditsConvergeAfterCap() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue525.rapid")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Beta-Old",
      betaName: "Beta-Final"
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let rebuildGate = AsyncGate()
    let stepGates = (0..<3).map { _ in AsyncGate() }
    let finalFilterDone = AsyncGate()
    let recorder = FilterCallRecorder()
    let sequence = ["B", "Be", "Bet", "Beta-Final"]
    var liveFilter = FleetBrowserFilter.defaultFilter

    let rebuildTask = Task {
      await coordinator.rebuild(
        key: key,
        makeInput: { state.makeFleetBrowserBuildInput(now: now) },
        filter: .defaultFilter,
        currentFilter: { liveFilter },
        runner: { _, filter in
          await rebuildGate.wait()
          return (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
        },
        filterRunner: { dataset, filter in
          let idx = await recorder.record(filter)
          if idx <= stepGates.count {
            await stepGates[idx - 1].wait()
          }
          let result = FleetBrowserEngine.filterAndSort(dataset: dataset, filter: filter)
          if idx == sequence.count {
            await finalFilterDone.open()
          }
          return result
        }
      )
    }

    await rebuildGate.waitUntilEntered()
    liveFilter = FleetBrowserFilter(query: sequence[0])
    let stepTask = Task { @MainActor in
      // Advance the live filter while each refilter attempt is paused so the 3-attempt cap is hit.
      for step in 1..<sequence.count {
        await stepGates[step - 1].waitUntilEntered()
        liveFilter = FleetBrowserFilter(query: sequence[step])
        await stepGates[step - 1].open()
      }
    }
    await rebuildGate.open()
    await rebuildTask.value
    await stepTask.value
    await finalFilterDone.wait()
    // Let the MainActor catch-up task commit after returning from filterRunner.
    let deadline = ContinuousClock.now + .seconds(2)
    while coordinator.rows.map(\.summary.name) != ["Beta-Final"],
      ContinuousClock.now < deadline
    {
      await Task.yield()
    }

    #expect(await recorder.queries() == sequence)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta-Final"])
  }

  @Test(
    "Issue #543: gated name-sorted refilter reconciles rate patch values without losing query")
  @MainActor
  func gatedNameRefilterPreservesRatePatchAndQuery() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue543.namepatch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha",
      betaName: "Beta",
      alphaRateDown: 10,
      alphaRateUp: 5,
      betaRateDown: 20,
      betaRateUp: 10,
      betaPercentDone: 0.5,
      betaPeersConnected: 3
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: .defaultFilter,
      runner: { _, filter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
      }
    )
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let filter = FleetBrowserFilter(query: "Beta", sortColumn: .name, sortAscending: true)
    let refilterGate = AsyncGate()

    let refilterTask = Task {
      await coordinator.refilter(
        filter: filter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, activeFilter in
          await refilterGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: activeFilter)
        }
      )
    }
    await refilterGate.waitUntilEntered()

    let patch = [
      FleetBrowserRatePatch(
        rowID: betaID,
        rateDownload: 900,
        rateUpload: 400,
        percentDone: 0.75,
        peersConnected: 12
      )
    ]
    coordinator.applyRatePatches(patch, filter: filter, freezeSortOrder: false)
    let patchCountAfterFirst = coordinator.ratePatchCountForTesting
    #expect(patchCountAfterFirst == 1)

    await refilterGate.open()
    await refilterTask.value

    // Query membership must apply AND fresh patched values must survive the delayed refilter.
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])
    let betaRow = try #require(coordinator.rows.first)
    #expect(betaRow.summary.rateDownload == 900)
    #expect(betaRow.summary.rateUpload == 400)
    #expect(betaRow.summary.percentDone == 0.75)
    #expect(betaRow.summary.peersConnected == 12)
    #expect(coordinator.filterCountForTesting == 1)

    // Repeating the identical patch is a no-op and preserves fresh row values.
    coordinator.applyRatePatches(patch, filter: filter, freezeSortOrder: false)
    #expect(coordinator.ratePatchCountForTesting == patchCountAfterFirst)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])
    let betaAfterRepeat = try #require(coordinator.rows.first)
    #expect(betaAfterRepeat.summary.rateDownload == 900)
    #expect(betaAfterRepeat.summary.rateUpload == 400)
    #expect(betaAfterRepeat.summary.percentDone == 0.75)
    #expect(betaAfterRepeat.summary.peersConnected == 12)
  }

  @Test(
    "Issue #543: gated Active-filter refilter keeps patched membership and values on small table")
  @MainActor
  func gatedActiveRefilterDoesNotRestoreStaleMembership() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue543.activepatch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha",
      betaName: "Beta",
      alphaRateDown: 0,
      alphaRateUp: 0,
      betaRateDown: 100,
      betaRateUp: 50,
      betaPercentDone: 0.4,
      betaPeersConnected: 5
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let activeFilter = FleetBrowserFilter(activity: .active, sortColumn: .name)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: activeFilter,
      runner: { _, filter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let refilterGate = AsyncGate()

    let refilterTask = Task {
      await coordinator.refilter(
        filter: activeFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, filter in
          await refilterGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: filter)
        }
      )
    }
    await refilterGate.waitUntilEntered()

    // Swap active membership: Alpha becomes active, Beta becomes idle.
    let swapPatches = [
      FleetBrowserRatePatch(
        rowID: alphaID,
        rateDownload: 500,
        rateUpload: 250,
        percentDone: 0.25,
        peersConnected: 8
      ),
      FleetBrowserRatePatch(
        rowID: betaID,
        rateDownload: 0,
        rateUpload: 0,
        percentDone: 0.4,
        peersConnected: 1
      ),
    ]
    coordinator.applyRatePatches(swapPatches, filter: activeFilter, freezeSortOrder: false)
    let patchCountAfterSwap = coordinator.ratePatchCountForTesting
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha"])

    await refilterGate.open()
    await refilterTask.value

    // Obsolete membership ("Beta") must NOT be restored; Alpha retains its patched values.
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha"])
    let alphaRow = try #require(coordinator.rows.first)
    #expect(alphaRow.summary.rateDownload == 500)
    #expect(alphaRow.summary.rateUpload == 250)
    #expect(alphaRow.summary.percentDone == 0.25)
    #expect(alphaRow.summary.peersConnected == 8)
    #expect(coordinator.visibleRow(for: betaID) == nil)
    #expect(coordinator.visibleRow(for: alphaID)?.summary.rateDownload == 500)

    // Repeating the same patches is a no-op and preserves membership and values.
    coordinator.applyRatePatches(swapPatches, filter: activeFilter, freezeSortOrder: false)
    #expect(coordinator.ratePatchCountForTesting == patchCountAfterSwap)
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha"])
    let alphaAfterRepeat = try #require(coordinator.rows.first)
    #expect(alphaAfterRepeat.summary.rateDownload == 500)
    #expect(alphaAfterRepeat.summary.rateUpload == 250)
    #expect(alphaAfterRepeat.summary.percentDone == 0.25)
    #expect(alphaAfterRepeat.summary.peersConnected == 8)
  }

  @Test("Issue #543: gated speed-sorted refilter keeps patched sort order and values")
  @MainActor
  func gatedVolatileSortRefilterKeepsPatchedOrder() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue543.sortpatch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha",
      betaName: "Beta",
      alphaRateDown: 100,
      betaRateDown: 200
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let sortFilter = FleetBrowserFilter(sortColumn: .downloadSpeed, sortAscending: false)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: sortFilter,
      runner: { _, filter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let refilterGate = AsyncGate()

    let refilterTask = Task {
      await coordinator.refilter(
        filter: sortFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, filter in
          await refilterGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: filter)
        }
      )
    }
    await refilterGate.waitUntilEntered()

    let patch = [FleetBrowserRatePatch(rowID: alphaID, rateDownload: 800, rateUpload: 100)]
    coordinator.applyRatePatches(patch, filter: sortFilter, freezeSortOrder: false)
    let patchCount = coordinator.ratePatchCountForTesting
    await refilterGate.open()
    await refilterTask.value

    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 800)
    #expect(coordinator.rows.first?.summary.rateUpload == 100)

    coordinator.applyRatePatches(patch, filter: sortFilter, freezeSortOrder: false)
    #expect(coordinator.ratePatchCountForTesting == patchCount)
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 800)
  }

  @Test(
    "Issue #543: rapid rate patches exceeding rerun cap still converge for small Active filter")
  @MainActor
  func rapidRatePatchesConvergeAfterCap() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue543.rapidcap")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, _, ds) = try makeTwoRowBrowserFixture(
      defaults: defaults,
      alphaName: "Alpha",
      betaName: "Beta",
      alphaRateDown: 100,
      betaRateDown: 0
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let activeFilter = FleetBrowserFilter(activity: .active, sortColumn: .name)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: activeFilter,
      runner: { _, filter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: filter) ?? [], nil)
      }
    )

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let stepGates = (0..<4).map { _ in AsyncGate() }
    let recorder = FilterCallRecorder()

    let refilterTask = Task {
      await coordinator.refilter(
        filter: activeFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, filter in
          let attempt = await recorder.record(filter)
          if attempt <= stepGates.count {
            await stepGates[attempt - 1].wait()
          }
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: filter)
        }
      )
    }

    // Apply four alternating patches (initial attempt + 3 reruns) to exhaust the cap.
    let finalPatches = [
      FleetBrowserRatePatch(rowID: alphaID, rateDownload: 0, rateUpload: 0),
      FleetBrowserRatePatch(rowID: betaID, rateDownload: 444, rateUpload: 222),
    ]
    for step in 0..<4 {
      await stepGates[step].waitUntilEntered()
      let alphaActive = step % 2 == 1
      let patches =
        step == 3
        ? finalPatches
        : [
          FleetBrowserRatePatch(
            rowID: alphaID, rateDownload: alphaActive ? 101 + Int64(step) : 0, rateUpload: 0),
          FleetBrowserRatePatch(
            rowID: betaID, rateDownload: alphaActive ? 0 : 200 + Int64(step), rateUpload: 0),
        ]
      coordinator.applyRatePatches(patches, filter: activeFilter, freezeSortOrder: false)
      await stepGates[step].open()
    }
    await refilterTask.value

    #expect(await recorder.queries().count == 4)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 444)
    #expect(coordinator.rows.first?.summary.rateUpload == 222)

    let patchCount = coordinator.ratePatchCountForTesting
    coordinator.applyRatePatches(finalPatches, filter: activeFilter, freezeSortOrder: false)
    #expect(coordinator.ratePatchCountForTesting == patchCount)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 444)
  }

  @Test(
    "Issue #544: Active filter preserves surviving row order on hover and resorts on exit")
  @MainActor
  func hoverFreezeActivePreservesSurvivingOrderAndResortsOnExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.active")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, ds) = try makeMultiRowBrowserFixture(
      defaults: defaults,
      entries: [
        ("Alpha", 300, 0),
        ("Beta", 200, 0),
        ("Gamma", 100, 0),
        ("Delta", 0, 0),
      ]
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let gammaID = try #require(ds.rows.first { $0.summary.name == "Gamma" }?.id)
    let deltaID = try #require(ds.rows.first { $0.summary.name == "Delta" }?.id)

    coordinator.setSortOrderFrozen(true, filter: filter)

    // Alpha and Beta swap speeds while still active; Gamma becomes inactive.
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(rowID: alphaID, rateDownload: 50, rateUpload: 0),
        FleetBrowserRatePatch(rowID: betaID, rateDownload: 400, rateUpload: 0),
        FleetBrowserRatePatch(rowID: gammaID, rateDownload: 0, rateUpload: 0),
      ],
      filter: filter,
      freezeSortOrder: true
    )

    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [50, 400])
    #expect(coordinator.visibleRow(for: gammaID) == nil)

    // Newly active row appends at the end so surviving rows stay put under the pointer.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: deltaID, rateDownload: 500, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: true
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Delta"])

    // Exiting hover applies the pending sort order even when no more patches arrive.
    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Delta", "Beta", "Alpha"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [500, 400, 50])
  }

  @Test("Issue #544: All filter freezes order during hover and resorts on exit without patches")
  @MainActor
  func hoverFreezeAllPreservesOrderAndResortsOnExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.all")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, ds) = try makeMultiRowBrowserFixture(
      defaults: defaults,
      entries: [
        ("Alpha", 300, 0),
        ("Beta", 200, 0),
        ("Gamma", 100, 0),
      ]
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let gammaID = try #require(ds.rows.first { $0.summary.name == "Gamma" }?.id)

    coordinator.setSortOrderFrozen(true, filter: filter)

    // Alpha and Beta exchange speeds; Gamma becomes inactive (but remains visible under All).
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(rowID: alphaID, rateDownload: 50, rateUpload: 0),
        FleetBrowserRatePatch(rowID: betaID, rateDownload: 400, rateUpload: 0),
        FleetBrowserRatePatch(rowID: gammaID, rateDownload: 0, rateUpload: 0),
      ],
      filter: filter,
      freezeSortOrder: true
    )

    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [50, 400, 0])

    // Exiting hover applies the pending sort order immediately with no new patches.
    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha", "Gamma"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [400, 50, 0])
  }

  @Test(
    "Issue #544: non-volatile Active name sort appends newly active row during hover and resorts")
  @MainActor
  func hoverFreezeActiveNameSortAppendsAndResortsOnExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.nameactive")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, ds) = try makeMultiRowBrowserFixture(
      defaults: defaults,
      entries: [
        ("Alpha", 0, 0),
        ("Beta", 200, 0),
        ("Gamma", 100, 0),
      ]
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(activity: .active, sortColumn: .name, sortAscending: true)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Gamma"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    coordinator.setSortOrderFrozen(true, filter: filter)
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: alphaID, rateDownload: 150, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: true
    )

    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Gamma", "Alpha"])

    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])
  }

  @Test(
    "Issue #544: gated refilter racing with patch during hover keeps surviving order until exit")
  @MainActor
  func hoverFreezeGatedRefilterPreservesOrderUntilExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.gatedhover")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, ds) = try makeMultiRowBrowserFixture(
      defaults: defaults,
      entries: [
        ("Alpha", 300, 0),
        ("Beta", 200, 0),
        ("Gamma", 100, 0),
      ]
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let gammaID = try #require(ds.rows.first { $0.summary.name == "Gamma" }?.id)

    coordinator.setSortOrderFrozen(true, filter: filter)
    let refilterGate = AsyncGate()
    let refilterTask = Task {
      await coordinator.refilter(
        filter: filter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, activeFilter in
          await refilterGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: activeFilter)
        }
      )
    }
    await refilterGate.waitUntilEntered()

    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(rowID: alphaID, rateDownload: 50, rateUpload: 0),
        FleetBrowserRatePatch(rowID: betaID, rateDownload: 400, rateUpload: 0),
        FleetBrowserRatePatch(rowID: gammaID, rateDownload: 0, rateUpload: 0),
      ],
      filter: filter,
      freezeSortOrder: true
    )
    await refilterGate.open()
    await refilterTask.value

    // Still hovered: surviving rows remain in frozen order with updated speeds.
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [50, 400])

    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [400, 50])
  }

  @Test("Issue #544: large dataset hover freeze preserves surviving order and resorts async")
  @MainActor
  func hoverFreezeLargeDatasetAsyncResortOnExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.large")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var entries: [(name: String, rateDown: Int64, rateUp: Int64)] = [
      ("Alpha", 30_000, 0),
      ("Beta", 20_000, 0),
      ("Gamma", 10_000, 0),
      ("Delta", 0, 0),
    ]
    entries.reserveCapacity(2_050)
    for index in 0..<2_046 {
      entries.append((String(format: "Idle-%04d", index), 0, 0))
    }

    let (state, ds) = try makeMultiRowBrowserFixture(defaults: defaults, entries: entries)
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .active,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let gammaID = try #require(ds.rows.first { $0.summary.name == "Gamma" }?.id)
    let deltaID = try #require(ds.rows.first { $0.summary.name == "Delta" }?.id)

    coordinator.setSortOrderFrozen(true, filter: filter)
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(rowID: alphaID, rateDownload: 5_000, rateUpload: 0),
        FleetBrowserRatePatch(rowID: betaID, rateDownload: 40_000, rateUpload: 0),
        FleetBrowserRatePatch(rowID: gammaID, rateDownload: 0, rateUpload: 0),
      ],
      filter: filter,
      freezeSortOrder: true
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [5_000, 40_000])

    // Newly active row triggers async filter and appends without reordering Alpha/Beta.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: deltaID, rateDownload: 50_000, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: true
    )
    let appendDeadline = ContinuousClock.now + .seconds(30)
    while coordinator.rows.count != 3, ContinuousClock.now < appendDeadline {
      await Task.yield()
    }
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Delta"])

    // Exiting hover applies pending sort asynchronously even with no more patches.
    coordinator.setSortOrderFrozen(false, filter: filter)
    let resortDeadline = ContinuousClock.now + .seconds(30)
    while coordinator.rows.map(\.summary.name) != ["Delta", "Beta", "Alpha"],
      ContinuousClock.now < resortDeadline
    {
      await Task.yield()
    }
    #expect(coordinator.rows.map(\.summary.name) == ["Delta", "Beta", "Alpha"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [50_000, 40_000, 5_000])
  }

  @Test(
    "Issue #544: large unfrozen Active name sort preserves membership across speed-only patch")
  @MainActor
  func largeUnfrozenActiveNameSortKeepsMembershipAfterSpeedPatch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.largename")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var entries: [(name: String, rateDown: Int64, rateUp: Int64)] = [
      ("Alpha", 10_000, 0),
      ("Beta", 20_000, 0),
      ("Delta", 0, 0),
    ]
    entries.reserveCapacity(2_050)
    for index in 0..<2_047 {
      entries.append((String(format: "Idle-%04d", index), 0, 0))
    }

    let (state, ds) = try makeMultiRowBrowserFixture(defaults: defaults, entries: entries)
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(activity: .active, sortColumn: .name, sortAscending: true)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])

    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)
    let deltaID = try #require(ds.rows.first { $0.summary.name == "Delta" }?.id)

    // Back-to-back on MainActor: membership add followed by speed-only patch before task runs.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: deltaID, rateDownload: 5_000, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: alphaID, rateDownload: 15_000, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )

    let addDeadline = ContinuousClock.now + .seconds(30)
    while coordinator.rows.map(\.summary.name) != ["Alpha", "Beta", "Delta"],
      ContinuousClock.now < addDeadline
    {
      await Task.yield()
    }
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Delta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 15_000)

    // Mirror case: membership removal followed by speed-only patch before task runs.
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: betaID, rateDownload: 0, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: alphaID, rateDownload: 18_000, rateUpload: 0)],
      filter: filter,
      freezeSortOrder: false
    )

    let removeDeadline = ContinuousClock.now + .seconds(30)
    while coordinator.rows.map(\.summary.name) != ["Alpha", "Delta"],
      ContinuousClock.now < removeDeadline
    {
      await Task.yield()
    }
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Delta"])
    #expect(coordinator.rows.first?.summary.rateDownload == 18_000)
  }

  @Test(
    "Issue #544: sort change cancelled by hover exit updates lastEvaluatedFilter for next sort")
  @MainActor
  func sortChangeCancelledByHoverExitUpdatesLastEvaluatedFilter() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.sortcancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let (state, ds) = try makeMultiRowBrowserFixture(
      defaults: defaults,
      entries: [
        ("Alpha", 300, 0),
        ("Beta", 200, 0),
      ]
    )
    let now = Date()
    let key = FleetBrowserDatasetKey.current(in: state, now: now)
    let coordinator = FleetBrowserCoordinator()
    let speedFilter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )
    let nameFilter = FleetBrowserFilter(activity: .all, sortColumn: .name, sortAscending: true)

    await coordinator.rebuild(
      key: key,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: speedFilter,
      runner: { _, activeFilter in
        (ds, FleetBrowserEngine.filterAndSort(dataset: ds, filter: activeFilter) ?? [], nil)
      }
    )
    let alphaID = try #require(ds.rows.first { $0.summary.name == "Alpha" }?.id)
    let betaID = try #require(ds.rows.first { $0.summary.name == "Beta" }?.id)

    coordinator.setSortOrderFrozen(true, filter: speedFilter)
    coordinator.applyRatePatches(
      [
        FleetBrowserRatePatch(rowID: alphaID, rateDownload: 50, rateUpload: 0),
        FleetBrowserRatePatch(rowID: betaID, rateDownload: 400, rateUpload: 0),
      ],
      filter: speedFilter,
      freezeSortOrder: true
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])

    // Start refilter to Name and pause it; hover exit supersedes it and commits Name ordering.
    let nameGate = AsyncGate()
    let nameTask = Task {
      await coordinator.refilter(
        filter: nameFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, activeFilter in
          await nameGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: activeFilter)
        }
      )
    }
    await nameGate.waitUntilEntered()
    coordinator.setSortOrderFrozen(false, filter: nameFilter)
    await nameGate.open()
    await nameTask.value
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta"])

    // Re-hover and explicitly switch back to Down Speed while a rate patch races with refilter.
    coordinator.setSortOrderFrozen(true, filter: nameFilter)
    let speedGate = AsyncGate()
    let speedTask = Task {
      await coordinator.refilter(
        filter: speedFilter,
        debounceNanoseconds: 0,
        runner: { capturedDataset, activeFilter in
          await speedGate.wait()
          return FleetBrowserEngine.filterAndSort(dataset: capturedDataset, filter: activeFilter)
        }
      )
    }
    await speedGate.waitUntilEntered()
    coordinator.applyRatePatches(
      [FleetBrowserRatePatch(rowID: alphaID, rateDownload: 60, rateUpload: 0)],
      filter: speedFilter,
      freezeSortOrder: true
    )
    await speedGate.open()
    await speedTask.value

    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [400, 60])
  }

  @Test("Issue #544: rebuild during hover preserves surviving row order and resorts on exit")
  @MainActor
  func rebuildDuringHoverPreservesOrderAndResortsOnExit() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue544.rebuildhover")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let now = Date()
    let ds1 = try makeBrowserDataset(
      server: server,
      now: now,
      entries: [
        ("Alpha", 300, 0),
        ("Beta", 200, 0),
        ("Gamma", 100, 0),
      ]
    )
    let ds2 = try makeBrowserDataset(
      server: server,
      now: now.addingTimeInterval(20),
      entries: [
        ("Alpha", 50, 0),
        ("Beta", 400, 0),
        ("Gamma", 0, 0),
      ]
    )
    let key1 = FleetBrowserDatasetKey.current(in: state, now: now)
    let key2 = FleetBrowserDatasetKey.current(in: state, now: now.addingTimeInterval(20))
    let coordinator = FleetBrowserCoordinator()
    let filter = FleetBrowserFilter(
      activity: .all,
      sortColumn: .downloadSpeed,
      sortAscending: false
    )

    await coordinator.rebuild(
      key: key1,
      makeInput: { state.makeFleetBrowserBuildInput(now: now) },
      filter: filter,
      runner: { _, activeFilter in
        (ds1, FleetBrowserEngine.filterAndSort(dataset: ds1, filter: activeFilter) ?? [], nil)
      }
    )
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])

    coordinator.setSortOrderFrozen(true, filter: filter)

    await coordinator.rebuild(
      key: key2,
      makeInput: { state.makeFleetBrowserBuildInput(now: now.addingTimeInterval(20)) },
      filter: filter,
      runner: { _, activeFilter in
        (ds2, FleetBrowserEngine.filterAndSort(dataset: ds2, filter: activeFilter) ?? [], nil)
      }
    )
    // Surviving order stays frozen with refreshed speeds from ds2.
    #expect(coordinator.rows.map(\.summary.name) == ["Alpha", "Beta", "Gamma"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [50, 400, 0])

    // Exiting hover applies the pending sort order without any additional patch or rebuild.
    coordinator.setSortOrderFrozen(false, filter: filter)
    #expect(coordinator.rows.map(\.summary.name) == ["Beta", "Alpha", "Gamma"])
    #expect(coordinator.rows.map(\.summary.rateDownload) == [400, 50, 0])
  }

  @MainActor
  private func makeMultiRowBrowserFixture(
    defaults: UserDefaults,
    entries: [(name: String, rateDown: Int64, rateUp: Int64)]
  ) throws -> (AppState, FleetBrowserDataset) {
    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let ds = try makeBrowserDataset(server: server, now: Date(), entries: entries)
    return (state, ds)
  }

  private func makeBrowserDataset(
    server: ServerProfile,
    now: Date,
    entries: [(name: String, rateDown: Int64, rateUp: Int64)]
  ) throws -> FleetBrowserDataset {
    let summaries = entries.enumerated().map { index, entry in
      let hash = TorrentID(String(format: "%040x", index + 1))
      return FleetTorrentSummary(
        id: hash,
        name: entry.name,
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000,
        rateDownload: entry.rateDown,
        rateUpload: entry.rateUp,
        hasError: false
      )
    }
    return try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: server.id,
            profileName: server.name,
            displayAddress: server.displayAddress,
            isSelected: true,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: summaries.count,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            connectionGeneration: 1,
            torrentSummaries: summaries
          ),
          connectionToken: server.fleetConnectionToken,
          connectionGeneration: 1,
          availability: .live
        )
      ])
    )
  }

  @MainActor
  private func makeTwoRowBrowserFixture(
    defaults: UserDefaults,
    alphaName: String,
    betaName: String,
    betaHasError: Bool = false,
    alphaRateDown: Int64 = 0,
    alphaRateUp: Int64 = 0,
    betaRateDown: Int64 = 0,
    betaRateUp: Int64 = 0,
    betaPercentDone: Double = 1.0,
    betaPeersConnected: Int? = nil
  ) throws -> (AppState, ServerProfile, FleetBrowserDataset) {
    let server = ServerProfile(name: "Main", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let now = Date()
    let hashA = TorrentID("4444444444444444444444444444444444444444")
    let hashB = TorrentID("5555555555555555555555555555555555555555")
    let ds = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: server.id,
            profileName: server.name,
            displayAddress: server.displayAddress,
            isSelected: true,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: 2,
            errorTorrentCount: betaHasError ? 1 : 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            connectionGeneration: 1,
            torrentSummaries: [
              FleetTorrentSummary(
                id: hashA,
                name: alphaName,
                status: .seed,
                percentDone: 1.0,
                totalSize: 100,
                rateDownload: alphaRateDown,
                rateUpload: alphaRateUp,
                hasError: false
              ),
              FleetTorrentSummary(
                id: hashB,
                name: betaName,
                status: .seed,
                percentDone: betaPercentDone,
                totalSize: 200,
                rateDownload: betaRateDown,
                rateUpload: betaRateUp,
                hasError: betaHasError,
                peersConnected: betaPeersConnected
              ),
            ]
          ),
          connectionToken: server.fleetConnectionToken,
          connectionGeneration: 1,
          availability: .live
        )
      ])
    )
    return (state, server, ds)
  }
}

private actor FilterCallRecorder {
  private var recorded: [FleetBrowserFilter] = []

  @discardableResult
  func record(_ filter: FleetBrowserFilter) -> Int {
    recorded.append(filter)
    return recorded.count
  }

  func queries() -> [String] {
    recorded.map(\.query)
  }
}

private actor AsyncGate {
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
