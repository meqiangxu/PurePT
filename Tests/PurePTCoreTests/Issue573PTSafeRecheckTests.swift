import Foundation
import Testing

@testable import PurePTCore

private actor Issue573RecordingBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  nonisolated let capabilities: BackendCapabilities

  var currentProfile: ServerProfile
  var currentProfileEpoch: UInt64 = 1
  var sessionSyncState = BackendSessionSyncState(sessionID: "sid-fixed", rotationCount: 0)

  var session: SessionConfig
  var torrents: [Torrent]
  var sessionReadCount = 0
  var inventoryReadCount = 0
  var enforcementCount = 0
  var startCalls: [(ids: [TorrentID], isPTSafe: Bool)] = []

  private var inventoryHooks: [Int: @Sendable () async throws -> Void] = [:]
  private var sessionHooks: [Int: @Sendable () async throws -> Void] = [:]

  func resetCounts() {
    sessionReadCount = 0
    inventoryReadCount = 0
    enforcementCount = 0
    startCalls = []
  }

  init(
    engine: EngineKind = .transmission,
    session: SessionConfig = SessionConfig(
      version: "4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: 51413,
      encryption: .required
    ),
    torrents: [Torrent]
  ) {
    self.engineKind = engine
    self.capabilities = BackendCapabilities(
      supportsLocationChangeWithoutMove: engine == .transmission,
      supportsTorrentBandwidthPriority: engine == .transmission,
      supportsHonorsSessionLimits: engine == .transmission,
      supportedFilePriorities: engine == .transmission
        ? [.low, .normal, .high] : [.normal, .high],
      supportsSeparateSeedQueueToggle: engine == .transmission,
      supportsArbitraryTurtleScheduleDays: engine == .transmission,
      supportsDHTControl: true,
      supportsReannounce: true
    )
    self.currentProfile = ServerProfile(
      id: UUID(uuidString: "57300000-0000-0000-0000-000000000001") ?? UUID(),
      name: engine == .transmission ? "Transmission 573" : "qBittorrent 573",
      host: "10.0.0.57",
      port: engine == .transmission ? 9091 : 8080,
      username: "admin",
      password: "secret-password-573",
      engine: engine
    )
    self.session = session
    self.torrents = torrents
  }

  func onInventoryRead(_ index: Int, _ hook: @escaping @Sendable () async throws -> Void) {
    inventoryHooks[index] = hook
  }

  func onSessionRead(_ index: Int, _ hook: @escaping @Sendable () async throws -> Void) {
    sessionHooks[index] = hook
  }

  func setDiscoveryFlags(dht: Bool, pex: Bool, lpd: Bool) {
    session = SessionConfig(
      version: session.version,
      rpcVersion: session.rpcVersion,
      downloadDir: session.downloadDir,
      dhtEnabled: dht,
      pexEnabled: pex,
      lpdEnabled: lpd,
      peerPort: session.peerPort,
      encryption: session.encryption
    )
  }

  func setMissingDiscoveryFlags() {
    session = SessionConfig(
      version: session.version,
      rpcVersion: session.rpcVersion,
      downloadDir: session.downloadDir,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: session.peerPort,
      encryption: session.encryption,
      discoveryFlagsAvailability: PeerDiscoveryFlagAvailability(
        dhtReported: false,
        pexReported: false,
        lpdReported: false
      )
    )
  }

  func rotateSession(newID: String) {
    sessionSyncState = BackendSessionSyncState(
      sessionID: newID,
      rotationCount: sessionSyncState.rotationCount + 1
    )
  }

  func updateProfile(_ newProfile: ServerProfile) {
    currentProfile = newProfile
    currentProfileEpoch &+= 1
  }

  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    try await getSession(timeout: 10)
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    sessionReadCount += 1
    let hook = sessionHooks.removeValue(forKey: sessionReadCount)
    try await hook?()
    return session
  }

  func setSession(_ updates: SessionUpdate) async throws {}

  func enforcePTSafeMode() async throws {
    enforcementCount += 1
    setDiscoveryFlags(dht: false, pex: false, lpd: false)
  }

  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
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
    guard let ids else {
      inventoryReadCount += 1
      let hook = inventoryHooks.removeValue(forKey: inventoryReadCount)
      try await hook?()
      return torrents
    }
    let wanted = Set(ids)
    return torrents.filter { wanted.contains($0.id) }
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    var result: [TorrentID: [TorrentFile]] = [:]
    for id in ids {
      if let torrent = torrents.first(where: { $0.id == id }) {
        result[id] = torrent.files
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
      id: TorrentID("added"),
      transmissionID: 1,
      name: "added",
      hashString: "added",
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
      id: TorrentID("added"),
      transmissionID: 1,
      name: "added",
      hashString: "added",
      isDuplicate: false
    )
  }

  func startTorrents(ids: [TorrentID]?) async throws {
    startCalls.append((ids: ids ?? [], isPTSafe: session.isPTSafe))
  }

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
  func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws {}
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

private actor AsyncGate {
  private var entered = false
  private var released = false
  private var entryWaiter: CheckedContinuation<Void, Never>?
  private var releaseWaiter: CheckedContinuation<Void, Never>?

  func enterAndWait() async {
    entered = true
    entryWaiter?.resume()
    entryWaiter = nil
    if !released {
      await withCheckedContinuation { continuation in
        releaseWaiter = continuation
      }
    }
  }

  func waitForEntry() async {
    if !entered {
      await withCheckedContinuation { continuation in
        entryWaiter = continuation
      }
    }
  }

  func release() {
    released = true
    releaseWaiter?.resume()
    releaseWaiter = nil
  }
}

private func makePausedTorrent(
  hash: String = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
) -> Torrent {
  Torrent(
    id: TorrentID(hash),
    transmissionID: 1,
    name: "Fixture.573.ISO",
    status: .stopped,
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
    downloadDir: "/downloads",
    addedDate: 1_700_000_000,
    trackerStats: [
      TrackerStat(
        id: 1,
        announce: "https://tracker.example.org/announce",
        host: "tracker.example.org",
        lastAnnounceSucceeded: true,
        lastAnnounceResult: "Success"
      )
    ],
    hashString: hash,
    isPrivate: true
  )
}

@Suite("Issue #573 PT Safe Mode recheck after final inventory read")
struct Issue573PTSafeRecheckTests {
  @Test("Blocks resume when DHT is enabled during the second inventory read")
  func blocksWhenDHTEnabledDuringSecondInventory() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    await backend.onInventoryRead(2) {
      await backend.setDiscoveryFlags(dht: true, pex: false, lpd: false)
    }

    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )
    #expect(report.blockedItems.isEmpty)

    let outcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend,
      confirmedReport: report
    )

    guard case .blocked(let blockedReport) = outcome else {
      Issue.record("Expected blocked outcome when DHT flips during inventory, got \(outcome)")
      return
    }
    #expect(
      blockedReport.ptSafeAssessment?.state
        == .unsafe(enabledProtocols: [.dht], unknownProtocols: [])
    )
    #expect(blockedReport.blockedItems.map(\.id) == [task.id])
    #expect(
      blockedReport.blockedItems.first?.restrictions.contains { restriction in
        if case .ptSafeModeNotVerified = restriction { return true }
        return false
      } == true
    )
    #expect((await backend.startCalls).isEmpty)
    #expect((await backend.enforcementCount) == 0)
    #expect((await backend.sessionReadCount) == 3)
    #expect((await backend.inventoryReadCount) == 2)
  }

  @Test(
    "Blocks resume when PEX or LPD is enabled during the second inventory read",
    arguments: [
      (false, true, false, PeerDiscoveryProtocol.pex),
      (false, false, true, PeerDiscoveryProtocol.lpd),
    ]
  )
  func blocksWhenPEXOrLPDEnabledDuringSecondInventory(
    dht: Bool,
    pex: Bool,
    lpd: Bool,
    expected: PeerDiscoveryProtocol
  ) async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    await backend.onInventoryRead(2) {
      await backend.setDiscoveryFlags(dht: dht, pex: pex, lpd: lpd)
    }

    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )
    let outcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend,
      confirmedReport: report
    )

    guard case .blocked(let blockedReport) = outcome else {
      Issue.record("Expected blocked outcome, got \(outcome)")
      return
    }
    #expect(
      blockedReport.ptSafeAssessment?.state
        == .unsafe(enabledProtocols: [expected], unknownProtocols: [])
    )
    #expect((await backend.startCalls).isEmpty)
    #expect((await backend.enforcementCount) == 0)
  }

  @Test("Blocks resume when final PT Safe Mode read fails or omits flags")
  func blocksWhenFinalSessionReadUnavailable() async throws {
    let task = makePausedTorrent()

    let failingBackend = Issue573RecordingBackend(torrents: [task])
    await failingBackend.onSessionRead(3) {
      throw URLError(.timedOut)
    }
    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: failingBackend
    )
    let failedOutcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: failingBackend,
      confirmedReport: report
    )
    guard case .blocked(let failedReport) = failedOutcome else {
      Issue.record("Expected blocked outcome on unavailable session, got \(failedOutcome)")
      return
    }
    if case .unavailable(.disconnected) = failedReport.ptSafeAssessment?.state {
    } else {
      let stateText = String(describing: failedReport.ptSafeAssessment?.state)
      Issue.record("Expected disconnected state, got \(stateText)")
    }
    #expect((await failingBackend.startCalls).isEmpty)

    let missingFlagsBackend = Issue573RecordingBackend(torrents: [task])
    await missingFlagsBackend.onInventoryRead(2) {
      await missingFlagsBackend.setMissingDiscoveryFlags()
    }
    let missingReport = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: missingFlagsBackend
    )
    let missingOutcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: missingFlagsBackend,
      confirmedReport: missingReport
    )
    guard case .blocked(let unavailableReport) = missingOutcome else {
      Issue.record("Expected blocked outcome on missing flags, got \(missingOutcome)")
      return
    }
    #expect(
      unavailableReport.ptSafeAssessment?.state
        == .unavailable(.missingDaemonFlags([.dht, .pex, .lpd]))
    )
    #expect((await missingFlagsBackend.startCalls).isEmpty)
    #expect((await missingFlagsBackend.enforcementCount) == 0)
  }

  @Test("Executes resume once on an unchanged safe server")
  func executesOnceWhenServerStaysSafe() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)

    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )
    let outcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend,
      confirmedReport: report
    )

    guard case .executed(let dispatchedIDs, _) = outcome else {
      Issue.record("Expected executed outcome on safe server, got \(outcome)")
      return
    }
    #expect(dispatchedIDs == [task.id])
    let calls = await backend.startCalls
    #expect(calls.count == 1)
    #expect(calls.first?.ids == [task.id])
    #expect(calls.first?.isPTSafe == true)
    #expect((await backend.sessionReadCount) == 3)
    #expect((await backend.inventoryReadCount) == 2)
  }

  @Test("Throws profileChanged when session rotates during the final PT Safe Mode read")
  func throwsProfileChangedWhenSessionRotatesDuringFinalCheck() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    await backend.onSessionRead(3) {
      await backend.rotateSession(newID: "sid-rotated")
      await backend.setDiscoveryFlags(dht: true, pex: false, lpd: false)
    }

    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [task.id],
        action: .resume,
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: report
      )
    }
    #expect((await backend.startCalls).isEmpty)
  }

  @Test("Throws profileChanged when selection becomes stale during the final PT Safe Mode read")
  func throwsProfileChangedWhenSelectionInvalidatedDuringFinalCheck() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    let gate = AsyncGate()
    await backend.onSessionRead(3) {
      await gate.enterAndWait()
    }

    final class Flag: @unchecked Sendable {
      var isValid = true
    }
    let selectionFlag = Flag()
    var guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    guardEngine.selectionIsCurrent = { @MainActor _ in
      selectionFlag.isValid
    }

    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )

    let run = Task {
      try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [task.id],
        action: .resume,
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: report
      )
    }

    await gate.waitForEntry()
    await MainActor.run {
      selectionFlag.isValid = false
    }
    await gate.release()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await run.value
    }
    #expect((await backend.startCalls).isEmpty)
  }

  @Test("Throws CancellationError when task is cancelled during the final PT Safe Mode read")
  func throwsCancellationWhenCancelledDuringFinalCheck() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    let gate = AsyncGate()
    await backend.onSessionRead(3) {
      await gate.enterAndWait()
    }

    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: true)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )

    let run = Task {
      try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [task.id],
        action: .resume,
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: report
      )
    }

    await gate.waitForEntry()
    run.cancel()
    await gate.release()

    await #expect(throws: CancellationError.self) {
      _ = try await run.value
    }
    #expect((await backend.startCalls).isEmpty)
  }

  @Test("Skips final PT Safe Mode recheck when policy is disabled")
  func skipsFinalCheckWhenPolicyDisabled() async throws {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    await backend.onInventoryRead(2) {
      await backend.setDiscoveryFlags(dht: true, pex: true, lpd: true)
    }

    let guardEngine = MobileSafetyGuard(ptSafeModeEnabled: false)
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend
    )
    let outcome = try await guardEngine.executeConfirmedTransferAction(
      targetIDs: [task.id],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: backend,
      confirmedReport: report
    )

    guard case .executed(let dispatchedIDs, _) = outcome else {
      Issue.record("Expected executed outcome when policy disabled, got \(outcome)")
      return
    }
    #expect(dispatchedIDs == [task.id])
    #expect((await backend.startCalls).count == 1)
    #expect((await backend.sessionReadCount) == 2)
  }

  @MainActor
  @Test("RemoteTaskController.resume blocks and surfaces PT Safe Mode failure on DHT flip")
  func controllerResumeBlocksWhenDHTFlipsDuringSecondInventory() async {
    let task = makePausedTorrent()
    let backend = Issue573RecordingBackend(torrents: [task])
    let server = await backend.profileSnapshot.profile
    let controller = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )

    controller.open(
      torrentID: task.id,
      initialTorrent: task,
      server: server,
      backend: backend
    )
    await controller.refreshDetail()
    await backend.resetCounts()
    await backend.onInventoryRead(2) {
      await backend.setDiscoveryFlags(dht: true, pex: false, lpd: false)
    }
    await L10n.withLanguageMode(.english) {
      await controller.resume(expectedTorrentID: task.id, expectedServerID: server.id)
      let expected = PTSafeModeAssessment.explanation(
        for: .unsafe(enabledProtocols: [.dht], unknownProtocols: [])
      )
      guard case .failed(let message) = controller.feedback else {
        Issue.record("Expected failed feedback, got \(String(describing: controller.feedback))")
        return
      }
      #expect(message == expected)
    }

    #expect(controller.dispatchedMutationCount == 0)
    #expect((await backend.startCalls).isEmpty)
    #expect((await backend.enforcementCount) == 0)
  }
}
