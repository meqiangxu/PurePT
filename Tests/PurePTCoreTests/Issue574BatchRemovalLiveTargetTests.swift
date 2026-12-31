import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #574 Batch Removal Live Target Binding")
struct Issue574BatchRemovalLiveTargetTests {
  private static func makeProfile(
    name: String = "Home NAS",
    engine: EngineKind = .transmission,
    password: String = "secret-\(UUID().uuidString)"
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: "10.0.0.5",
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: password,
      engine: engine
    )
  }

  private static func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    downloadDir: String = "/downloads",
    seedingSeconds: Int64 = 360_000,
    uploadRatio: Double = 2.0,
    isPrivate: Bool = false,
    addedDate: TimeInterval = 1_700_000_000,
    files: [TorrentFile] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: status == .seed ? 1024 : 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(1_000_000 * uploadRatio),
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce?passkey=supersecret123",
          host: "tracker.example.org",
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          nextAnnounceTime: 1_700_003_600,
          seederCount: 5,
          leecherCount: 1,
          downloadCount: 20,
          hasAnnounced: true
        )
      ],
      files: files,
      isPrivate: isPrivate,
      secondsSeeding: seedingSeconds
    )
  }

  private actor StubLiveTargetBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "session-1",
      rotationCount: 0
    )

    var sessionConfig: SessionConfig
    var torrents: [Torrent]
    var fileLists: [TorrentID: [TorrentFile]]
    var fetchError: (any Error & Sendable)?
    var failSessionRead = false
    private var getTorrentsCallCount = 0
    private var getTorrentsHook: (@Sendable (Int) -> [Torrent]?)?

    private(set) var removedCalls: [(ids: [TorrentID], deleteLocalData: Bool)] = []
    private(set) var startedIDs: [[TorrentID]] = []
    private(set) var stoppedIDs: [[TorrentID]] = []

    init(
      profile: ServerProfile,
      torrents: [Torrent] = [],
      fileLists: [TorrentID: [TorrentFile]] = [:]
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.torrents = torrents
      self.fileLists = fileLists
      self.sessionConfig = SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func setTorrents(_ next: [Torrent]) { torrents = next }
    func setFileLists(_ next: [TorrentID: [TorrentFile]]) { fileLists = next }
    func setFetchError(_ error: (any Error & Sendable)?) { fetchError = error }
    func setFailSessionRead(_ fail: Bool) { failSessionRead = fail }
    func setGetTorrentsHook(_ hook: @escaping @Sendable (Int) -> [Torrent]?) {
      getTorrentsHook = hook
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func getSession() async throws -> SessionConfig {
      if let fetchError { throw fetchError }
      if failSessionRead { throw TransmissionRPCError.networkError("session unavailable") }
      return sessionConfig
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }

    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}

    func getSessionStats() async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: torrents.count,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: torrents.count,
        uploadSpeed: 0
      )
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      try await getSessionStats()
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      torrents.map(FleetTorrentSummary.init(torrent:))
    }

    func portTest() async throws -> Bool { true }

    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if let fetchError { throw fetchError }
      getTorrentsCallCount += 1
      if let override = getTorrentsHook?(getTorrentsCallCount) {
        torrents = override
      }
      guard let ids else { return torrents }
      let set = Set(ids)
      return torrents.filter { set.contains($0.id) }
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: try await getTorrents(
          ids: nil,
          includeFiles: false,
          includeFileStats: nil,
          includePeers: false,
          includePieces: false
        ),
        removedIDs: [],
        sessionStats: nil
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

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
      var result: [TorrentID: [TorrentFile]] = [:]
      for id in ids {
        if let list = fileLists[id] {
          result[id] = list
        }
      }
      return result
    }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID(String(repeating: "a", count: 40)),
        transmissionID: 1,
        name: "added.iso",
        hashString: String(repeating: "a", count: 40),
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
        id: TorrentID(String(repeating: "b", count: 40)),
        transmissionID: 1,
        name: "magnet.iso",
        hashString: String(repeating: "b", count: 40),
        isDuplicate: false
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {
      startedIDs.append(ids ?? [])
    }

    func stopTorrents(ids: [TorrentID]?) async throws {
      stoppedIDs.append(ids ?? [])
    }

    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}

    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
      removedCalls.append((ids: ids, deleteLocalData: deleteLocalData))
    }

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

  @Test("Changed removal shows live name, blocks execution, and stays blocked on mode switch")
  @MainActor
  func testChangedTargetBeforePreviewAndSwitchToDeleteData() async throws {
    let profile = Self.makeProfile()
    let hash = String(repeating: "a", count: 40)
    let files = [TorrentFile(name: "movie.mkv", length: 1_000_000, bytesCompleted: 1_000_000)]
    let replacement = Self.makeTorrent(
      hash: hash,
      name: "Replacement",
      addedDate: 1_700_010_000,
      files: files
    )
    let backend = StubLiveTargetBackend(
      profile: profile,
      torrents: [replacement],
      fileLists: [replacement.id: files]
    )
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) }
    )
    let staleTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: replacement.id,
      name: "Original",
      observedStatus: .seed
    )

    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false),
      targets: [staleTarget]
    )
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview state")
      return
    }
    let item = try #require(preview.serverGroups.first?.items.first)
    #expect(item.target.redactedName == "Replacement")
    #expect(item.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(preview.originalTargets.first?.redactedName == "Original")
    #expect(!preview.canExecute)
    #expect(await coordinator.executeConfirmedPreview() == nil)
    #expect(await backend.removedCalls.isEmpty)

    await coordinator.switchRemovalDeleteLocalData(true)
    guard case .preview(let deletePreview) = coordinator.state else {
      Issue.record("Expected delete-data preview state")
      return
    }
    let deleteItem = try #require(deletePreview.serverGroups.first?.items.first)
    #expect(deletePreview.action == .remove(deleteLocalData: true))
    #expect(deleteItem.target.redactedName == "Replacement")
    #expect(deleteItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(deletePreview.originalTargets.first?.redactedName == "Original")
    #expect(!deletePreview.canExecute)
    #expect(await coordinator.executeConfirmedPreview() == nil)
    #expect(await backend.removedCalls.isEmpty)

    await coordinator.switchRemovalDeleteLocalData(false)
    guard case .preview(let backPreview) = coordinator.state else {
      Issue.record("Expected task-only preview state")
      return
    }
    let backItem = try #require(backPreview.serverGroups.first?.items.first)
    #expect(backItem.target.redactedName == "Replacement")
    #expect(backItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!backPreview.canExecute)
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Retry after outage detects replacement under same hash and blocks removal")
  @MainActor
  func testRetryAfterOutageBlocksReplacement() async throws {
    let profile = Self.makeProfile()
    let hash = String(repeating: "c", count: 40)
    let files = [TorrentFile(name: "show.mkv", length: 1_000_000, bytesCompleted: 1_000_000)]
    let replacement = Self.makeTorrent(hash: hash, name: "Replacement", files: files)
    let backend = StubLiveTargetBackend(
      profile: profile,
      torrents: [replacement],
      fileLists: [replacement.id: files]
    )
    await backend.setFetchError(TransmissionRPCError.networkError("offline"))
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) }
    )
    let originalTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: replacement.id,
      name: "Original",
      observedStatus: .seed
    )

    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false),
      targets: [originalTarget]
    )
    guard case .preview(let offlinePreview) = coordinator.state else {
      Issue.record("Expected offline preview")
      return
    }
    #expect(!offlinePreview.canExecute)
    #expect(offlinePreview.serverGroups.first?.items.first?.target.redactedName == "Original")

    await backend.setFetchError(nil)
    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false),
      targets: [originalTarget],
      isRetryPreview: true
    )
    guard case .preview(let retryPreview) = coordinator.state else {
      Issue.record("Expected retry preview")
      return
    }
    let retryItem = try #require(retryPreview.serverGroups.first?.items.first)
    #expect(retryItem.target.redactedName == "Replacement")
    #expect(retryItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!retryPreview.canExecute)
    #expect(await backend.removedCalls.isEmpty)

    // Recheck inside retry preview must keep the original selection baseline.
    await coordinator.prepareRetryForFailedItems()
    guard case .preview(let rechecked) = coordinator.state else {
      Issue.record("Expected rechecked preview")
      return
    }
    let recheckedItem = try #require(rechecked.serverGroups.first?.items.first)
    #expect(recheckedItem.target.redactedName == "Replacement")
    #expect(recheckedItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!rechecked.canExecute)
    #expect(await backend.removedCalls.isEmpty)

    // Switching the retry preview to delete remote data must stay blocked as well.
    await coordinator.switchRemovalDeleteLocalData(true)
    guard case .preview(let deleteRetry) = coordinator.state else {
      Issue.record("Expected delete-data retry preview")
      return
    }
    let deleteRetryItem = try #require(deleteRetry.serverGroups.first?.items.first)
    #expect(deleteRetryItem.target.redactedName == "Replacement")
    #expect(deleteRetryItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!deleteRetry.canExecute)
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Changed target is treated as a live sibling during delete-data collision checks")
  @MainActor
  func testChangedTargetProtectsSharedPayloadSibling() async throws {
    let profile = Self.makeProfile()
    let sharedFiles = [
      TorrentFile(name: "shared.mkv", length: 1_000_000, bytesCompleted: 1_000_000)
    ]
    let changed = Self.makeTorrent(
      hash: String(repeating: "1", count: 40),
      name: "Replacement",
      downloadDir: "/downloads",
      files: sharedFiles
    )
    let sharedSibling = Self.makeTorrent(
      hash: String(repeating: "2", count: 40),
      name: "SharedSibling",
      downloadDir: "/downloads",
      files: sharedFiles
    )
    let independentFiles = [
      TorrentFile(name: "independent.mkv", length: 1_000_000, bytesCompleted: 1_000_000)
    ]
    let independent = Self.makeTorrent(
      hash: String(repeating: "3", count: 40),
      name: "Independent",
      downloadDir: "/other",
      files: independentFiles
    )
    let backend = StubLiveTargetBackend(
      profile: profile,
      torrents: [changed, sharedSibling, independent],
      fileLists: [
        changed.id: sharedFiles,
        sharedSibling.id: sharedFiles,
        independent.id: independentFiles,
      ]
    )
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) }
    )
    let targets = [
      MobileBatchTarget(serverID: profile.id, torrentID: changed.id, name: "Original"),
      MobileBatchTarget(serverID: profile.id, torrentID: sharedSibling.id, name: "SharedSibling"),
      MobileBatchTarget(serverID: profile.id, torrentID: independent.id, name: "Independent"),
    ]

    await coordinator.preparePreview(action: .remove(deleteLocalData: true), targets: targets)
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    let items = Dictionary(
      uniqueKeysWithValues: (preview.serverGroups.first?.items ?? []).map { ($0.id, $0) }
    )
    #expect(items[changed.scopedID(in: profile.id)]?.target.redactedName == "Replacement")
    #expect(
      items[changed.scopedID(in: profile.id)]?.disposition
        == .blocked(.targetChanged(previousName: "Original"))
    )
    let siblingItem = try #require(items[sharedSibling.scopedID(in: profile.id)])
    let hasCollision = siblingItem.blockReasons.contains { reason in
      if case .crossSeedCollision = reason { return true }
      return false
    }
    #expect(hasCollision)
    #expect(items[independent.scopedID(in: profile.id)]?.isEligible == true)

    let result = await coordinator.executeConfirmedPreview()
    #expect(result?.succeededCount == 1)
    #expect(result?.blockedCount == 2)
    #expect(result?.retryableTargets.isEmpty == true)
    let calls = await backend.removedCalls
    #expect(calls.count == 1)
    #expect(calls.first?.ids == [independent.id])
    #expect(calls.first?.deleteLocalData == true)
  }

  @Test("Changed target redacts server secrets and preserves H&R warnings")
  @MainActor
  func testChangedTargetRedactsSecretsAndPreservesHRWarning() async throws {
    let profile = Self.makeProfile(password: "bluebird")
    let hash = String(repeating: "d", count: 40)
    let protectedReplacement = Self.makeTorrent(
      hash: hash,
      name: "Replacement-bluebird",
      seedingSeconds: 120,
      uploadRatio: 0.01,
      isPrivate: true
    )
    let backend = StubLiveTargetBackend(profile: profile, torrents: [protectedReplacement])
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: policy) }
    )
    let staleTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: protectedReplacement.id,
      name: "Original-bluebird"
    )

    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false),
      targets: [staleTarget]
    )
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    let item = try #require(preview.serverGroups.first?.items.first)
    #expect(item.target.redactedName == "Replacement-REDACTED")
    #expect(item.blockReason == .targetChanged(previousName: "Original-REDACTED"))
    #expect(!item.blockReason.debugDescription.contains("bluebird"))
    let hasHRWarning = item.blockReasons.contains { reason in
      if case .hitAndRunRemovalWarning = reason { return true }
      return false
    }
    #expect(hasHRWarning)
    #expect(!preview.canExecute)
    #expect(await backend.removedCalls.isEmpty)

    L10n.withLanguageMode(.english) {
      let description = item.blockReason?.localizedDescription ?? ""
      #expect(description.contains("Original-REDACTED"))
      #expect(!description.contains("bluebird"))
    }
  }

  @Test("Changed target on resume with disconnected PT check never becomes retryable")
  @MainActor
  func testChangedTargetNotConvertedToRetryableOnDisconnectedResume() async throws {
    let failingProfile = Self.makeProfile(name: "Flaky NAS")
    let healthyProfile = Self.makeProfile(name: "Healthy NAS")
    let changed = Self.makeTorrent(
      hash: String(repeating: "e", count: 40),
      name: "Replacement",
      status: .stopped
    )
    let unchanged = Self.makeTorrent(
      hash: String(repeating: "f", count: 40),
      name: "Unchanged",
      status: .stopped
    )
    let healthy = Self.makeTorrent(
      hash: String(repeating: "9", count: 40),
      name: "Healthy",
      status: .stopped
    )
    let failingBackend = StubLiveTargetBackend(
      profile: failingProfile,
      torrents: [changed, unchanged]
    )
    let healthyBackend = StubLiveTargetBackend(profile: healthyProfile, torrents: [healthy])
    await failingBackend.setFailSessionRead(true)

    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { id in
        if id == failingProfile.id {
          return MobileBatchResolvedServer(profile: failingProfile, backend: failingBackend)
        }
        return MobileBatchResolvedServer(profile: healthyProfile, backend: healthyBackend)
      }
    )
    let unchangedTarget = MobileBatchTarget(
      serverID: failingProfile.id,
      torrentID: unchanged.id,
      name: "Unchanged"
    )
    let targets = [
      MobileBatchTarget(serverID: failingProfile.id, torrentID: changed.id, name: "Original"),
      unchangedTarget,
      MobileBatchTarget(serverID: healthyProfile.id, torrentID: healthy.id, name: "Healthy"),
    ]

    await coordinator.preparePreview(action: .resume, targets: targets)
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    let failingGroup = try #require(
      preview.serverGroups.first { $0.serverID == failingProfile.id }
    )
    let changedItem = try #require(
      failingGroup.items.first { $0.id == changed.scopedID(in: failingProfile.id) }
    )
    #expect(changedItem.target.redactedName == "Replacement")
    #expect(changedItem.blockReason == .targetChanged(previousName: "Original"))
    #expect(preview.canExecute)

    let result = await coordinator.executeConfirmedPreview()
    #expect(result?.succeededCount == 1)
    #expect(result?.blockedCount == 1)
    #expect(result?.failedCount == 1)
    #expect(result?.retryableTargets == [unchangedTarget])
    #expect(await failingBackend.startedIDs.isEmpty)
    #expect(await healthyBackend.startedIDs == [[healthy.id]])
  }

  @Test("Renaming live task to empty string shows localized fallback and blocks removal")
  @MainActor
  func testChangedTargetToEmptyNameBlocksRemoval() async throws {
    let profile = Self.makeProfile()
    let hash = String(repeating: "4", count: 40)
    let renamedEmpty = Self.makeTorrent(hash: hash, name: "   ")
    let backend = StubLiveTargetBackend(profile: profile, torrents: [renamedEmpty])
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) }
    )
    let staleTarget = MobileBatchTarget(
      serverID: profile.id,
      torrentID: renamedEmpty.id,
      name: "Original"
    )

    await coordinator.preparePreview(
      action: .remove(deleteLocalData: false),
      targets: [staleTarget]
    )
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    let item = try #require(preview.serverGroups.first?.items.first)
    #expect(item.target.redactedName == L10n.string("Untitled Torrent"))
    #expect(item.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!preview.canExecute)
    #expect(await backend.removedCalls.isEmpty)
  }

  @Test("Replacement between delete-data narrowing passes blocks deletion and protects siblings")
  @MainActor
  func testReplacementBetweenDeleteDataNarrowingPasses() async throws {
    let profile = Self.makeProfile()
    let sharedFiles = [
      TorrentFile(name: "shared.mkv", length: 1_000_000, bytesCompleted: 1_000_000)
    ]
    let restrictedFiles = [
      TorrentFile(name: "hr.mkv", length: 1_000_000, bytesCompleted: 1_000_000)
    ]
    let restricted = Self.makeTorrent(
      hash: String(repeating: "1", count: 40),
      name: "ProtectedHR",
      downloadDir: "/hr",
      seedingSeconds: 120,
      uploadRatio: 0.01,
      isPrivate: true,
      files: restrictedFiles
    )
    let original = Self.makeTorrent(
      hash: String(repeating: "2", count: 40),
      name: "Original",
      downloadDir: "/shared",
      addedDate: 1_700_000_000,
      files: sharedFiles
    )
    let replaced = Self.makeTorrent(
      hash: String(repeating: "2", count: 40),
      name: "Replacement",
      downloadDir: "/shared",
      addedDate: 1_700_010_000,
      files: sharedFiles
    )
    let sibling = Self.makeTorrent(
      hash: String(repeating: "3", count: 40),
      name: "Sibling",
      downloadDir: "/shared",
      files: sharedFiles
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )

    // Case 1: Name and payload replaced between pass 1 and pass 2 of delete-data narrowing.
    let backend = StubLiveTargetBackend(
      profile: profile,
      torrents: [restricted, original, sibling],
      fileLists: [
        restricted.id: restrictedFiles,
        original.id: sharedFiles,
        sibling.id: sharedFiles,
      ]
    )
    await backend.setGetTorrentsHook { callCount in
      callCount == 2 ? [restricted, replaced, sibling] : nil
    }
    let coordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) },
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: policy) }
    )
    let targets = [
      MobileBatchTarget(serverID: profile.id, torrentID: restricted.id, name: "ProtectedHR"),
      MobileBatchTarget(serverID: profile.id, torrentID: original.id, name: "Original"),
      MobileBatchTarget(serverID: profile.id, torrentID: sibling.id, name: "Sibling"),
    ]
    await coordinator.preparePreview(action: .remove(deleteLocalData: true), targets: targets)
    guard case .preview(let preview) = coordinator.state else {
      Issue.record("Expected preview")
      return
    }
    let items = Dictionary(
      uniqueKeysWithValues: (preview.serverGroups.first?.items ?? []).map { ($0.id, $0) }
    )
    #expect(items[replaced.scopedID(in: profile.id)]?.target.redactedName == "Replacement")
    #expect(
      items[replaced.scopedID(in: profile.id)]?.disposition
        == .blocked(.targetChanged(previousName: "Original"))
    )
    let siblingItem = try #require(items[sibling.scopedID(in: profile.id)])
    #expect(!siblingItem.isEligible)
    #expect(
      siblingItem.blockReasons.contains { reason in
        if case .crossSeedCollision = reason { return true }
        return false
      }
    )
    #expect(!preview.canExecute)
    #expect(await coordinator.executeConfirmedPreview() == nil)
    #expect(await backend.removedCalls.isEmpty)

    // Case 2: Same name but different addedDate between pass 1 and pass 2 must also block.
    let sameNameReplacement = Self.makeTorrent(
      hash: original.id.rawValue,
      name: "Original",
      downloadDir: "/shared",
      addedDate: 1_700_020_000,
      files: sharedFiles
    )
    let sameNameBackend = StubLiveTargetBackend(
      profile: profile,
      torrents: [restricted, original],
      fileLists: [
        restricted.id: restrictedFiles,
        original.id: sharedFiles,
      ]
    )
    await sameNameBackend.setGetTorrentsHook { callCount in
      callCount == 2 ? [restricted, sameNameReplacement] : nil
    }
    let sameNameCoordinator = MobileBatchActionCoordinator(
      resolveServer: { _ in
        MobileBatchResolvedServer(profile: profile, backend: sameNameBackend)
      },
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: policy) }
    )
    await sameNameCoordinator.preparePreview(
      action: .remove(deleteLocalData: true),
      targets: Array(targets.prefix(2))
    )
    guard case .preview(let sameNamePreview) = sameNameCoordinator.state else {
      Issue.record("Expected same-name preview")
      return
    }
    let sameNameItem = try #require(
      sameNamePreview.serverGroups.first?.items.first {
        $0.id == original.scopedID(in: profile.id)
      }
    )
    #expect(sameNameItem.disposition == .blocked(.targetChanged(previousName: "Original")))
    #expect(!sameNamePreview.canExecute)
    #expect(await sameNameCoordinator.executeConfirmedPreview() == nil)
    #expect(await sameNameBackend.removedCalls.isEmpty)
  }

  @Test(
    "Unnamed and omitted-name torrents remain removable across locales",
    arguments: [AppLanguageMode.english, .spanish, .simplifiedChinese]
  )
  @MainActor
  func testUnnamedAndMissingNameTorrentsAcrossLocales(mode: AppLanguageMode) async throws {
    try await L10n.withLanguageMode(mode) {
      let hashBlank = String(repeating: "5", count: 40)
      let hashOmitted = String(repeating: "6", count: 40)
      let hashLiteral = String(repeating: "7", count: 40)
      let json = """
        [
          {
            "id": 1, "hashString": "\(hashBlank)", "name": "   ",
            "status": 6, "percentDone": 1, "totalSize": 100,
            "isPrivate": false, "uploadRatio": 2.0, "secondsSeeding": 360000
          },
          {
            "id": 2, "hashString": "\(hashOmitted)",
            "status": 6, "percentDone": 1, "totalSize": 100,
            "isPrivate": false, "uploadRatio": 2.0, "secondsSeeding": 360000
          },
          {
            "id": 3, "hashString": "\(hashLiteral)", "name": "Untitled Torrent",
            "status": 6, "percentDone": 1, "totalSize": 100,
            "isPrivate": false, "uploadRatio": 2.0, "secondsSeeding": 360000
          }
        ]
        """
      let torrents = try JSONDecoder().decode([Torrent].self, from: Data(json.utf8))
      let profile = Self.makeProfile()
      let serverState = CombinedServerState(
        id: profile.id,
        profileName: profile.name,
        redactedEndpoint: profile.redactedRPCEndpoint,
        engine: profile.engine,
        health: .healthy,
        isConnected: true,
        isStale: false,
        freshnessState: .fresh(lastUpdated: Date()),
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 3,
        totalTorrentCount: 3,
        errorTorrentCount: 0,
        isPTSafe: true
      )
      let backend = StubLiveTargetBackend(profile: profile, torrents: torrents)
      let coordinator = MobileBatchActionCoordinator(
        resolveServer: { _ in MobileBatchResolvedServer(profile: profile, backend: backend) }
      )

      // Single-server list selection uses TransferRowPresentation.name.
      let singleTargets = torrents.map { torrent in
        let row = TransferRowPresentation(torrent: torrent)
        return MobileBatchTarget(
          serverID: profile.id,
          torrentID: row.id,
          name: row.name,
          observedStatus: row.status
        )
      }
      await coordinator.preparePreview(
        action: .remove(deleteLocalData: false),
        targets: singleTargets
      )
      guard case .preview(let singlePreview) = coordinator.state else {
        Issue.record("Expected single-server preview")
        return
      }
      #expect(singlePreview.totalEligibleCount == 3)
      #expect(singlePreview.totalBlockedCount == 0)

      // Combined fleet list selection uses CombinedTransferRowPresentation.name.
      let combinedTargets = torrents.map { torrent in
        let row = CombinedTransferRowPresentation(
          summary: FleetTorrentSummary(torrent: torrent),
          server: serverState,
          locale: L10n.currentLocale
        )
        return MobileBatchTarget(
          serverID: row.serverID,
          torrentID: row.torrentID,
          name: row.name,
          observedStatus: row.status
        )
      }
      await coordinator.preparePreview(
        action: .remove(deleteLocalData: false),
        targets: combinedTargets
      )
      guard case .preview(let combinedPreview) = coordinator.state else {
        Issue.record("Expected combined preview")
        return
      }
      #expect(combinedPreview.totalEligibleCount == 3)
      #expect(combinedPreview.totalBlockedCount == 0)
      let result = await coordinator.executeConfirmedPreview()
      #expect(result?.succeededCount == 3)
      #expect(await backend.removedCalls.first?.ids.count == 3)

      // Verify localized fallback vs literal English title.
      let expectedLocalized = L10n.string("Untitled Torrent")
      let previewItems = combinedPreview.serverGroups.first?.items ?? []
      #expect(previewItems.first?.target.redactedName == expectedLocalized)
      #expect(previewItems.dropFirst().first?.target.redactedName == expectedLocalized)
      #expect(previewItems.last?.target.redactedName == "Untitled Torrent")
    }
  }
}

extension Torrent {
  fileprivate func scopedID(in serverID: UUID) -> ScopedTorrentID {
    ScopedTorrentID(serverID: serverID, torrentID: id)
  }
}
