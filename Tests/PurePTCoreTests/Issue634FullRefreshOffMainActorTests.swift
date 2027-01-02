import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #634 Off-Main-Actor Full Refresh Presentation")
struct Issue634FullRefreshOffMainActorTests {
  private actor AsyncGate {
    private var entered = false
    private var opened = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
      entered = true
      let pendingEnter = enterWaiters
      enterWaiters.removeAll()
      for waiter in pendingEnter {
        waiter.resume()
      }
      guard !opened else { return }
      await withCheckedContinuation { continuation in
        openWaiters.append(continuation)
      }
    }

    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { continuation in
        enterWaiters.append(continuation)
      }
    }

    func open() {
      opened = true
      let pending = openWaiters
      openWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }
  }

  private actor StubBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState: BackendSessionSyncState
    private var response: TorrentDeltaResponse
    private var deltaResponse: TorrentDeltaResponse?
    private var fullSyncCount = 0
    private var deltaSyncCount = 0

    init(
      profile: ServerProfile,
      sessionID: String,
      response: TorrentDeltaResponse
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.sessionSyncState = BackendSessionSyncState(sessionID: sessionID, rotationCount: 0)
      self.response = response
    }

    func setResponse(_ next: TorrentDeltaResponse) {
      response = next
    }

    func setDeltaResponse(_ next: TorrentDeltaResponse?) {
      deltaResponse = next
    }

    func getFullSyncCount() -> Int { fullSyncCount }
    func getDeltaSyncCount() -> Int { deltaSyncCount }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}
    func getSession() async throws -> SessionConfig { try await getSession(timeout: 15) }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(
        version: "Stub 1.0",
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
      try await getSessionStats(timeout: 15)
    }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: 0,
        uploadSpeed: 0
      )
    }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000)
    }
    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      response.torrents
    }
    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      fullSyncCount += 1
      return response
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      deltaSyncCount += 1
      return deltaResponse ?? response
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
        id: TorrentID("0"),
        transmissionID: 0,
        name: "",
        hashString: "",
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
      AddTorrentResult(
        id: TorrentID("0"),
        transmissionID: 0,
        name: "",
        hashString: "",
        isDuplicate: false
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
    func setTorrentSeedingLimits(
      ids: [TorrentID],
      update: TorrentSeedingLimitsUpdate
    ) async throws {}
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

  private actor BoxedBool {
    private var value = false
    func set(_ next: Bool) { value = next }
    func get() -> Bool { value }
  }

  private actor BoxedInt {
    private var value = 0
    func increment() -> Int {
      value += 1
      return value
    }
    func get() -> Int { value }
  }

  private static func makeProfile(name: String, host: String) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .transmission
    )
  }

  private static func makeTorrent(
    index: Int,
    prefix: String = "debian-iso",
    status: TorrentStatus = .seed,
    rateUpload: Int64 = 1024,
    rateDownload: Int64 = 0,
    totalSize: Int64 = 4_000_000_000
  ) -> Torrent {
    let hex = String(format: "%040x", index)
    return Torrent(
      id: TorrentID(hex),
      transmissionID: index,
      name: "\(prefix)-\(index)",
      status: status,
      percentDone: status == .seed ? 1.0 : 0.5,
      totalSize: totalSize,
      leftUntilDone: status == .seed ? 0 : totalSize / 2,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.5,
      uploadedEver: totalSize,
      downloadedEver: totalSize,
      eta: status == .seed ? 0 : 120,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: TimeInterval(1_700_000_000 + index),
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce",
          host: "tracker.example.org",
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 1_700_000_100,
          hasAnnounced: true
        )
      ],
      labels: ["linux"],
      isPrivate: true,
      sizeWhenDone: totalSize,
      secondsSeeding: 3600,
      doneDate: status == .seed ? TimeInterval(1_700_001_000 + index) : 0
    )
  }

  private static func makeResponse(_ torrents: [Torrent]) -> TorrentDeltaResponse {
    let totalUpload = torrents.reduce(Int64(0)) { $0 &+ $1.rateUpload }
    let totalDownload = torrents.reduce(Int64(0)) { $0 &+ $1.rateDownload }
    return TorrentDeltaResponse(
      torrents: torrents,
      removedIDs: [],
      sessionStats: SessionStats(
        activeTorrentCount: torrents.filter(\.isActive).count,
        downloadSpeed: totalDownload,
        pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
        torrentCount: torrents.count,
        uploadSpeed: totalUpload
      )
    )
  }

  private static func isCurrentlyMainThread() -> Bool {
    Thread.isMainThread
  }

  @Test("Full refresh prepares snapshot off the main actor while main actor stays responsive")
  @MainActor
  func fullRefreshPreparesOffMainActor() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let torrents = (1...200).map { Self.makeTorrent(index: $0) }
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-a",
      response: Self.makeResponse(torrents)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()
    let ranOnMainThread = BoxedBool()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      await ranOnMainThread.set(Self.isCurrentlyMainThread())
      await gate.enterAndWait()
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      let fetchTask = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gate.waitUntilEntered()
      #expect(await ranOnMainThread.get() == false)
      #expect(browser.visibleRows.isEmpty)

      // Main actor remains free to execute work while full refresh preparation is in flight.
      var mainActorTicks = 0
      for _ in 0..<10 {
        mainActorTicks += 1
        await Task.yield()
      }
      #expect(mainActorTicks == 10)

      await gate.open()
      #expect(await fetchTask.value == true)
      #expect(browser.torrents.count == 200)
      #expect(browser.visibleRows.count == 200)
      #expect(browser.viewState == .populated)
      #expect(browser.filterCounts[.seeding] == 200)
      #expect(browser.lastFullSyncPrepareCountForTesting == 1)
    }
  }

  @Test("Rate-only full refresh reuses stable formatted row fields")
  @MainActor
  func rateOnlyFullRefreshReusesStableFields() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let initial = (1...20).map { Self.makeTorrent(index: $0, rateUpload: 1024) }
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-reuse",
      response: Self.makeResponse(initial)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      #expect(await browser.performFetch(forceFullSync: true) == true)
      #expect(browser.lastFullSyncReusedPresentationCountForTesting == 0)

      let firstRowsByID = Dictionary(
        uniqueKeysWithValues: browser.visibleRows.map { ($0.id, $0) }
      )

      let updated = (1...20).map { Self.makeTorrent(index: $0, rateUpload: 2_097_152) }
      await backend.setResponse(Self.makeResponse(updated))
      #expect(await browser.performFetch(forceFullSync: true) == true)
      #expect(browser.lastFullSyncReusedPresentationCountForTesting == 20)

      for row in browser.visibleRows {
        let prev = firstRowsByID[row.id]
        #expect(prev != nil)
        #expect(row.name == prev?.name)
        #expect(row.sizeText == prev?.sizeText)
        #expect(row.progressText == prev?.progressText)
        #expect(row.stateLabel == prev?.stateLabel)
        #expect(row.ratioText == prev?.ratioText)
        #expect(row.etaText == prev?.etaText)
        #expect(row.rateUpload == 2_097_152)
        #expect(row.uploadRateText != prev?.uploadRateText)
      }
    }
  }

  @Test("Server switch before full refresh preparation completes discards stale results")
  @MainActor
  func serverSwitchBeforeCompletionDiscardsStaleResults() async {
    let profileA = Self.makeProfile(name: "Server A", host: "a.local")
    let profileB = Self.makeProfile(name: "Server B", host: "b.local")
    let torrentsA = (1...10).map { Self.makeTorrent(index: $0, prefix: "alpha") }
    let torrentsB = (101...103).map { Self.makeTorrent(index: $0, prefix: "beta") }
    let backendA = StubBackend(
      profile: profileA,
      sessionID: "session-a",
      response: Self.makeResponse(torrentsA)
    )
    let backendB = StubBackend(
      profile: profileB,
      sessionID: "session-b",
      response: Self.makeResponse(torrentsB)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { profile in
        profile.id == profileA.id ? backendA : backendB
      },
      initialSceneActivity: .inactive
    )
    let gateA = AsyncGate()
    let hookCalls = BoxedInt()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      let call = await hookCalls.increment()
      if call == 1 {
        await gateA.enterAndWait()
      }
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profileA)
      let fetchA = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gateA.waitUntilEntered()
      browser.configureServer(profileB)
      await gateA.open()

      #expect(await fetchA.value == false)
      #expect(browser.serverProfile?.id == profileB.id)
      #expect(browser.torrents.isEmpty)
      #expect(browser.visibleRows.isEmpty)

      #expect(await browser.performFetch(forceFullSync: true) == true)
      #expect(browser.visibleRows.count == 3)
      #expect(browser.visibleRows.allSatisfy { $0.name.hasPrefix("beta-") })
    }
  }

  @Test("Localization refresh before completion invalidates stale prepare and re-prepares")
  @MainActor
  func localeChangeBeforeCompletionRePrepares() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let torrents = (1...5).map { Self.makeTorrent(index: $0, status: .download) }
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-locale",
      response: Self.makeResponse(torrents)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()
    let hookCalls = BoxedInt()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      let call = await hookCalls.increment()
      if call == 1 {
        await gate.enterAndWait()
      }
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      let fetchTask = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gate.waitUntilEntered()
      L10n.withLanguageMode(.simplifiedChinese) {
        browser.refreshLocalization()
      }
      await gate.open()

      #expect(await fetchTask.value == true)
      #expect(browser.lastFullSyncPrepareCountForTesting == 2)
      #expect(browser.visibleRows.count == 5)
    }
  }

  @Test("Task cancellation before completion does not commit partial state")
  @MainActor
  func taskCancellationBeforeCompletionDoesNotCommit() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let torrents = (1...10).map { Self.makeTorrent(index: $0) }
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-cancel",
      response: Self.makeResponse(torrents)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      await gate.enterAndWait()
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      let fetchTask = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gate.waitUntilEntered()
      fetchTask.cancel()
      await gate.open()

      #expect(await fetchTask.value == false)
      #expect(browser.torrents.isEmpty)
      #expect(browser.visibleRows.isEmpty)
    }
  }

  @Test("Filter change during preparation commits fresh data matching new filter")
  @MainActor
  func filterChangeDuringPreparationAppliesNewFilter() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let torrents = [
      Self.makeTorrent(index: 1, prefix: "seed-item", status: .seed, rateUpload: 512),
      Self.makeTorrent(index: 2, prefix: "dl-item", status: .download, rateDownload: 2048),
      Self.makeTorrent(index: 3, prefix: "dl-item", status: .download, rateDownload: 4096),
    ]
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-filter",
      response: Self.makeResponse(torrents)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      await gate.enterAndWait()
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      let fetchTask = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gate.waitUntilEntered()
      browser.setFilter(.downloading)
      await gate.open()

      #expect(await fetchTask.value == true)
      #expect(browser.torrents.count == 3)
      #expect(browser.filterCounts[.seeding] == 1)
      #expect(browser.filterCounts[.downloading] == 2)
      #expect(browser.visibleRows.count == 2)
      #expect(browser.visibleRows.allSatisfy { $0.status == .download })
    }
  }

  @Test("Cancelling post-initial full sync during prepare forces next fetch to full sync")
  @MainActor
  func cancellingPostInitialFullSyncForcesResync() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let initial = (1...5).map { Self.makeTorrent(index: $0, prefix: "init") }
    let refreshed = (1...6).map { Self.makeTorrent(index: $0, prefix: "next") }
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-post-cancel",
      response: Self.makeResponse(initial)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()
    let hookCalls = BoxedInt()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      let call = await hookCalls.increment()
      if call == 2 {
        await gate.enterAndWait()
      }
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      #expect(await browser.performFetch(forceFullSync: true) == true)
      #expect(await backend.getFullSyncCount() == 1)
      #expect(await backend.getDeltaSyncCount() == 0)

      await backend.setResponse(Self.makeResponse(refreshed))
      let cancelledFullSync = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }

      await gate.waitUntilEntered()
      cancelledFullSync.cancel()
      await gate.open()

      #expect(await cancelledFullSync.value == false)
      #expect(await backend.getFullSyncCount() == 2)
      #expect(browser.torrents.count == 5)

      // Next fetch without forceFullSync must run a full sync rather than a delta.
      #expect(await browser.performFetch(forceFullSync: false) == true)
      #expect(await backend.getFullSyncCount() == 3)
      #expect(await backend.getDeltaSyncCount() == 0)
      #expect(browser.torrents.count == 6)
    }
  }

  @Test("Older full sync finishing after newer fetch does not overwrite newer state")
  @MainActor
  func olderFullSyncAfterNewerFetchForcesResyncAndDropsStaleResult() async {
    let profile = Self.makeProfile(name: "Server A", host: "a.local")
    let initial = (1...3).map { Self.makeTorrent(index: $0, prefix: "init", rateUpload: 100) }
    let staleFull = (1...3).map { Self.makeTorrent(index: $0, prefix: "stale", rateUpload: 200) }
    let deltaItem = Self.makeTorrent(index: 1, prefix: "delta", rateUpload: 9999)
    let reconciled = [deltaItem] + initial.dropFirst()
    let backend = StubBackend(
      profile: profile,
      sessionID: "session-delta-race",
      response: Self.makeResponse(initial)
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    let gate = AsyncGate()
    let hookCalls = BoxedInt()

    browser.fullSyncPreparationHookForTesting = { _, _ in
      let call = await hookCalls.increment()
      if call == 2 {
        await gate.enterAndWait()
      }
    }

    await L10n.withLanguageMode(.english) {
      browser.configureServer(profile)
      #expect(await browser.performFetch(forceFullSync: true) == true)
      #expect(await backend.getFullSyncCount() == 1)

      await backend.setResponse(Self.makeResponse(staleFull))
      let olderFullSync = Task { @MainActor in
        await browser.performFetch(forceFullSync: true)
      }
      await gate.waitUntilEntered()
      #expect(await backend.getFullSyncCount() == 2)

      // Because the older full sync already marked needsFullSync = true before suspending,
      // the next fetch with forceFullSync: false reconciles via full sync instead of delta.
      await backend.setDeltaResponse(
        TorrentDeltaResponse(torrents: [deltaItem], removedIDs: [])
      )
      await backend.setResponse(Self.makeResponse(reconciled))
      #expect(await browser.performFetch(forceFullSync: false) == true)
      #expect(await backend.getFullSyncCount() == 3)
      #expect(await backend.getDeltaSyncCount() == 0)
      #expect(browser.visibleRows.first { $0.id == deltaItem.id }?.rateUpload == 9999)

      // When the older full sync resumes, it must NOT overwrite the newer snapshot.
      await gate.open()
      #expect(await olderFullSync.value == false)
      #expect(browser.visibleRows.first { $0.id == deltaItem.id }?.rateUpload == 9999)
    }
  }
}
