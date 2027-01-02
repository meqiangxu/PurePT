import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #576 combined-list async projection, caching, and freshness")
struct Issue576CombinedListPerformanceTests {
  private actor AsyncGate {
    private let entry = AsyncStream<Void>.makeStream()
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
      entry.continuation.finish()
      if released { return }
      await withCheckedContinuation { continuation in
        releaseWaiters.append(continuation)
      }
    }

    func waitUntilEntered(timeout: Duration = .seconds(5)) async throws {
      // A cancelled stream iterator lets the group exit even if the gate is never reached.
      let stream = entry.stream
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          var iterator = stream.makeAsyncIterator()
          _ = await iterator.next()
          try Task.checkCancellation()
        }
        group.addTask {
          try await Task.sleep(for: timeout)
          throw CancellationError()
        }
        _ = try await group.next()
        group.cancelAll()
      }
    }

    func release() {
      released = true
      for waiter in releaseWaiters {
        waiter.resume()
      }
      releaseWaiters.removeAll()
    }
  }

  private actor StubFleetBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private var profileValue: ServerProfile
    private var torrents: [Torrent]
    private var beforeReturn: (@Sendable () async -> Void)?

    init(profile: ServerProfile, torrents: [Torrent]) {
      self.engineKind = profile.engine
      self.profileValue = profile
      self.torrents = torrents
    }

    var currentProfile: ServerProfile { profileValue }
    var currentProfileEpoch: UInt64 { 1 }
    var sessionSyncState: BackendSessionSyncState {
      BackendSessionSyncState(
        sessionID: "session-\(profileValue.id.uuidString)",
        rotationCount: 0
      )
    }

    func updateProfile(_ newProfile: ServerProfile) { profileValue = newProfile }
    func clearSession() {}

    func setTorrents(_ next: [Torrent]) {
      torrents = next
    }

    func setBeforeReturn(_ hook: (@Sendable () async -> Void)?) {
      beforeReturn = hook
    }

    func getSession() async throws -> SessionConfig {
      try await getSession(timeout: 10)
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}

    func getSessionStats() async throws -> SessionStats {
      try await getSessionStats(timeout: 10)
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      if let beforeReturn {
        await beforeReturn()
      }
      return SessionStats(
        activeTorrentCount: torrents.filter(\.isActive).count,
        downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
        pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
        torrentCount: torrents.count,
        uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
      )
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      if let beforeReturn {
        await beforeReturn()
      }
      return torrents.map(FleetTorrentSummary.init(torrent:))
    }

    func portTest() async throws -> Bool { true }

    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 10_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if let ids {
        let idSet = Set(ids)
        return torrents.filter { idSet.contains($0.id) }
      }
      return torrents
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: torrents,
        removedIDs: [],
        sessionStats: try await getSessionStats()
      )
    }

    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      try await getRecentlyActiveTorrents()
    }

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0000000000000000000000000000000000000001"),
        transmissionID: 1,
        name: "Stub",
        hashString: "0000000000000000000000000000000000000001",
        isDuplicate: false
      )
    }

    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      try await addTorrent(
        metainfoBase64: "",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: [],
        canSubmit: canSubmit
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {}
    func stopTorrents(ids: [TorrentID]?) async throws {}
    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}
    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
    func setFilesPriority(
      torrentID: TorrentID,
      fileIndices: [Int],
      priority: TorrentFilePriority
    ) async throws {}
    func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws
    {}
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
    func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
    func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
    func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
    func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
    func updateTorrentTrackers(
      ids: [TorrentID],
      trackerList: String?,
      fallbackUpdate: TorrentTrackerUpdate,
      preferTrackerList: Bool
    ) async throws {}
  }

  private static func makeHash(prefix: Int, index: Int) -> String {
    let combined = String(format: "%08x%032x", prefix, index)
    return combined
  }

  private static func makeDebianTorrent(
    prefix: Int,
    index: Int,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    status: TorrentStatus = .seed,
    name: String? = nil,
    errorString: String = "",
    error: Int = 0,
    labels: [String] = [],
    trackerHost: String? = nil,
    transmissionID: Int? = nil
  ) -> Torrent {
    let hash = makeHash(prefix: prefix, index: index)
    let trackerStats: [TrackerStat] =
      trackerHost.map { host in
        [TrackerStat(id: 1, announce: "https://\(host)/announce", host: host)]
      } ?? []
    return Torrent(
      id: TorrentID(hash),
      transmissionID: transmissionID,
      name: name ?? "debian-linux-arm64-test-\(index).iso",
      status: status,
      percentDone: status == .download ? 0.45 : 1.0,
      totalSize: 1_000_000_000,
      leftUntilDone: status == .download ? 550_000_000 : 0,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000_000,
      downloadedEver: status == .download ? 450_000_000 : 1_000_000_000,
      eta: 0,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats,
      labels: labels
    )
  }

  private static func makeProfile(name: String, host: String, engine: EngineKind) -> ServerProfile {
    ServerProfile(name: name, host: host, engine: engine)
  }

  @MainActor
  private static func makeCoordinator(
    profiles: [ServerProfile],
    backends: [UUID: StubFleetBackend],
    staleThreshold: TimeInterval = 30.0,
    now: @escaping @Sendable () -> Date = Date.init
  ) -> MobileFleetTransferCoordinator {
    let fallback = StubFleetBackend(
      profile: ServerProfile(name: "Fallback", host: "127.0.0.1"),
      torrents: []
    )
    return MobileFleetTransferCoordinator(
      backendFactory: { profile, _ in
        backends[profile.id] ?? fallback
      },
      staleThreshold: staleThreshold,
      now: now
    )
  }

  private static func isSortedByDisplayOrder(_ rows: [CombinedTransferRowPresentation]) -> Bool {
    guard rows.count > 1 else { return true }
    for idx in 1..<rows.count {
      let lhs = rows[idx - 1]
      let rhs = rows[idx]
      if lhs.hasError != rhs.hasError {
        if !lhs.hasError && rhs.hasError { return false }
        continue
      }
      if lhs.summary.isActive != rhs.summary.isActive {
        if !lhs.summary.isActive && rhs.summary.isActive { return false }
        continue
      }
      let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if nameOrder != .orderedSame {
        if nameOrder == .orderedDescending { return false }
        continue
      }
      let serverOrder = lhs.serverName.localizedCaseInsensitiveCompare(rhs.serverName)
      if serverOrder != .orderedSame {
        if serverOrder == .orderedDescending { return false }
        continue
      }
      if lhs.scopedID.id > rhs.scopedID.id { return false }
    }
    return true
  }

  @Test("5,000-row rapid search queries return promptly, coalesce off MainActor, and stay sorted")
  @MainActor
  func testRapidSearchCoalescingAndReuseAt5000Rows() async throws {
    let profileA = Self.makeProfile(name: "Alpha NAS", host: "10.0.1.1", engine: .transmission)
    let profileB = Self.makeProfile(name: "Beta Box", host: "10.0.1.2", engine: .qbittorrent)
    let rowsA = (0..<2_500).map {
      Self.makeDebianTorrent(prefix: 1, index: $0, rateUpload: $0 < 20 ? 512_000 : 0)
    }
    let rowsB = (0..<2_500).map {
      Self.makeDebianTorrent(prefix: 2, index: $0, rateDownload: $0 < 15 ? 256_000 : 0)
    }
    let backendA = StubFleetBackend(profile: profileA, torrents: rowsA)
    let backendB = StubFleetBackend(profile: profileB, torrents: rowsB)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA, profileB],
      backends: [profileA.id: backendA, profileB.id: backendB]
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 5_000)
    #expect(coordinator.lastProjectionWasOffMainThreadForTesting)
    #expect(Self.isSortedByDisplayOrder(coordinator.visibleRows))

    let initialCount = coordinator.completedProjectionCountForTesting
    let clock = ContinuousClock()
    let start = clock.now
    coordinator.setSearchQuery("d")
    coordinator.setSearchQuery("de")
    coordinator.setSearchQuery("deb")
    let elapsed = start.duration(to: clock.now)
    #expect(elapsed < .milliseconds(50))

    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.completedProjectionCountForTesting == initialCount + 1)
    #expect(coordinator.lastProjectionWasOffMainThreadForTesting)
    #expect(coordinator.lastProjectionReusedEntriesForTesting == 5_000)
    #expect(coordinator.lastProjectionBuiltEntriesForTesting == 0)
    #expect(coordinator.lastProjectionSortedServersForTesting == 0)
    #expect(coordinator.visibleRows.count == 5_000)
    #expect(coordinator.searchQuery == "deb")
    #expect(Self.isSortedByDisplayOrder(coordinator.visibleRows))

    // Narrow query returns only matching rows without rebuilding or sorting.
    coordinator.setSearchQuery("test-42.")
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 2)
    #expect(coordinator.visibleRows.allSatisfy { $0.name == "debian-linux-arm64-test-42.iso" })
    #expect(coordinator.lastProjectionReusedEntriesForTesting == 5_000)
    #expect(coordinator.lastProjectionBuiltEntriesForTesting == 0)
    #expect(coordinator.lastProjectionSortedServersForTesting == 0)
  }

  @Test(
    "Typing during concurrent polling with thousands of transfers keeps text and rates fresh",
    arguments: [true, false]
  )
  @MainActor
  func testTypingDuringPollingFreshnessAndResponsiveness(commitBFirst: Bool) async throws {
    let profileA = Self.makeProfile(name: "NAS A", host: "10.0.2.1", engine: .transmission)
    let profileB = Self.makeProfile(name: "Box B", host: "10.0.2.2", engine: .qbittorrent)
    let initialA = (0..<2_000).map {
      Self.makeDebianTorrent(
        prefix: 1,
        index: $0,
        rateDownload: $0 == 42 ? 1_000 : 0,
        status: $0 == 42 ? .download : .seed
      )
    }
    let initialB = (0..<2_000).map {
      Self.makeDebianTorrent(
        prefix: 2,
        index: $0,
        rateUpload: $0 == 42 ? 2_000 : 0
      )
    }
    let backendA = StubFleetBackend(profile: profileA, torrents: initialA)
    let backendB = StubFleetBackend(profile: profileB, torrents: initialB)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA, profileB],
      backends: [profileA.id: backendA, profileB.id: backendB]
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 4_000)

    // Prepare updated poll rates while keeping row 42 active (order-preserving update).
    let updatedA = initialA.enumerated().map { idx, torrent in
      idx == 42
        ? Self.makeDebianTorrent(
          prefix: 1,
          index: idx,
          rateDownload: 9_876_543,
          status: .download
        )
        : torrent
    }
    let updatedB = initialB.enumerated().map { idx, torrent in
      idx == 42
        ? Self.makeDebianTorrent(prefix: 2, index: idx, rateUpload: 4_321_000)
        : torrent
    }
    let pollGate = AsyncGate()
    await backendA.setTorrents(updatedA)
    await backendB.setTorrents(updatedB)
    await backendA.setBeforeReturn {
      await pollGate.enterAndWait()
    }

    // FleetMonitor publishes B independently while A is parked. Control whether B reaches
    // the cache before A returns, since reuse counters describe only the last projection.
    let firstProjection = AsyncGate()
    let finalProjection = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await firstProjection.enterAndWait()
    }
    let pollTask = Task { @MainActor in
      await coordinator.refreshAll(forceSessionFetch: false)
    }
    do {
      try await pollGate.waitUntilEntered()
      try await firstProjection.waitUntilEntered()
      if commitBFirst {
        await firstProjection.release()
        await coordinator.waitForPendingProjectionForTesting()
        let rows = coordinator.visibleRows.filter { $0.name == "debian-linux-arm64-test-42.iso" }
        #expect(rows.first { $0.serverID == profileA.id }?.rateDownload == 1_000)
        #expect(rows.first { $0.serverID == profileB.id }?.rateUpload == 4_321_000)
        #expect(coordinator.lastProjectionSortedServersForTesting == 0)
        #expect(coordinator.lastProjectionReusedEntriesForTesting == 3_999)
        #expect(coordinator.lastProjectionBuiltEntriesForTesting == 1)
        #expect(Self.isSortedByDisplayOrder(coordinator.visibleRows))
      }

      // Type rapidly while the poll request is in flight.
      let clock = ContinuousClock()
      let typingStart = clock.now
      for query in ["d", "de", "deb", "test-42."] {
        coordinator.setSearchQuery(query)
      }
      #expect(typingStart.duration(to: clock.now) < .milliseconds(50))

      // The search requests captured the first hook. Only A's update can start this one.
      coordinator.projectionDidStartForTesting = { _ in
        await finalProjection.enterAndWait()
      }
      await pollGate.release()
      try await finalProjection.waitUntilEntered()
    } catch {
      pollTask.cancel()
      await pollGate.release()
      await firstProjection.release()
      await finalProjection.release()
      await pollTask.value
      throw error
    }
    coordinator.projectionDidStartForTesting = nil
    await firstProjection.release()
    await finalProjection.release()
    await pollTask.value
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.searchQuery == "test-42.")
    #expect(coordinator.visibleRows.count == 2)
    let rowA = try #require(coordinator.visibleRows.first { $0.serverID == profileA.id })
    let rowB = try #require(coordinator.visibleRows.first { $0.serverID == profileB.id })
    #expect(rowA.rateDownload == 9_876_543)
    #expect(rowB.rateUpload == 4_321_000)
    let changedRows = commitBFirst ? 1 : 2
    #expect(coordinator.lastProjectionSortedServersForTesting == 0)
    #expect(coordinator.lastProjectionReusedEntriesForTesting == 4_000 - changedRows)
    #expect(coordinator.lastProjectionBuiltEntriesForTesting == changedRows)
    #expect(Self.isSortedByDisplayOrder(coordinator.visibleRows))
  }

  @Test("Older projection cannot overwrite newer search text, rates, or server scope")
  @MainActor
  func testStaleProjectionCannotOverwriteNewerState() async throws {
    let profileA = Self.makeProfile(name: "Server A", host: "10.0.3.1", engine: .transmission)
    let profileB = Self.makeProfile(name: "Server B", host: "10.0.3.2", engine: .qbittorrent)
    let rowsA = (0..<100).map { idx in
      Self.makeDebianTorrent(
        prefix: 1,
        index: idx,
        rateDownload: 1_000,
        status: .download,
        name: idx == 0 ? "alpha-release.iso" : "item-a-\(idx).iso"
      )
    }
    let rowsB = (0..<100).map { idx in
      Self.makeDebianTorrent(
        prefix: 2,
        index: idx,
        rateUpload: 2_000,
        status: .seed,
        name: idx == 0 ? "beta-release.iso" : "item-b-\(idx).iso"
      )
    }
    let backendA = StubFleetBackend(profile: profileA, torrents: rowsA)
    let backendB = StubFleetBackend(profile: profileB, torrents: rowsB)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA, profileB],
      backends: [profileA.id: backendA, profileB.id: backendB]
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 200)

    // 1. Older search projection held open cannot overwrite newer search text.
    let staleSearchGate = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await staleSearchGate.enterAndWait()
    }
    coordinator.setSearchQuery("alpha-release")
    try await staleSearchGate.waitUntilEntered()

    coordinator.projectionDidStartForTesting = nil
    coordinator.setSearchQuery("beta-release")
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.map(\.name) == ["beta-release.iso"])

    await staleSearchGate.release()
    await Task.yield()
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.searchQuery == "beta-release")
    #expect(coordinator.visibleRows.map(\.name) == ["beta-release.iso"])

    // 2. Older rate projection cannot overwrite newer polled rates.
    let staleRateGate = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await staleRateGate.enterAndWait()
    }
    coordinator.setSearchQuery("alpha-release")
    try await staleRateGate.waitUntilEntered()

    let updatedA = rowsA.enumerated().map { idx, torrent in
      idx == 0
        ? Self.makeDebianTorrent(
          prefix: 1,
          index: idx,
          rateDownload: 777_777,
          status: .download,
          name: "alpha-release.iso"
        )
        : torrent
    }
    await backendA.setTorrents(updatedA)
    coordinator.projectionDidStartForTesting = nil
    await coordinator.refreshServer(id: profileA.id, forceSessionFetch: false)
    #expect(coordinator.visibleRows.first?.rateDownload == 777_777)

    await staleRateGate.release()
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.first?.name == "alpha-release.iso")
    #expect(coordinator.visibleRows.first?.rateDownload == 777_777)

    // 3. Older all-servers projection cannot overwrite newer single-server scope.
    let staleScopeGate = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await staleScopeGate.enterAndWait()
    }
    coordinator.setSearchQuery("")
    try await staleScopeGate.waitUntilEntered()

    coordinator.projectionDidStartForTesting = nil
    coordinator.setServerFilter(profileB.id)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 100)
    #expect(coordinator.visibleRows.allSatisfy { $0.serverID == profileB.id })

    await staleScopeGate.release()
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.serverFilterID == profileB.id)
    #expect(coordinator.visibleRows.count == 100)
    #expect(coordinator.visibleRows.allSatisfy { $0.serverID == profileB.id })

    // 4. Older async projection cannot overwrite newer small-fleet sync fast path.
    coordinator.syncProjectionThreshold = 100
    coordinator.setServerFilter(nil)
    let staleSyncRaceGate = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await staleSyncRaceGate.enterAndWait()
    }
    coordinator.setSearchQuery("alpha-release")
    try await staleSyncRaceGate.waitUntilEntered()

    coordinator.projectionDidStartForTesting = nil
    coordinator.setServerFilter(profileB.id)
    // With threshold 100 and profileB count 100, sync path committed immediately.
    // "alpha-release" does not exist on profileB, whereas the stale async projection
    // from All Servers would have returned ["alpha-release.iso"].
    #expect(coordinator.visibleRows.isEmpty)
    #expect(coordinator.viewState == .noResults(totalCount: 100))

    await staleSyncRaceGate.release()
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.isEmpty)
    #expect(coordinator.viewState == .noResults(totalCount: 100))
  }

  @Test("Freshness staleness flip and status changes update rows accurately")
  @MainActor
  func testFreshnessFlipStatusResortAndVisibleRowsVersion() async throws {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let profileA = Self.makeProfile(name: "NAS", host: "10.0.4.1", engine: .transmission)
    let initial = (0..<80).map { idx in
      Self.makeDebianTorrent(
        prefix: 1,
        index: idx,
        rateDownload: idx == 10 ? 500 : 0,
        status: idx == 10 ? .download : .seed
      )
    }
    let backendA = StubFleetBackend(profile: profileA, torrents: initial)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA],
      backends: [profileA.id: backendA],
      staleThreshold: 30,
      now: { baseDate }
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profileA, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    let updatedAt = try #require(coordinator.serverStates.first?.lastUpdatedAt)
    let rowsVersionAfterLoad = coordinator.visibleRowsVersion
    #expect(coordinator.visibleRows.first?.name == "debian-linux-arm64-test-10.iso")

    // No-op freshness evaluation does not touch visibleRowsVersion.
    coordinator.evaluateFreshness(referenceDate: updatedAt.addingTimeInterval(10))
    #expect(coordinator.visibleRowsVersion == rowsVersionAfterLoad)
    #expect(coordinator.visibleRows.first?.isServerStale == false)

    // Crossing staleThreshold updates isServerStale while reusing cached entries without sorting.
    coordinator.evaluateFreshness(referenceDate: updatedAt.addingTimeInterval(60))
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRowsVersion > rowsVersionAfterLoad)
    #expect(coordinator.visibleRows.allSatisfy { $0.isServerStale })
    #expect(coordinator.lastProjectionBuiltEntriesForTesting == 0)
    #expect(coordinator.lastProjectionSortedServersForTesting == 0)

    // Promoting row 50 to error re-sorts it to the top.
    let withError = initial.enumerated().map { idx, torrent in
      idx == 50
        ? Self.makeDebianTorrent(
          prefix: 1,
          index: idx,
          errorString: "Tracker unregistered",
          error: 2
        )
        : torrent
    }
    await backendA.setTorrents(withError)
    await coordinator.refreshServer(id: profileA.id, forceSessionFetch: false)
    #expect(coordinator.visibleRows.first?.name == "debian-linux-arm64-test-50.iso")
    #expect(coordinator.visibleRows.first?.hasError == true)
    #expect(coordinator.lastProjectionSortedServersForTesting == 1)
    #expect(coordinator.lastProjectionReusedEntriesForTesting == 79)
    #expect(coordinator.lastProjectionBuiltEntriesForTesting == 1)
    #expect(Self.isSortedByDisplayOrder(coordinator.visibleRows))
  }

  @Test("Multi-token search, duplicate Transmission IDs, and locale refresh match parity")
  @MainActor
  func testSearchParityDuplicateIDsAndLocalization() async throws {
    let profileA = Self.makeProfile(name: "Cafe Server", host: "10.0.5.1", engine: .transmission)
    let dupHash = Self.makeHash(prefix: 9, index: 1)
    let dup1 = Torrent(
      id: TorrentID(dupHash),
      transmissionID: 101,
      name: "Café Archive",
      status: .download,
      percentDone: 0.5,
      totalSize: 500,
      leftUntilDone: 250,
      rateDownload: 100,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 125,
      downloadedEver: 250,
      eta: 10,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(id: 1, announce: "https://tracker.example/announce", host: "tracker.example")
      ],
      labels: ["Featured"]
    )
    let dup2 = Torrent(
      id: TorrentID(dupHash),
      transmissionID: 102,
      name: "Café Archive",
      status: .stopped,
      percentDone: 1.0,
      totalSize: 500,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 500,
      downloadedEver: 500,
      eta: -1,
      error: 2,
      errorString: "timeout on peer",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      labels: ["Mirror"]
    )
    let filler = (0..<70).map { idx in
      Self.makeDebianTorrent(prefix: 5, index: idx)
    }
    let backendA = StubFleetBackend(profile: profileA, torrents: [dup1, dup2] + filler)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA],
      backends: [profileA.id: backendA]
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profileA, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 72)

    // Duplicate IDs with different transmissionIDs are both retained.
    coordinator.setSearchQuery("cafe tracker.example featured")
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.transmissionID == 101)

    // Error + server name + engine name AND matching.
    coordinator.setSearchQuery("transmission cafe timeout")
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.transmissionID == 102)

    // Localization refresh explicitly passes locale off MainActor.
    coordinator.setSearchQuery("cafe")
    await coordinator.waitForPendingProjectionForTesting()
    await L10n.withLanguageMode(.simplifiedChinese) {
      coordinator.refreshLocalization()
      await coordinator.waitForPendingProjectionForTesting()
    }
    let pausedDup = try #require(
      coordinator.visibleRows.first { $0.summary.transmissionID == 102 }
    )
    #expect(pausedDup.stateLabel == TorrentStatus.stopped.label(locale: "zh-Hans"))
    #expect(coordinator.lastProjectionWasOffMainThreadForTesting)
  }

  @Test("Late projection after deactivate is dropped")
  @MainActor
  func testLateProjectionAfterDeactivateIsDropped() async throws {
    let profileA = Self.makeProfile(name: "Server A", host: "10.0.6.1", engine: .transmission)
    let rows = (0..<80).map { Self.makeDebianTorrent(prefix: 1, index: $0) }
    let backendA = StubFleetBackend(profile: profileA, torrents: rows)
    let coordinator = Self.makeCoordinator(
      profiles: [profileA],
      backends: [profileA.id: backendA]
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profileA, hasStoredPassword: false)],
      sceneActivity: .inactive
    )

    await coordinator.refreshAll(forceSessionFetch: true)
    let gate = AsyncGate()
    coordinator.projectionDidStartForTesting = { _ in
      await gate.enterAndWait()
    }
    coordinator.setSearchQuery("test-1.")
    try await gate.waitUntilEntered()

    coordinator.deactivate()
    await gate.release()
    await Task.yield()

    #expect(coordinator.viewState == .inactive)
    #expect(coordinator.visibleRows.count == 80)
  }

  @Test(
    "updateServers evicts projector caches for removed, rotated, and unreadable-credential servers")
  @MainActor
  func testUpdateServersEvictsInvalidatedProjectorCaches() async throws {
    let profileRemoved = Self.makeProfile(name: "Removed", host: "10.0.7.1", engine: .transmission)
    let profileRotated = Self.makeProfile(name: "Rotated", host: "10.0.7.2", engine: .qbittorrent)
    let profileWarn = Self.makeProfile(name: "Warned", host: "10.0.7.3", engine: .transmission)
    let profileSmall = Self.makeProfile(name: "Small", host: "10.0.7.4", engine: .transmission)
    let profileLarge = Self.makeProfile(name: "Large", host: "10.0.7.5", engine: .qbittorrent)

    let largeRowsA = (0..<80).map { Self.makeDebianTorrent(prefix: 1, index: $0) }
    let largeRowsB = (0..<80).map { Self.makeDebianTorrent(prefix: 2, index: $0) }
    let largeRowsC = (0..<80).map { Self.makeDebianTorrent(prefix: 3, index: $0) }
    let smallRows = (0..<5).map { Self.makeDebianTorrent(prefix: 4, index: $0) }
    let largeRowsD = (0..<80).map { Self.makeDebianTorrent(prefix: 5, index: $0) }

    let backendRemoved = StubFleetBackend(profile: profileRemoved, torrents: largeRowsA)
    let backendRotated = StubFleetBackend(profile: profileRotated, torrents: largeRowsB)
    let backendWarn = StubFleetBackend(profile: profileWarn, torrents: largeRowsC)
    let backendSmall = StubFleetBackend(profile: profileSmall, torrents: smallRows)
    let backendLarge = StubFleetBackend(profile: profileLarge, torrents: largeRowsD)

    let coordinator = Self.makeCoordinator(
      profiles: [profileRemoved, profileRotated, profileWarn, profileSmall, profileLarge],
      backends: [
        profileRemoved.id: backendRemoved,
        profileRotated.id: backendRotated,
        profileWarn.id: backendWarn,
        profileSmall.id: backendSmall,
        profileLarge.id: backendLarge,
      ]
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileRemoved, hasStoredPassword: false),
        SavedServerState(profile: profileRotated, hasStoredPassword: false),
        SavedServerState(profile: profileWarn, hasStoredPassword: false),
        SavedServerState(profile: profileSmall, hasStoredPassword: false),
        SavedServerState(profile: profileLarge, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    let initialCached = await coordinator.cachedServerIDsForTesting()
    #expect(
      initialCached == [
        profileRemoved.id, profileRotated.id, profileWarn.id, profileSmall.id, profileLarge.id,
      ]
    )

    // 1. Async projection path: credentialLoadWarning evicts warned server even with same token.
    coordinator.updateServers([
      SavedServerState(profile: profileRemoved, hasStoredPassword: false),
      SavedServerState(profile: profileRotated, hasStoredPassword: false),
      SavedServerState(
        profile: profileWarn,
        hasStoredPassword: true,
        credentialLoadWarning: "Keychain locked"
      ),
      SavedServerState(profile: profileSmall, hasStoredPassword: false),
      SavedServerState(profile: profileLarge, hasStoredPassword: false),
    ])
    coordinator.setSearchQuery("test-1.")
    await coordinator.waitForPendingProjectionForTesting()
    let afterWarnAsync = await coordinator.cachedServerIDsForTesting()
    #expect(!afterWarnAsync.contains(profileWarn.id))
    #expect(afterWarnAsync.contains(profileRemoved.id))
    #expect(afterWarnAsync.contains(profileRotated.id))

    // 2. Sync fast path (totalCount <= syncProjectionThreshold): removed, rotated, and
    // credentialLoadWarning servers are all evicted from projector cache immediately via prune.
    var rotatedProfile = profileRotated
    rotatedProfile.password = "new-rotated-password"
    #expect(rotatedProfile.fleetConnectionToken != profileRotated.fleetConnectionToken)

    coordinator.updateServers([
      SavedServerState(profile: rotatedProfile, hasStoredPassword: true),
      SavedServerState(
        profile: profileWarn,
        hasStoredPassword: true,
        credentialLoadWarning: "Keychain locked"
      ),
      SavedServerState(profile: profileSmall, hasStoredPassword: false),
    ])
    let afterSyncPrune = await coordinator.cachedServerIDsForTesting()
    #expect(!afterSyncPrune.contains(profileRemoved.id))
    #expect(!afterSyncPrune.contains(profileRotated.id))
    #expect(!afterSyncPrune.contains(profileWarn.id))
    #expect(afterSyncPrune.contains(profileSmall.id))
    #expect(coordinator.visibleRows.allSatisfy { $0.serverID == profileSmall.id })

    // 3. Removing the last remaining server (totalCount == 0) leaves cache empty.
    coordinator.updateServers([])
    let afterEmpty = await coordinator.cachedServerIDsForTesting()
    #expect(afterEmpty.isEmpty)
  }
}
