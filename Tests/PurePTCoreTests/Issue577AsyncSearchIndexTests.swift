import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #577 Async Single-Server Search Index")
struct Issue577AsyncSearchIndexTests {
  // MARK: - Helpers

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

  private actor RecordedFlag {
    private var value = false
    func set(_ newValue: Bool) { value = newValue }
    func get() -> Bool { value }
  }

  private actor CallCounter {
    private var count = 0
    func increment() -> Int {
      count += 1
      return count
    }
    func get() -> Int { count }
  }

  private actor MockTransferBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(sessionID: "mock", rotationCount: 0)
    private var nextResponse: TorrentDeltaResponse
    private var queuedResponses: [TorrentDeltaResponse] = []

    init(profile: ServerProfile, response: TorrentDeltaResponse) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.nextResponse = response
    }

    func setResponse(_ response: TorrentDeltaResponse) {
      nextResponse = response
    }

    func enqueueResponse(_ response: TorrentDeltaResponse) {
      queuedResponses.append(response)
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}
    func getSession() async throws -> SessionConfig { try await getSession(timeout: 15) }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(
        version: "Mock 1.0", rpcVersion: 17, downloadDir: "/downloads",
        dhtEnabled: false, pexEnabled: false, lpdEnabled: false
      )
    }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats { try await getSessionStats(timeout: 15) }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0, downloadSpeed: 0, pausedTorrentCount: 0,
        torrentCount: 0, uploadSpeed: 0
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
      nextResponse.torrents
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      if !queuedResponses.isEmpty {
        return queuedResponses.removeFirst()
      }
      return nextResponse
    }
    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      if !queuedResponses.isEmpty {
        return queuedResponses.removeFirst()
      }
      return nextResponse
    }
    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
    func addTorrent(
      metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
      filesUnwanted: [Int], canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0"), transmissionID: 0, name: "", hashString: "", isDuplicate: false)
    }
    func addTorrent(
      filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0"), transmissionID: 0, name: "", hashString: "", isDuplicate: false)
    }
    func startTorrents(ids: [TorrentID]?) async throws {}
    func stopTorrents(ids: [TorrentID]?) async throws {}
    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}
    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
    func setFilesPriority(
      torrentID: TorrentID, fileIndices: [Int], priority: TorrentFilePriority
    ) async throws {}
    func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws
    {}
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
    func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
    func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
    func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
    func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
    func updateTorrentTrackers(
      ids: [TorrentID], trackerList: String?, fallbackUpdate: TorrentTrackerUpdate,
      preferTrackerList: Bool
    ) async throws {}
  }

  private nonisolated static func isExecutingOnMainThread() -> Bool {
    Thread.isMainThread
  }

  private static func makeProfile(name: String = "Server A", host: String = "192.168.1.40")
    -> ServerProfile
  {
    ServerProfile(
      name: name,
      host: host,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "secret",
      engine: .transmission
    )
  }

  private static func makeHash(index: Int, prefix: String = "a") -> String {
    let suffix = String(format: "%08x", index)
    let padCount = max(0, 40 - prefix.count - suffix.count)
    return prefix + String(repeating: "0", count: padCount) + suffix
  }

  private static func makeTorrent(
    index: Int,
    name: String,
    downloadDir: String = "/downloads/linux",
    status: TorrentStatus = .stopped,
    prefix: String = "a",
    errorString: String = "",
    labels: [String] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(makeHash(index: index, prefix: prefix)),
      transmissionID: index + 1,
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: errorString.isEmpty ? 0 : 3,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: 1_735_000_000 + TimeInterval(index),
      trackerStats: [],
      labels: labels,
      sizeWhenDone: 1_000_000
    )
  }

  private static func makeDebianTransfers(count: Int) -> [Torrent] {
    (0..<count).map { index in
      makeTorrent(
        index: index,
        name: "debian-linux-arm64-test-\(index).iso",
        downloadDir: "/downloads/linux",
        status: .stopped
      )
    }
  }

  // MARK: - Tests

  @Test("Large list first search returns immediately, builds off main actor, and reuses build")
  @MainActor
  func testLargeListFirstSearchAsyncAndReuse() async {
    let count = 5_000
    let torrents = Self.makeDebianTransfers(count: count)
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: torrents, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.visibleRows.count == count)
    #expect(!browser.isSearchIndexBuiltForTesting)

    let gate = AsyncGate()
    let ranOnMainThread = RecordedFlag()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      if Self.isExecutingOnMainThread() {
        await ranOnMainThread.set(true)
      }
      await gate.enterAndWait()
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }

    let clock = ContinuousClock()
    let firstStart = clock.now
    browser.setSearchQuery("d")
    let firstDuration = firstStart.duration(to: clock.now)

    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == count)
    // First query must return without doing the full 5,000-row redaction/folding synchronously.
    #expect(firstDuration < .milliseconds(500))

    await gate.waitUntilEntered()
    #expect(!(await ranOnMainThread.get()))

    // Typing additional characters while indexing must reuse the single in-flight build.
    browser.setSearchQuery("de")
    browser.setSearchQuery("deb")
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.isSearchIndexing)
    #expect(browser.viewState == .populated)

    await gate.open()
    await browser.searchIndexBuildTaskForTesting?.value

    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.visibleRows.count == count)
    #expect(browser.viewState == .populated)

    // Subsequent queries hit the cached index immediately without scheduling a rebuild.
    browser.setSearchQuery("debi")
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.count == count)
    browser.setSearchQuery("test-4999")
    #expect(browser.visibleRows.count == 1)
    #expect(browser.visibleRows.first?.name == "debian-linux-arm64-test-4999.iso")
  }

  @Test("Full refresh after clearing search invalidates index without rebuilding")
  @MainActor
  func testFullRefreshAfterClearingSearchDoesNotRebuild() async {
    let count = 5_000
    let torrents = Self.makeDebianTransfers(count: count)
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: torrents, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    browser.setSearchQuery("debian")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.visibleRows.count == count)

    browser.setSearchQuery("")
    #expect(browser.visibleRows.count == count)

    let refreshed = Self.makeDebianTransfers(count: count)
    await backend.setResponse(TorrentDeltaResponse(torrents: refreshed, removedIDs: []))
    #expect(await browser.performFetch(forceFullSync: true))

    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.visibleRows.count == count)

    // Searching again after the full refresh builds off the main actor once.
    browser.setSearchQuery("debian")
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == 2)
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.count == count)
  }

  @Test("Full refresh while search is active invalidates and rebuilds off main actor")
  @MainActor
  func testFullRefreshWhileSearchActiveRebuildsAsync() async {
    let initial = Self.makeDebianTransfers(count: 200)
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: initial, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    browser.setSearchQuery("debian")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.count == 200)
    #expect(browser.searchIndexBuildCountForTesting == 1)

    let updated = (0..<50).map { index in
      Self.makeTorrent(
        index: index,
        name: "debian-updated-\(index).iso",
        prefix: "b"
      )
    }
    await backend.setResponse(TorrentDeltaResponse(torrents: updated, removedIDs: []))
    #expect(await browser.performFetch(forceFullSync: true))

    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == 2)
    // Stale rows from the previous snapshot must be pruned immediately during rebuild.
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .loading)

    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.count == 50)
    #expect(browser.visibleRows.allSatisfy { $0.name.hasPrefix("debian-updated-") })

    // A stale .noResults(totalCount: 50) must also transition to .loading on a full sync.
    browser.setSearchQuery("no-match-anywhere")
    #expect(browser.viewState == .noResults(totalCount: 50))
    let gate = AsyncGate()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      await gate.enterAndWait()
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }
    let third = (0..<12).map { index in
      Self.makeTorrent(index: index, name: "debian-third-\(index).iso", prefix: "c")
    }
    await backend.setResponse(TorrentDeltaResponse(torrents: third, removedIDs: []))
    #expect(await browser.performFetch(forceFullSync: true))
    await gate.waitUntilEntered()
    #expect(browser.isSearchIndexing)
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .loading)
    await gate.open()
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.viewState == .noResults(totalCount: 12))
  }

  @Test("Incremental delta updates built index and coalesces deltas during in-flight build")
  @MainActor
  func testDeltaUpdatesAndBuffersDuringInFlightBuild() async {
    let initial = (0..<20).map { index in
      Self.makeTorrent(index: index, name: "alpha-\(index).iso")
    }
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: initial, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    // Built index receives incremental delta updates without rebuilding.
    browser.setSearchQuery("alpha")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.count == 20)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.searchIndexIncrementalUpdateCountForTesting == 0)

    let renamed = Self.makeTorrent(index: 0, name: "omega-0.iso")
    let added = Self.makeTorrent(index: 20, name: "alpha-new-20.iso")
    let removedID = TorrentID(Self.makeHash(index: 1))
    await backend.enqueueResponse(
      TorrentDeltaResponse(torrents: [renamed, added], removedIDs: [removedID])
    )
    #expect(await browser.performFetch(forceFullSync: false))

    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(browser.searchIndexBuildCountForTesting == 1)
    #expect(browser.searchIndexIncrementalUpdateCountForTesting == 1)
    #expect(browser.visibleRows.count == 19)
    #expect(browser.visibleRows.contains { $0.name == "alpha-new-20.iso" })
    #expect(!browser.visibleRows.contains { $0.name == "omega-0.iso" })

    // Mid-build deltas must coalesce without cancelling/restarting the in-flight build.
    browser.setSearchQuery("")
    await backend.setResponse(TorrentDeltaResponse(torrents: initial, removedIDs: []))
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)

    let buildGate = AsyncGate()
    let callCounter = CallCounter()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      _ = await callCounter.increment()
      await buildGate.enterAndWait()
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }

    let buildsBefore = browser.searchIndexBuildCountForTesting
    let incrementalBefore = browser.searchIndexIncrementalUpdateCountForTesting
    browser.setSearchQuery("special")
    await buildGate.waitUntilEntered()
    let inFlightTask = browser.searchIndexBuildTaskForTesting

    // Delta 1: add special-temp and special-delta-hit, remove index 5.
    let tempAdded = Self.makeTorrent(index: 98, name: "special-temp.iso")
    let matchingAddition = Self.makeTorrent(index: 99, name: "special-delta-hit.iso")
    let removedFiveID = TorrentID(Self.makeHash(index: 5))
    await backend.enqueueResponse(
      TorrentDeltaResponse(
        torrents: [tempAdded, matchingAddition],
        removedIDs: [removedFiveID]
      )
    )
    #expect(await browser.performFetch(forceFullSync: false))

    // Delta 2: remove special-temp (update-then-remove) and re-add index 5 (remove-then-re-add).
    let readdedFive = Self.makeTorrent(index: 5, name: "special-readded.iso")
    await backend.enqueueResponse(
      TorrentDeltaResponse(
        torrents: [readdedFive],
        removedIDs: [tempAdded.id]
      )
    )
    #expect(await browser.performFetch(forceFullSync: false))

    // Original in-flight build must still be the only build scheduled.
    #expect(browser.searchIndexBuildCountForTesting == buildsBefore + 1)
    #expect(await callCounter.get() == 1)
    #expect(browser.isSearchIndexing)

    await buildGate.open()
    await inFlightTask?.value
    await browser.searchIndexBuildTaskForTesting?.value

    #expect(browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.searchIndexBuildCountForTesting == buildsBefore + 1)
    #expect(browser.searchIndexIncrementalUpdateCountForTesting > incrementalBefore)
    #expect(browser.visibleRows.map(\.name) == ["special-delta-hit.iso", "special-readded.iso"])
  }

  @Test("Changing servers during indexing drops stale server index")
  @MainActor
  func testChangingServersDuringIndexingDropsStaleResult() async {
    let serverA = Self.makeProfile(name: "Server A", host: "192.168.1.40")
    let serverB = Self.makeProfile(name: "Server B", host: "192.168.1.41")
    let serverATorrents = Self.makeDebianTransfers(count: 5_000)
    let serverBTorrents = (0..<10).map { index in
      Self.makeTorrent(index: index, name: "ubuntu-server-\(index).iso", prefix: "b")
    }
    let backendA = MockTransferBackend(
      profile: serverA,
      response: TorrentDeltaResponse(torrents: serverATorrents, removedIDs: [])
    )
    let backendB = MockTransferBackend(
      profile: serverB,
      response: TorrentDeltaResponse(torrents: serverBTorrents, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { profile in
        profile.id == serverA.id ? backendA : backendB
      },
      initialSceneActivity: .inactive
    )

    browser.configureServer(serverA)
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.visibleRows.count == 5_000)

    let serverAGate = AsyncGate()
    let buildCounter = CallCounter()
    let staleBuildCompleted = RecordedFlag()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      let call = await buildCounter.increment()
      if call == 1 {
        await serverAGate.enterAndWait()
        // Intentionally build and return Server A's complete index even after cancellation.
        let built = L10n.withLanguageMode(languageMode) {
          TransferSearchIndex.build(
            from: snapshot,
            localeIdentifier: localeID,
            respectCancellation: false
          )
        }
        await staleBuildCompleted.set(true)
        return built
      }
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }

    browser.setSearchQuery("debian")
    let staleTask = browser.searchIndexBuildTaskForTesting
    await serverAGate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    // Switch to Server B while Server A's 5,000-row index is still building.
    browser.configureServer(serverB)
    #expect(!browser.isSearchIndexing)
    #expect(!browser.isSearchIndexBuiltForTesting)

    #expect(await browser.performFetch(forceFullSync: true))
    // Release Server A's stale index and confirm it cannot contaminate Server B.
    await serverAGate.open()
    await staleTask?.value
    await browser.searchIndexBuildTaskForTesting?.value

    #expect(await staleBuildCompleted.get())
    #expect(browser.visibleRows.isEmpty)
    #expect(browser.viewState == .noResults(totalCount: 10))

    browser.setSearchQuery("ubuntu")
    #expect(browser.visibleRows.count == 10)
    #expect(browser.visibleRows.allSatisfy { $0.name.hasPrefix("ubuntu-server-") })
  }

  @Test("Language changes invalidate stale index and avoid synchronous rebuilds")
  @MainActor
  func testLanguageChangeInvalidatesStaleWork() async {
    let untitled = Self.makeTorrent(index: 0, name: "   ", downloadDir: "/downloads")
    let named = Self.makeTorrent(index: 1, name: "linux.iso", downloadDir: "/downloads")
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [untitled, named], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    // Index in English.
    await L10n.withLanguageMode(.english) {
      browser.setSearchQuery("Untitled Torrent")
      await browser.searchIndexBuildTaskForTesting?.value
      #expect(browser.isSearchIndexBuiltForTesting)
      #expect(browser.visibleRows.count == 1)
    }

    // Switch to Spanish while search is active -> invalidates and rebuilds off main actor.
    await L10n.withLanguageMode(.spanish) {
      browser.refreshLocalization()
      #expect(!browser.isSearchIndexBuiltForTesting)
      #expect(browser.isSearchIndexing)
      await browser.searchIndexBuildTaskForTesting?.value
      #expect(browser.isSearchIndexBuiltForTesting)
      #expect(browser.visibleRows.isEmpty)

      browser.setSearchQuery("Sin título")
      #expect(browser.visibleRows.count == 1)
    }

    // Clearing search then changing language invalidates without rebuilding.
    let buildsBeforeClearLocaleChange = browser.searchIndexBuildCountForTesting
    L10n.withLanguageMode(.english) {
      browser.setSearchQuery("")
      browser.refreshLocalization()
      #expect(!browser.isSearchIndexBuiltForTesting)
      #expect(!browser.isSearchIndexing)
      #expect(browser.searchIndexBuildCountForTesting == buildsBeforeClearLocaleChange)
    }

    // Delta arriving under a different locale invalidates instead of rebuilding synchronously.
    await L10n.withLanguageMode(.english) {
      browser.setSearchQuery("linux")
      await browser.searchIndexBuildTaskForTesting?.value
      #expect(browser.isSearchIndexBuiltForTesting)
    }
    let buildsBeforeDeltaLocaleChange = browser.searchIndexBuildCountForTesting
    await backend.enqueueResponse(
      TorrentDeltaResponse(
        torrents: [Self.makeTorrent(index: 2, name: "linux-delta.iso")],
        removedIDs: []
      )
    )
    await L10n.withLanguageMode(.spanish) {
      #expect(await browser.performFetch(forceFullSync: false))
      #expect(!browser.isSearchIndexBuiltForTesting)
      #expect(browser.isSearchIndexing)
      #expect(browser.searchIndexBuildCountForTesting == buildsBeforeDeltaLocaleChange + 1)
      await browser.searchIndexBuildTaskForTesting?.value
      #expect(browser.visibleRows.count == 2)
    }
  }

  @Test("Language change during in-flight indexing drops stale locale result")
  @MainActor
  func testLanguageChangeDuringIndexingDropsStaleResult() async {
    let untitled = Self.makeTorrent(index: 0, name: "   ")
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [untitled], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    let englishGate = AsyncGate()
    let counter = CallCounter()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      let call = await counter.increment()
      if call == 1 {
        await englishGate.enterAndWait()
        return L10n.withLanguageMode(languageMode) {
          TransferSearchIndex.build(
            from: snapshot,
            localeIdentifier: localeID,
            respectCancellation: false
          )
        }
      }
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }

    var englishTask: Task<Void, Never>?
    L10n.withLanguageMode(.english) {
      browser.setSearchQuery("Sin título")
      englishTask = browser.searchIndexBuildTaskForTesting
    }
    await englishGate.waitUntilEntered()

    await L10n.withLanguageMode(.spanish) {
      browser.refreshLocalization()
      await englishGate.open()
      await englishTask?.value
      await browser.searchIndexBuildTaskForTesting?.value
      #expect(browser.isSearchIndexBuiltForTesting)
      #expect(browser.visibleRows.count == 1)
    }
  }

  @Test("Off-main-actor index build preserves passkey and secret redaction")
  @MainActor
  func testAsyncIndexRedactsSensitiveFields() async {
    let secretTorrent = Self.makeTorrent(
      index: 0,
      name: "https://pt.example/file?passkey=namesecret",
      downloadDir: "https://pt.example/dir?passkey=dirsecret",
      errorString: "https://pt.example/announce?passkey=errorsecret",
      labels: ["passkey=labelsecret", "Featured"]
    )
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [secretTorrent], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    browser.setSearchQuery("featured")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.count == 1)

    for leaked in ["namesecret", "dirsecret", "errorsecret", "labelsecret"] {
      browser.setSearchQuery(leaked)
      #expect(browser.visibleRows.isEmpty)
    }
  }

  @Test("Clearing search during indexing cancels build and restores unfiltered rows")
  @MainActor
  func testClearSearchCancelsInFlightBuild() async {
    let torrents = Self.makeDebianTransfers(count: 100)
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: torrents, removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    let gate = AsyncGate()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      await gate.enterAndWait()
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: false
        )
      }
    }

    browser.setSearchQuery("debian")
    let buildTask = browser.searchIndexBuildTaskForTesting
    await gate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    browser.clearFiltersAndSearch()
    #expect(!browser.isSearchIndexing)
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.visibleRows.count == 100)

    await gate.open()
    await buildTask?.value
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(!browser.isSearchIndexing)
    #expect(browser.visibleRows.count == 100)
  }

  @Test("Empty snapshot skips search indexing and shows empty state")
  @MainActor
  func testEmptySnapshotSkipsIndexing() async {
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))

    browser.setSearchQuery("debian")
    #expect(!browser.isSearchIndexing)
    #expect(!browser.isSearchIndexBuiltForTesting)
    #expect(browser.searchIndexBuildCountForTesting == 0)
    #expect(browser.viewState == .empty)
    #expect(browser.visibleRows.isEmpty)
  }

  @Test("Filter and policy updates during indexing prune and refresh retained rows")
  @MainActor
  func testFilterAndPolicyUpdatesWhileIndexing() async {
    let activeSeed = Torrent(
      id: TorrentID(Self.makeHash(index: 0)),
      transmissionID: 1,
      name: "seed-0.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 500_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads/linux",
      addedDate: 1_735_000_000,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      sizeWhenDone: 1_000_000
    )
    let stoppedItem = Self.makeTorrent(index: 1, name: "stopped-1.iso", status: .stopped)
    let profile = Self.makeProfile()
    let backend = MockTransferBackend(
      profile: profile,
      response: TorrentDeltaResponse(torrents: [activeSeed, stoppedItem], removedIDs: [])
    )
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.visibleRows.count == 2)

    let gate = AsyncGate()
    browser.searchIndexBuilderForTesting = { snapshot, localeID, languageMode in
      await gate.enterAndWait()
      return L10n.withLanguageMode(languageMode) {
        TransferSearchIndex.build(
          from: snapshot,
          localeIdentifier: localeID,
          respectCancellation: true
        )
      }
    }

    browser.setSearchQuery("iso")
    await gate.waitUntilEntered()
    #expect(browser.isSearchIndexing)

    // Filtering to .seeding must immediately prune the stopped row.
    browser.setFilter(.seeding)
    #expect(browser.visibleRows.map(\.id) == [activeSeed.id])

    // Toggling H&R policy must refresh retained row evaluations immediately.
    #expect(browser.visibleRows.first?.hitAndRunEvaluation.isProtected == false)
    let strictPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 10.0
      ),
      privateTorrentsOnly: false
    )
    browser.updateHitAndRunPolicy(strictPolicy)
    #expect(browser.visibleRows.first?.hitAndRunEvaluation.isProtected == true)

    await gate.open()
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.map(\.id) == [activeSeed.id])
  }
}
