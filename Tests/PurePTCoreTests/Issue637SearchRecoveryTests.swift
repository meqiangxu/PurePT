import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #637 Cached Search Recovery After Backgrounding")
struct Issue637SearchRecoveryTests {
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

  private actor CallCounter {
    private var count = 0
    func increment() -> Int {
      count += 1
      return count
    }
    func get() -> Int { count }
  }

  private actor SwitchableBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "stub-637",
      rotationCount: 0
    )
    private var response: TorrentDeltaResponse
    private var failure: (any Error)?
    private var fetchAttemptCount = 0

    init(profile: ServerProfile, response: TorrentDeltaResponse) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.response = response
    }

    func setOffline(_ offline: Bool) {
      failure = offline ? URLError(.notConnectedToInternet) : nil
    }

    func setFailure(_ error: (any Error)?) {
      failure = error
    }

    func getFetchAttemptCount() -> Int { fetchAttemptCount }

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
      if let failure { throw failure }
      return response.torrents
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      fetchAttemptCount += 1
      if let failure { throw failure }
      return response
    }
    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      fetchAttemptCount += 1
      if let failure { throw failure }
      return response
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

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      name: "Server 637",
      host: "192.168.1.55",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "secret",
      engine: .transmission
    )
  }

  private static func makeDebianTorrent() -> Torrent {
    Torrent(
      id: TorrentID(String(repeating: "d", count: 40)),
      transmissionID: 1,
      name: "debian-12.5.0-arm64-netinst.iso",
      status: .stopped,
      percentDone: 1.0,
      totalSize: 500_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads/linux",
      addedDate: 1_735_000_000,
      trackerStats: [],
      labels: [],
      sizeWhenDone: 500_000_000
    )
  }

  @Test("Background interruption and failed refresh recover cached search without clearing")
  @MainActor
  func testBackgroundInterruptionAndFailedRefreshRecoverSearch() async {
    let profile = Self.makeProfile()
    let debian = Self.makeDebianTorrent()
    let backend = SwitchableBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [debian], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.visibleRows.map(\.id) == [debian.id])

    let firstGate = AsyncGate()
    let counter = CallCounter()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      let call = await counter.increment()
      if call == 1 {
        await firstGate.enterAndWait()
      }
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: false
        )
      }
    }

    // Start first search while index build suspends.
    browser.setSearchQuery("does-not-match")
    let staleTask = browser.searchIndexBuildTaskForTesting
    await firstGate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    // Scene backgrounds during indexing: in-flight task must be invalidated immediately.
    browser.setSceneActivity(.background)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildTaskForTesting == nil)
    #expect(!browser.isSearchIndexBuiltForTesting)

    // Backend goes offline before returning to foreground.
    await backend.setOffline(true)
    browser.setSceneActivity(.active)
    // Wait for the failed foreground refresh triggered by resuming active.
    #expect(await browser.performFetch(forceFullSync: true) == false)

    // Release the old suspended task; it must not interfere with recovery.
    await firstGate.open()
    await staleTask?.value
    await browser.searchIndexBuildTaskForTesting?.value

    #expect(await counter.get() >= 2)
    #expect(!browser.isSearchIndexing)
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .noResults(totalCount: 1))

    // Changing query without clearing must keep spinner off and show accurate results.
    browser.setSearchQuery("still-no-match")
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .noResults(totalCount: 1))

    browser.setSearchQuery("debian")
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.map(\.id) == [debian.id])
    #expect(browser.viewState == .populated)
  }

  @Test("Stale suspended build completion cannot clear a newer generation task")
  @MainActor
  func testStaleCompletionCannotClearNewerGenerationTask() async {
    let profile = Self.makeProfile()
    let debian = Self.makeDebianTorrent()
    let backend = SwitchableBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [debian], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    let firstGate = AsyncGate()
    let secondGate = AsyncGate()
    let counter = CallCounter()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      let call = await counter.increment()
      if call == 1 {
        await firstGate.enterAndWait()
      } else if call == 2 {
        await secondGate.enterAndWait()
      }
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: false
        )
      }
    }

    // Build 1 starts and suspends.
    browser.setSearchQuery("does-not-match")
    let firstTask = browser.searchIndexBuildTaskForTesting
    await firstGate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    // Interruption detaches build 1.
    browser.setSceneActivity(.background)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildTaskForTesting == nil)

    // Resume with offline backend; failed refresh restarts build 2.
    await backend.setOffline(true)
    browser.setSceneActivity(.active)
    #expect(await browser.performFetch(forceFullSync: true) == false)
    let secondTask = browser.searchIndexBuildTaskForTesting
    #expect(secondTask != nil)
    await secondGate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    // Completing stale build 1 must NOT clear build 2 or reset isSearchIndexing.
    await firstGate.open()
    await firstTask?.value
    #expect(browser.isSearchIndexing)
    #expect(browser.searchIndexBuildTaskForTesting != nil)
    #expect(!browser.isSearchIndexBuiltForTesting)

    // Changing query while build 2 is active reuses build 2 instead of spawning build 3.
    browser.setSearchQuery("still-no-match")
    #expect(await counter.get() == 2)

    // Release build 2 and verify recovery completes with the latest query.
    await secondGate.open()
    await secondTask?.value
    #expect(!browser.isSearchIndexing)
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .noResults(totalCount: 1))
  }

  @Test("Failed refresh with empty query or built index skips redundant rebuild")
  @MainActor
  func testFailedRefreshSkipsRedundantRebuild() async {
    let profile = Self.makeProfile()
    let debian = Self.makeDebianTorrent()
    let backend = SwitchableBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [debian], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    // Empty query: failed refresh must not trigger indexing.
    await backend.setOffline(true)
    #expect(await browser.performFetch(forceFullSync: true) == false)
    #expect(!browser.isSearchIndexing)
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.searchIndexBuildCountForTesting == 0)

    // Build index once, then fail another refresh after background/foreground.
    browser.setSearchQuery("debian")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.isSearchIndexBuiltForTesting)
    let buildsAfterFirst = browser.searchIndexBuildCountForTesting

    browser.setSceneActivity(.background)
    browser.setSceneActivity(.active)
    #expect(await browser.performFetch(forceFullSync: true) == false)
    #expect(!browser.isSearchIndexing)
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.searchIndexBuildCountForTesting == buildsAfterFirst)
    #expect(browser.visibleRows.map(\.id) == [debian.id])
  }

  @Test("Background interruption and cancelled foreground refresh recover cached search")
  @MainActor
  func testBackgroundInterruptionAndCancelledRefreshRecoverSearch() async {
    let profile = Self.makeProfile()
    let debian = Self.makeDebianTorrent()
    let backend = SwitchableBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [debian], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.visibleRows.map(\.id) == [debian.id])

    let firstGate = AsyncGate()
    let counter = CallCounter()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      let call = await counter.increment()
      if call == 1 {
        await firstGate.enterAndWait()
      }
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: false
        )
      }
    }

    browser.setSearchQuery("does-not-match")
    let staleTask = browser.searchIndexBuildTaskForTesting
    await firstGate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    browser.setSceneActivity(.background)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildTaskForTesting == nil)

    await backend.setFailure(URLError(.cancelled))
    browser.setSceneActivity(.active)
    // Stop the background polling loop so only the deterministic test fetch runs (activeFetchCount
    // == 1) and enters restoreInitialViewStateOnCancelIfNeeded.
    browser.stopPolling()
    #expect(await browser.performFetch(forceFullSync: true) == false)

    await firstGate.open()
    await staleTask?.value
    await browser.searchIndexBuildTaskForTesting?.value

    #expect(await counter.get() >= 2)
    #expect(!browser.isSearchIndexing)
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .noResults(totalCount: 1))
  }
}
