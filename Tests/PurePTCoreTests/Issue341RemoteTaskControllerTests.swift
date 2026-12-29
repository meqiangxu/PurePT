import Foundation
import Testing

@testable import PurePTCore

private actor TaskControllerTestBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  nonisolated let capabilities: BackendCapabilities

  var currentProfile: ServerProfile
  var currentProfileEpoch: UInt64 = 1
  var sessionSyncState = BackendSessionSyncState(sessionID: "sid-1", rotationCount: 0)

  var session: SessionConfig
  var torrents: [Torrent]
  var fileListsByID: [TorrentID: [TorrentFile]] = [:]

  private var inventoryHook: (@Sendable () async -> Void)?

  func onNextInventory(_ hook: @escaping @Sendable () async -> Void) {
    inventoryHook = hook
  }

  var getTorrentsError: Error?
  var getFileListsError: Error?
  var startError: Error?
  var stopError: Error?
  var reannounceError: Error?
  var removeError: Error?
  private var loseRemovalReply = false

  func dropRemovalReply() { loseRemovalReply = true }

  var startCalls: [[TorrentID]] = []
  var stopCalls: [[TorrentID]] = []
  var reannounceCalls: [[TorrentID]] = []
  var removeCalls: [(ids: [TorrentID], deleteLocalData: Bool)] = []

  private var reannounceGateEntered: CheckedContinuation<Void, Never>?
  private var reannounceGateRelease: CheckedContinuation<Void, Never>?
  private var shouldHoldReannounce = false

  init(
    engine: EngineKind,
    supportsReannounce: Bool = true,
    supportsDHTControl: Bool = true,
    torrents: [Torrent],
    session: SessionConfig = SessionConfig(
      version: "4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: 51413,
      encryption: .required
    )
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
      supportsDHTControl: supportsDHTControl,
      supportsReannounce: supportsReannounce
    )
    self.currentProfile = ServerProfile(
      id: UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID(),
      name: engine == .transmission ? "Home Transmission" : "Seedbox qBittorrent",
      host: "10.0.0.10",
      port: engine == .transmission ? 9091 : 8080,
      username: "admin",
      password: "super-secret-password-999",
      engine: engine
    )
    self.session = session
    self.torrents = torrents
  }

  func setTorrents(_ newTorrents: [Torrent]) {
    self.torrents = newTorrents
  }

  func setSession(_ newSession: SessionConfig) {
    self.session = newSession
  }

  func setGetTorrentsError(_ error: Error?) {
    self.getTorrentsError = error
  }

  func setGetFileListsError(_ error: Error?) {
    self.getFileListsError = error
  }

  func setReannounceError(_ error: Error?) {
    self.reannounceError = error
  }

  func setRemoveError(_ error: Error?) {
    self.removeError = error
  }

  func enableReannounceHold() {
    shouldHoldReannounce = true
  }

  func waitForReannounceEntry() async {
    if reannounceGateEntered == nil {
      await withCheckedContinuation { continuation in
        reannounceGateEntered = continuation
      }
    }
  }

  func releaseReannounceHold() {
    shouldHoldReannounce = false
    reannounceGateRelease?.resume()
    reannounceGateRelease = nil
  }

  func updateProfile(_ newProfile: ServerProfile) {
    currentProfile = newProfile
    currentProfileEpoch &+= 1
  }

  func clearSession() {}

  func getSession() async throws -> SessionConfig { session }
  private var sessionHook: (@Sendable () async -> Void)?
  private(set) var enforcementCount = 0

  func onNextSession(_ hook: @escaping @Sendable () async -> Void) {
    sessionHook = hook
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    let hook = sessionHook
    sessionHook = nil
    await hook?()
    return session
  }
  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {
    enforcementCount += 1
    session = SessionConfig(
      version: session.version,
      rpcVersion: session.rpcVersion,
      downloadDir: session.downloadDir,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: session.peerPort,
      encryption: session.encryption
    )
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
    if let getTorrentsError { throw getTorrentsError }
    guard let ids else {
      let hook = inventoryHook
      inventoryHook = nil
      await hook?()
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
    if let getFileListsError { throw getFileListsError }
    var result: [TorrentID: [TorrentFile]] = [:]
    for id in ids {
      if let files = fileListsByID[id] {
        result[id] = files
      } else if let torrent = torrents.first(where: { $0.id == id }) {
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
    if let startError { throw startError }
    startCalls.append(ids ?? [])
  }

  func stopTorrents(ids: [TorrentID]?) async throws {
    if let stopError { throw stopError }
    stopCalls.append(ids ?? [])
  }

  func verifyTorrents(ids: [TorrentID]) async throws {}

  func reannounceTorrents(ids: [TorrentID]) async throws {
    reannounceCalls.append(ids)
    if shouldHoldReannounce {
      reannounceGateEntered?.resume()
      reannounceGateEntered = nil
      await withCheckedContinuation { continuation in
        reannounceGateRelease = continuation
      }
    }
    if let reannounceError { throw reannounceError }
  }

  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    if let removeError { throw removeError }
    removeCalls.append((ids: ids, deleteLocalData: deleteLocalData))
    let removed = Set(ids)
    torrents.removeAll { removed.contains($0.id) }
    if loseRemovalReply { throw URLError(.timedOut) }
  }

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

private func makeFixtureTorrent(
  hash: String = "0123456789abcdef0123456789abcdef01234567",
  name: String = "Ubuntu.24.04.ISO",
  status: TorrentStatus = .seed,
  percentDone: Double = 1.0,
  uploadRatio: Double = 0.5,
  secondsSeeding: Int64 = 3600,
  isPrivate: Bool = true,
  error: Int = 0,
  errorString: String = "",
  trackerResult: String = "Success",
  trackerSucceeded: Bool = true,
  announceURL: String = "https://tracker.example.org/announce?passkey=SECRETKEY1234567890",
  files: [TorrentFile] = [
    TorrentFile(
      name: "Ubuntu.24.04/ubuntu.iso", length: 2_000_000_000, bytesCompleted: 2_000_000_000)
  ]
) -> Torrent {
  Torrent(
    id: TorrentID(hash),
    transmissionID: 1,
    name: name,
    status: status,
    percentDone: percentDone,
    totalSize: files.reduce(0) { $0 + $1.length },
    leftUntilDone: status == .seed ? 0 : 1_000_000,
    rateDownload: status == .download ? 1_000_000 : 0,
    rateUpload: status == .seed ? 250_000 : 0,
    uploadRatio: uploadRatio,
    uploadedEver: 1_000_000_000,
    downloadedEver: 2_000_000_000,
    eta: status == .seed ? 0 : 120,
    error: error,
    errorString: errorString,
    downloadDir: "/downloads/movies",
    addedDate: 1_700_000_000,
    trackerStats: [
      TrackerStat(
        id: 0,
        announce: announceURL,
        host: "tracker.example.org",
        tier: 0,
        lastAnnounceSucceeded: trackerSucceeded,
        lastAnnounceResult: trackerResult,
        nextAnnounceTime: 1_700_003_600,
        seederCount: 42,
        leecherCount: 3,
        downloadCount: 100,
        hasAnnounced: true,
        announceState: 1
      )
    ],
    files: files,
    fileStats: files.map {
      TorrentFileStat(bytesCompleted: $0.bytesCompleted, wanted: true, priority: 0)
    },
    labels: ["linux"],
    hashString: hash,
    isPrivate: isPrivate,
    sizeWhenDone: files.reduce(0) { $0 + $1.length },
    peersConnected: 5,
    secondsSeeding: secondsSeeding
  )
}

private func makeTestDictionary() -> TrackerErrorDictionary {
  TrackerErrorDictionary(
    version: "1.0",
    entries: [
      TrackerErrorDictionaryEntry(
        id: "unregistered-torrent",
        category: "deleted",
        architectures: ["nexusphp"],
        patterns: ["torrent not registered", "unregistered"],
        localizations: [
          "en": .init(
            title: "Torrent Unregistered",
            explanation: "This torrent was removed or replaced on the tracker.",
            action: "Check the tracker page before removing."
          )
        ]
      )
    ]
  )
}

@Suite("Issue 341 RemoteTaskController")
struct Issue341RemoteTaskControllerTests {
  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func inspectShowsDetailsFilesTrackersRedactedErrorAndHR(engine: EngineKind) async {
    let torrent = makeFixtureTorrent(
      error: 2,
      errorString: "Torrent not registered passkey=LEAKED_PASSKEY_ABC",
      trackerResult: "Torrent not registered passkey=LEAKED_PASSKEY_ABC",
      trackerSucceeded: false
    )
    let backend = TaskControllerTestBackend(engine: engine, torrents: [torrent])
    let profile = await backend.currentProfile
    var hrPolicy = HitAndRunPolicy()
    hrPolicy.isEnabled = true
    hrPolicy.defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )

    let controller = RemoteTaskController(
      errorDictionary: makeTestDictionary(),
      safetyGuardProvider: {
        MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: hrPolicy)
      }
    )

    controller.open(
      torrentID: torrent.id,
      initialTorrent: torrent,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    let detail = controller.detail
    #expect(detail != nil)
    #expect(detail?.files.count == 1)
    #expect(detail?.trackers.count == 1)
    #expect(detail?.trackers.first?.redactedAnnounceURL.contains("SECRETKEY1234567890") == false)
    #expect(detail?.errorDiagnosis?.matchedDictionaryEntry == true)
    #expect(detail?.errorDiagnosis?.entryID == "unregistered-torrent")
    #expect(
      detail?.errorDiagnosis?.redactedSourceMessage.contains("LEAKED_PASSKEY_ABC") == false
    )
    #expect(detail?.hitAndRunEvaluation.isProtected == true)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func detailAuthenticationErrorTracksLanguage(engine: EngineKind) async {
    let target = makeFixtureTorrent()
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    await backend.setGetTorrentsError(TransmissionRPCError.unauthorized)
    await L10n.withLanguageMode(.english) {
      controller.open(
        torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
      await controller.refreshDetail()
    }
    let original = controller.detailError
    await backend.setGetTorrentsError(nil)
    L10n.withLanguageMode(.simplifiedChinese) {
      controller.refreshLocalization()
      #expect(controller.detailError == TransmissionRPCError.unauthorized.errorDescription)
      #expect(controller.detailError != original)
      #expect(controller.detail?.id == target.id)
    }
    await controller.refreshDetail()
    controller.refreshLocalization()
    #expect(controller.detailError == nil)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func pauseResumeReannounceSuccessAndRefresh(engine: EngineKind) async {
    let active = makeFixtureTorrent(status: .seed, uploadRatio: 2.0, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [active])
    let profile = await backend.currentProfile
    var refreshCount = 0
    let controller = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(ptSafeModeEnabled: true) }
    )
    controller.onAfterMutation = { refreshCount += 1 }
    controller.open(
      torrentID: active.id,
      initialTorrent: active,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    await controller.reannounce(expectedTorrentID: active.id, expectedServerID: profile.id)
    #expect((await backend.reannounceCalls) == [[active.id]])
    #expect(refreshCount == 1)

    await L10n.withLanguageMode(.english) {
      await controller.pause(expectedTorrentID: active.id, expectedServerID: profile.id)
    }
    #expect(controller.feedback?.message == "Task paused.")
    L10n.withLanguageMode(.simplifiedChinese) { controller.refreshLocalization() }
    #expect(controller.feedback?.message == L10n.string("Task paused.", locale: "zh-Hans"))
    #expect((await backend.stopCalls) == [[active.id]])
    #expect(refreshCount == 2)

    await backend.setTorrents([makeFixtureTorrent(status: .stopped)])
    await controller.resume(expectedTorrentID: active.id, expectedServerID: profile.id)
    #expect((await backend.startCalls) == [[active.id]])
    #expect(refreshCount == 3)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func blockedResumeChangesLanguageWithoutRetry(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .stopped)
    let backend = TaskControllerTestBackend(
      engine: engine, supportsDHTControl: false, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await L10n.withLanguageMode(.english) { await controller.resume() }
    let original = controller.feedback
    #expect(original?.isError == true)
    L10n.withLanguageMode(.simplifiedChinese) {
      controller.refreshLocalization()
      let expected = L10n.format(
        "This backend does not support verifying %@. PT Safe Mode is unavailable.", "DHT")
      #expect(expected != original?.message)
      #expect(controller.feedback == .failed(message: expected))
    }
    L10n.withLanguageMode(.english) { controller.refreshLocalization() }
    #expect(controller.feedback == original)
    controller.clearFeedback()
    controller.refreshLocalization()
    #expect(controller.feedback == nil)
    #expect((await backend.startCalls).isEmpty)
    #expect(await backend.enforcementCount == 0)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func unsupportedReannounceDisabledAndSendsNoRPC(engine: EngineKind) async {
    let active = makeFixtureTorrent(status: .seed)
    let backend = TaskControllerTestBackend(
      engine: engine,
      supportsReannounce: false,
      torrents: [active]
    )
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(
      torrentID: active.id,
      initialTorrent: active,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    #expect(controller.detail?.canReannounce == false)
    #expect(controller.detail?.reannounceUnavailableReason != nil)

    await controller.reannounce(expectedTorrentID: active.id, expectedServerID: profile.id)
    #expect((await backend.reannounceCalls).isEmpty)
    #expect(controller.feedback?.isError == true)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func duplicateReannounceIgnoredWhilePending(engine: EngineKind) async {
    let active = makeFixtureTorrent(status: .seed)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [active])
    let profile = await backend.currentProfile
    await backend.enableReannounceHold()

    let controller = RemoteTaskController()
    controller.open(
      torrentID: active.id,
      initialTorrent: active,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    let firstTask = Task { @MainActor in
      await controller.reannounce(expectedTorrentID: active.id, expectedServerID: profile.id)
    }
    await backend.waitForReannounceEntry()
    #expect(controller.isCommandPending == true)

    await controller.reannounce(expectedTorrentID: active.id, expectedServerID: profile.id)
    await backend.releaseReannounceHold()
    await firstTask.value

    #expect((await backend.reannounceCalls).count == 1)
    #expect(controller.isCommandPending == false)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func cancelledRemovalAndBlockedSafetyCheckSendNoDestructiveRPC(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 0.2, secondsSeeding: 600)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    var hrPolicy = HitAndRunPolicy()
    hrPolicy.isEnabled = true
    hrPolicy.defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )

    let controller = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: hrPolicy) }
    )
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    // Requesting deleteLocalData: true on an H&R-protected task auto-disables deletion.
    await controller.prepareRemoval(
      deleteLocalData: true,
      expectedTorrentID: target.id,
      expectedServerID: profile.id
    )
    #expect(controller.removalConfirmation?.deleteLocalData == false)
    #expect(controller.removalConfirmation?.serverName == profile.name)
    #expect(controller.removalConfirmation?.redactedTaskName == target.name)
    let disabled = controller.removalConfirmation
    let english = L10n.withLanguageMode(.english) { disabled?.feedbackMessage }
    L10n.withLanguageMode(.simplifiedChinese) {
      controller.refreshLocalization()
      let warning = controller.removalConfirmation?.feedbackMessage
      #expect(warning != english)
      #expect(
        warning
          == L10n.string(
            "Deleting remote data was turned off automatically because H&R or cross-seed safety "
              + "risks were detected."
          ))
      #expect(controller.removalConfirmation == disabled)
    }

    controller.cancelRemoval()
    #expect(controller.removalConfirmation == nil)
    #expect((await backend.removeCalls).isEmpty)

    // Fail-closed incomplete collision check (summary torrent with missing file list) disables
    // confirm and sends zero destructive RPC.
    let summaryTarget = makeFixtureTorrent(
      status: .seed,
      uploadRatio: 0.2,
      secondsSeeding: 600,
      files: []
    )
    await backend.setTorrents([summaryTarget])
    await backend.setGetFileListsError(URLError(.timedOut))
    await controller.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: summaryTarget.id,
      expectedServerID: profile.id
    )
    await controller.updateRemovalDeleteLocalData(true)
    #expect(controller.removalConfirmation?.isConfirmDisabled == true)
    let blocked = controller.removalConfirmation
    let originalWarning = L10n.withLanguageMode(.english) { blocked?.feedbackMessage }
    L10n.withLanguageMode(.simplifiedChinese) {
      controller.refreshLocalization()
      let warning = controller.removalConfirmation?.feedbackMessage
      #expect(warning != originalWarning)
      #expect(
        warning
          == L10n.string(
            "Cross-seed collision verification was incomplete. Deleting remote data is disabled."
          ))
      #expect(controller.removalConfirmation == blocked)
    }
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func timeoutAndDisappearingTaskAreHandledWithoutLeakingPasskeys(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )

    await backend.setReannounceError(
      TransmissionRPCError.networkError(
        "Request timed out calling https://t.example/announce?passkey=SECRET_TIMEOUT_99"
      )
    )
    await controller.reannounce(expectedTorrentID: target.id, expectedServerID: profile.id)
    #expect(controller.feedback?.isError == true)
    #expect(controller.feedback?.message.contains("SECRET_TIMEOUT_99") == false)

    // Disappearing task clears detail and blocks removal with zero destructive RPC.
    await backend.setTorrents([])
    await controller.refreshDetail()
    #expect(controller.detail == nil)
    #expect(controller.detailError != nil)

    await controller.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: target.id,
      expectedServerID: profile.id
    )
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func staleSelectionIsRejectedBeforeAnyRPC(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    await controller.pause(
      expectedTorrentID: TorrentID("other-task-id"),
      expectedServerID: profile.id
    )
    await controller.reannounce(expectedTorrentID: target.id, expectedServerID: UUID())
    await controller.prepareRemoval(
      deleteLocalData: true,
      expectedTorrentID: TorrentID("other-task-id"),
      expectedServerID: profile.id
    )

    #expect((await backend.stopCalls).isEmpty)
    #expect((await backend.reannounceCalls).isEmpty)
    #expect((await backend.removeCalls).isEmpty)
    #expect(controller.removalConfirmation == nil)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func protectedPauseRequiresConfirmationAndCapturedStateWorks(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 0.2, secondsSeeding: 600)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    var hrPolicy = HitAndRunPolicy()
    hrPolicy.isEnabled = true
    hrPolicy.confirmBeforePausingProtected = true
    hrPolicy.defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )

    let controller = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: hrPolicy) }
    )
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    await controller.pause(expectedTorrentID: target.id, expectedServerID: profile.id)
    guard let captured = controller.pauseConfirmation else {
      Issue.record("Expected pauseConfirmation for H&R-protected task")
      return
    }
    #expect((await backend.stopCalls).isEmpty)
    let english = L10n.withLanguageMode(.english) {
      captured.safetyReport.items.first?.explanation
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      controller.refreshLocalization()
      let item = controller.pauseConfirmation?.safetyReport.items.first
      #expect(item?.explanation != english)
      #expect(item?.explanation == item?.hitAndRunEvaluation?.detailedRemainingDescription)
      #expect(controller.pauseConfirmation == captured)
    }

    // Cancelling before confirming (e.g. sheet dismissal) must not prevent confirmPause(captured)
    // when invoked with the captured state.
    controller.cancelPause()
    #expect(controller.pauseConfirmation == nil)
    await controller.confirmPause(captured)
    #expect((await backend.stopCalls) == [[target.id]])
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func removalSuccessNoOpAndNeedsReconfirmation(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 2.0, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    var hrPolicy = HitAndRunPolicy()
    hrPolicy.isEnabled = true
    hrPolicy.defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )

    let controller = RemoteTaskController(
      safetyGuardProvider: { MobileSafetyGuard(hitAndRunPolicy: hrPolicy) }
    )
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()

    // Prepare removal on healthy task, then simulate payload changing before confirm -> reconfirm.
    await controller.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: target.id,
      expectedServerID: profile.id
    )
    let drifted = makeFixtureTorrent(
      name: "Changed.Name.ISO",
      status: .seed,
      uploadRatio: 2.0,
      secondsSeeding: 300_000
    )
    await backend.setTorrents([drifted])
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
    #expect(controller.removalConfirmation?.requiresReconfirmation == true)

    #expect(controller.removalConfirmation?.redactedTaskName == drifted.name)

    // Confirming again succeeds with deleteLocalData: false.
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).count == 1)
    #expect((await backend.removeCalls).first?.deleteLocalData == false)
    #expect(controller.didRemoveInspectedTask == true)

    // Deleting remote data succeeds when task is safe and files are present.
    let second = makeFixtureTorrent(
      hash: "fedcba9876543210fedcba9876543210fedcba98",
      status: .seed,
      uploadRatio: 2.0,
      secondsSeeding: 300_000
    )
    await backend.setTorrents([second])
    controller.open(
      torrentID: second.id,
      initialTorrent: second,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()
    await controller.prepareRemoval(
      deleteLocalData: true,
      expectedTorrentID: second.id,
      expectedServerID: profile.id
    )
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).count == 2)
    #expect((await backend.removeCalls).last?.deleteLocalData == true)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func missingTaskDuringRemovalClearsStaleDetail(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 2.0, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(
      torrentID: target.id,
      initialTorrent: target,
      server: profile,
      backend: backend
    )
    await controller.refreshDetail()
    #expect(controller.detail != nil)

    // Prepare removal, then remove server-side so execute returns .blocked(.taskMissing)
    await controller.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: target.id,
      expectedServerID: profile.id
    )
    await backend.setTorrents([])
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
    #expect(controller.feedback?.isError == true)
    #expect(controller.detail == nil)
    #expect(controller.detailError != nil)
    await controller.reannounce()
    #expect((await backend.reannounceCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func closeDuringRemovalRecheckPreventsDispatch(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 2, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.prepareRemoval()
    #expect(controller.removalConfirmation?.isConfirmDisabled == false)
    await backend.onNextInventory { await controller.close() }
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func staleTaskAndChangedServerRejectCommands(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 2, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.refreshDetail()
    await backend.setTorrents([makeFixtureTorrent(status: .stopped)])
    await controller.reannounce()
    #expect((await backend.reannounceCalls).isEmpty)
    #expect(controller.detail?.canResume == true)
    await backend.setTorrents([target])
    await controller.refreshDetail()
    await backend.updateProfile(profile)
    await controller.pause()
    await controller.reannounce()
    #expect((await backend.reannounceCalls).isEmpty)
    #expect((await backend.stopCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func blankRemovalTargetUsesCanonicalID(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .seed, uploadRatio: 2, secondsSeeding: 300_000)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.prepareRemoval()
    let unnamed = makeFixtureTorrent(
      name: "   ", status: .seed, uploadRatio: 2.0, secondsSeeding: 300_000
    )
    await backend.setTorrents([unnamed])
    await controller.updateRemovalDeleteLocalData(true)
    #expect(controller.removalConfirmation?.redactedTaskName == unnamed.id.rawValue)
    controller.cancelRemoval()
    #expect((await backend.removeCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func cancelledPreflightAndPolicyDriftBlockDispatch(engine: EngineKind) async {
    let target = makeFixtureTorrent()
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.refreshDetail()
    await backend.setGetTorrentsError(CancellationError())
    await controller.reannounce()
    await backend.setGetTorrentsError(URLError(.cancelled))
    await controller.reannounce()
    #expect((await backend.reannounceCalls).isEmpty)
    #expect(controller.pendingAction == nil)
    await backend.setGetTorrentsError(nil)

    controller.safetyGuardProvider = {
      var policy = HitAndRunPolicy()
      policy.isEnabled = false
      return MobileSafetyGuard(hitAndRunPolicy: policy)
    }
    await controller.prepareRemoval()
    #expect(controller.removalConfirmation?.isConfirmDisabled == false)
    await backend.onNextInventory {
      await MainActor.run {
        controller.safetyGuardProvider = {
          var policy = HitAndRunPolicy()
          policy.isEnabled = true
          return MobileSafetyGuard(hitAndRunPolicy: policy)
        }
      }
    }
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
    #expect(controller.feedback?.isError == true)
  }

  @Test
  @MainActor
  func reusedNumericTransmissionIDCannotTargetReplacement() async {
    let hash = TorrentID.fallback(transmissionID: 1).rawValue
    let target = makeFixtureTorrent(hash: hash)
    let backend = TaskControllerTestBackend(engine: .transmission, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.refreshDetail()
    await backend.setTorrents([
      makeFixtureTorrent(hash: hash, name: "Replacement", isPrivate: false)
    ])
    await controller.pause()
    await controller.reannounce()
    await controller.prepareRemoval()
    #expect((await backend.stopCalls).isEmpty)
    #expect((await backend.reannounceCalls).isEmpty)
    #expect(controller.removalConfirmation == nil)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func missingBeforeProbeAndLostRemovalReply(engine: EngineKind) async {
    let target = makeFixtureTorrent(isPrivate: false)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.refreshDetail()
    await backend.setTorrents([])
    await controller.prepareRemoval()
    #expect(controller.removalConfirmation == nil)
    #expect(controller.detail == nil)
    #expect((await backend.removeCalls).isEmpty)

    await backend.setTorrents([target])
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.refreshDetail()
    await controller.prepareRemoval()
    await backend.dropRemovalReply()
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).count == 1)
    #expect(controller.removalConfirmation == nil)
    #expect(controller.detail == nil)
    #expect(controller.detailError != nil)
    #expect(controller.feedback?.isError == true)
  }

  @Test(arguments: [" (", "(", ": ( ", "=[", "{"])
  func parenthesizedPasskeyIsHiddenInTrackerAndDiagnosis(separator: String) {
    let key = "0123456789abcdef0123456789abcdef"
    let nested = SensitiveTextRedactor.redactSensitiveText("Invalid passkey ( token \(key) )")
    #expect(!nested.contains(key))
    let end = separator == "=[" ? "]" : (separator == "{" ? "}" : ")")
    let message = "Invalid passkey\(separator)\(key)\(end)"
    let torrent = makeFixtureTorrent(
      error: 2, errorString: message, trackerResult: message, trackerSucceeded: false
    )
    let row = TaskTrackerPresentation(stat: torrent.trackerStats[0])
    #expect(!row.redactedLastAnnounceResult.contains(key))
    let diagnosis = TaskErrorDiagnosisPresentation.make(for: torrent)
    #expect(diagnosis?.redactedSourceMessage.contains(key) == false)
  }

  @Test(arguments: ["all", "hashA|hashB"])
  @MainActor
  func rejectsBatchSelectors(hash: String) async {
    let target = makeFixtureTorrent(hash: hash, isPrivate: false)
    let backend = TaskControllerTestBackend(engine: .qbittorrent, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.pause()
    await controller.prepareRemoval()
    await controller.confirmRemoval()
    #expect((await backend.stopCalls).isEmpty)
    #expect((await backend.removeCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func cancelDuringFinalRemovalCheck(engine: EngineKind) async {
    let target = makeFixtureTorrent(isPrivate: false)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await controller.prepareRemoval()
    #expect(controller.removalConfirmation?.isConfirmDisabled == false)
    await backend.onNextInventory { await controller.cancelRemoval() }
    await controller.confirmRemoval()
    #expect((await backend.removeCalls).isEmpty)
    #expect(controller.removalConfirmation == nil)
    #expect(controller.pendingAction == nil)
  }

  @Test(arguments: ["https://tracker.example", "tracker.example"])
  func trackerDownloadLinkIsRedactedInInspector(host: String) {
    let key = "0123456789abcdef0123456789abcdef"
    for reason in ["Invalid passkey", "Unrecognized daemon response"] {
      let message = "\(reason). Re-download \(host)/download/\(key)/1.torrent"
      let torrent = makeFixtureTorrent(
        error: 2, errorString: message, trackerResult: message, trackerSucceeded: false
      )
      let row = TaskTrackerPresentation(stat: torrent.trackerStats[0])
      #expect(!row.redactedLastAnnounceResult.contains(key))
      #expect(row.errorDiagnosis?.redactedSourceMessage.contains(key) != true)
      let diagnosis = TaskErrorDiagnosisPresentation.make(for: torrent)
      #expect(diagnosis?.redactedSourceMessage.contains(key) == false)
      #expect(diagnosis?.explanation.contains(key) == false)
    }
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func closeDuringSessionReadPreventsEnforcement(engine: EngineKind) async {
    let target = makeFixtureTorrent(status: .stopped)
    let unsafe = SessionConfig(
      version: "4.0.6", rpcVersion: 17, downloadDir: "/downloads",
      dhtEnabled: true, pexEnabled: true, lpdEnabled: true,
      peerPort: 51413, encryption: .required
    )
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target], session: unsafe)
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    await backend.onNextSession { await controller.close() }
    await controller.resume()
    #expect(await backend.enforcementCount == 0)
    #expect((await backend.startCalls).isEmpty)
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func sensitiveSafetyErrors(engine: EngineKind) async {
    let key = "0123456789abcdef0123456789abcdef"
    for separator in [" is ", "："] {
      let message = "Invalid passkey. Your passkey\(separator)\(key)"
      let torrent = makeFixtureTorrent(trackerResult: message, trackerSucceeded: false)
      let row = TaskTrackerPresentation(stat: torrent.trackerStats[0])
      #expect(!row.redactedLastAnnounceResult.contains(key))
    }
    let target = makeFixtureTorrent()
    let backend = TaskControllerTestBackend(engine: engine, torrents: [target])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    controller.open(torrentID: target.id, initialTorrent: target, server: profile, backend: backend)
    let url = "https://tracker.example/download/\(key)/1.torrent"
    await backend.setGetTorrentsError(TransmissionRPCError.networkError(url))
    await controller.pause()
    #expect(controller.feedback?.message.contains(key) == false)
    await controller.prepareRemoval()
    let report = controller.removalConfirmation?.safetyReport
    #expect(report?.blockedItems.first?.explanation.contains(key) == false)
  }

  @Test
  func transmissionRechecksProfileAfterSubmissionAuthorization() async {
    struct UnexpectedTransport: RPCTransport {
      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        Issue.record("Submitted a request after the profile changed")
        throw CancellationError()
      }
    }
    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "First", host: "127.0.0.1"),
      transport: UnexpectedTransport()
    )
    let check: @Sendable () async -> Bool = {
      await client.updateProfile(ServerProfile(name: "Second", host: "127.0.0.2"))
      return true
    }
    do {
      try await BackendProfileBinding.$submissionAllowed.withValue(check) {
        try await client.stopTorrents(ids: [TorrentID(String(repeating: "a", count: 40))])
      }
      Issue.record("Expected a profile change")
    } catch TransmissionRPCError.profileChanged {
      // The previous server never received the command.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  @Test(arguments: [EngineKind.transmission, EngineKind.qbittorrent])
  @MainActor
  func externalStartAndDisappearanceRefreshList(engine: EngineKind) async {
    let paused = makeFixtureTorrent(status: .stopped)
    let active = makeFixtureTorrent(status: .seed)
    let backend = TaskControllerTestBackend(engine: engine, torrents: [paused])
    let profile = await backend.currentProfile
    let controller = RemoteTaskController()
    var refreshes = 0
    controller.onAfterMutation = { refreshes += 1 }
    controller.open(torrentID: paused.id, initialTorrent: paused, server: profile, backend: backend)
    await controller.refreshDetail()
    await backend.onNextInventory {
      await backend.onNextInventory { await backend.setTorrents([active]) }
    }
    await controller.resume()
    #expect((await backend.startCalls).isEmpty)
    #expect(controller.feedback?.message == L10n.string("Task is already active."))
    #expect(controller.detail?.canPause == true)
    #expect(refreshes == 1)
    await backend.setTorrents([])
    await controller.reannounce()
    #expect((await backend.reannounceCalls).isEmpty)
    #expect(controller.detail == nil)
    #expect(refreshes == 2)
  }

  @Test
  func localFailuresAndPasskeyStatusKeepTheirMeaning() {
    let local = makeFixtureTorrent(error: 3, errorString: "Missing files on disk.")
    let diagnosis = TaskErrorDiagnosisPresentation.make(for: local)
    #expect(diagnosis?.explanation == "Missing files on disk.")
    #expect(diagnosis?.action == nil)
    for message in ["Passkey unregistered", "Passkey is unregistered", "Passkey unauthorized"] {
      let torrent = makeFixtureTorrent(error: 2, errorString: message)
      let result = TaskErrorDiagnosisPresentation.make(for: torrent)
      #expect(result?.redactedSourceMessage == message)
      #expect(result?.entryID == "passkey_invalid")
    }
  }

  @Test("rawErrorCandidate ignores unannounced tracker message when error code is zero")
  func rawErrorCandidateIgnoresUnannouncedWhenErrorZero() {
    let torrent = Torrent(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      name: "WaitingTracker.ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: 0,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://announced.example.org/announce",
          host: "announced.example.org",
          tier: 0,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "",
          hasAnnounced: true
        ),
        TrackerStat(
          id: 1,
          announce: "https://waiting.example.org/announce",
          host: "waiting.example.org",
          tier: 1,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Not yet contacted message",
          hasAnnounced: false
        ),
      ],
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isPrivate: true,
      sizeWhenDone: 1_000
    )

    let diagnosis = TaskErrorDiagnosisPresentation.make(
      for: torrent,
      errorDictionary: makeTestDictionary()
    )
    #expect(diagnosis != nil)
    #expect(diagnosis?.redactedSourceMessage.contains("Not yet contacted message") == false)
  }
}
