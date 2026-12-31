import Foundation
import Security
import Testing

@testable import PurePTCore

private actor RecordingReadOnlyTorrentBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  nonisolated let capabilities: BackendCapabilities

  private(set) var currentProfile: ServerProfile
  private(set) var currentProfileEpoch: UInt64 = 1
  private(set) var sessionSyncState = BackendSessionSyncState(sessionID: "rec-1", rotationCount: 0)

  private var sessionConfig: SessionConfig
  private var sessionStats: SessionStats
  private var transferSpeeds: SessionTransferSpeeds
  private var torrents: [Torrent]
  private var detailedTorrents: [Torrent]?
  private var forcedError: Error?
  private var observedURLErrorCode: Int?
  private var delayNanoseconds: UInt64
  private let onSession: (@Sendable () throws -> Void)?

  private var readCalls: [String] = []
  private var mutatingCalls: [String] = []

  init(
    profile: ServerProfile,
    capabilities: BackendCapabilities? = nil,
    sessionConfig: SessionConfig = SessionConfig(
      version: "4.0.6",
      downloadDir: "/srv/private/secret",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 500,
      altSpeedUp: 250
    ),
    sessionStats: SessionStats = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 2_097_152,
      pausedTorrentCount: 0,
      torrentCount: 1,
      uploadSpeed: 1_048_576
    ),
    transferSpeeds: SessionTransferSpeeds? = nil,
    torrents: [Torrent] = [],
    detailedTorrents: [Torrent]? = nil,
    forcedError: Error? = nil,
    observedURLErrorCode: Int? = nil,
    delayNanoseconds: UInt64 = 0,
    onSession: (@Sendable () throws -> Void)? = nil
  ) {
    self.engineKind = profile.engine
    self.capabilities = capabilities ?? profile.engine.capabilities
    self.currentProfile = profile
    self.sessionConfig = sessionConfig
    self.sessionStats = sessionStats
    self.transferSpeeds =
      transferSpeeds
      ?? SessionTransferSpeeds(
        downloadSpeed: sessionStats.downloadSpeed,
        uploadSpeed: sessionStats.uploadSpeed
      )
    self.torrents = torrents
    self.detailedTorrents = detailedTorrents
    self.forcedError = forcedError
    self.observedURLErrorCode = observedURLErrorCode
    self.delayNanoseconds = delayNanoseconds
    self.onSession = onSession
  }

  func recordedReadCalls() -> [String] { readCalls }
  func recordedMutatingCalls() -> [String] { mutatingCalls }

  private func maybeDelayAndThrow() async throws {
    if delayNanoseconds > 0 {
      try await Task.sleep(nanoseconds: delayNanoseconds)
    }
    if let observedURLErrorCode {
      NetworkErrorObservation.current?.record(urlErrorCode: observedURLErrorCode)
    }
    if let forcedError {
      throw forcedError
    }
  }

  func updateProfile(_ newProfile: ServerProfile) {
    mutatingCalls.append("updateProfile")
    currentProfile = newProfile
    currentProfileEpoch &+= 1
  }

  func clearSession() {
    mutatingCalls.append("clearSession")
  }

  func getSession() async throws -> SessionConfig {
    try onSession?()
    readCalls.append("getSession")
    try await maybeDelayAndThrow()
    return sessionConfig
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    readCalls.append("getSession")
    try await maybeDelayAndThrow()
    return sessionConfig
  }

  func setSession(_ updates: SessionUpdate) async throws {
    mutatingCalls.append("setSession")
  }

  func enforcePTSafeMode() async throws {
    mutatingCalls.append("enforcePTSafeMode")
  }

  func enforcePTSafeMode(timeout: TimeInterval) async throws {
    mutatingCalls.append("enforcePTSafeMode")
  }

  func getSessionStats() async throws -> SessionStats {
    readCalls.append("getSessionStats")
    try await maybeDelayAndThrow()
    return sessionStats
  }

  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    readCalls.append("getSessionStats")
    try await maybeDelayAndThrow()
    return sessionStats
  }

  func getTransferSpeeds(timeout: TimeInterval) async throws -> SessionTransferSpeeds {
    readCalls.append("getTransferSpeeds")
    try await maybeDelayAndThrow()
    return transferSpeeds
  }

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    readCalls.append("getFleetTorrentSummaries")
    try await maybeDelayAndThrow()
    return []
  }

  func portTest() async throws -> Bool {
    readCalls.append("portTest")
    try await maybeDelayAndThrow()
    return true
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    readCalls.append("getFreeSpace")
    try await maybeDelayAndThrow()
    return FreeSpaceResult(path: path, sizeBytes: 1_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    readCalls.append(ids == nil ? "getTorrents" : "getTorrents(ids:)")
    try await maybeDelayAndThrow()
    if ids != nil, let detailedTorrents {
      return detailedTorrents
    }
    return torrents
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    readCalls.append("getRecentlyActiveTorrents")
    try await maybeDelayAndThrow()
    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    readCalls.append("getTorrentDelta")
    try await maybeDelayAndThrow()
    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    readCalls.append("getTorrentFileLists")
    try await maybeDelayAndThrow()
    return [:]
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutatingCalls.append("addTorrent")
    throw URLError(.cancelled)
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutatingCalls.append("addTorrent")
    throw URLError(.cancelled)
  }

  func startTorrents(ids: [TorrentID]?) async throws {
    mutatingCalls.append("startTorrents")
  }

  func stopTorrents(ids: [TorrentID]?) async throws {
    mutatingCalls.append("stopTorrents")
  }

  func verifyTorrents(ids: [TorrentID]) async throws {
    mutatingCalls.append("verifyTorrents")
  }

  func reannounceTorrents(ids: [TorrentID]) async throws {
    mutatingCalls.append("reannounceTorrents")
  }

  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    mutatingCalls.append("removeTorrents")
  }

  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    mutatingCalls.append("setFilesWanted")
  }

  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    mutatingCalls.append("setFilesPriority")
  }

  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    mutatingCalls.append("setTorrentSeedingLimits")
  }

  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    mutatingCalls.append("setTorrentLabels")
  }

  func getCategories() async throws -> [TorrentCategory] {
    readCalls.append("getCategories")
    return []
  }

  func createCategory(name: String, savePath: String) async throws {
    mutatingCalls.append("createCategory")
  }

  func editCategory(name: String, savePath: String) async throws {
    mutatingCalls.append("editCategory")
  }

  func removeCategories(names: [String]) async throws {
    mutatingCalls.append("removeCategories")
  }

  func setTorrentCategory(ids: [TorrentID], category: String?) async throws {
    mutatingCalls.append("setTorrentCategory")
  }

  func setTorrentAutoManagement(ids: [TorrentID], enabled: Bool) async throws {
    mutatingCalls.append("setTorrentAutoManagement")
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutatingCalls.append("addTorrent")
    throw URLError(.cancelled)
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    mutatingCalls.append("addTorrent")
    throw URLError(.cancelled)
  }

  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    mutatingCalls.append("setLocation")
  }

  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    mutatingCalls.append("setTorrentBandwidth")
  }

  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    mutatingCalls.append("moveTorrentQueue")
  }

  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    mutatingCalls.append("setTorrentTrackers")
  }

  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    mutatingCalls.append("updateTorrentTrackers")
  }
}

private final class FailingCredentialStore: CredentialStoring, @unchecked Sendable {
  let errorToThrow: Error

  init(errorToThrow: Error) {
    self.errorToThrow = errorToThrow
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    throw errorToThrow
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    throw errorToThrow
  }

  func deletePassword(for profileID: UUID) throws {
    throw errorToThrow
  }
}

private final class SeededMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [UUID: String] = [:]

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    return storage[profileID]
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    storage[profileID] = password.isEmpty ? nil : password
  }

  func deletePassword(for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    storage[profileID] = nil
  }
}

private func makeStore(
  profiles: [ServerProfile],
  selectedID: UUID? = nil,
  credentialStore: any CredentialStoring = SeededMemoryCredentialStore()
) throws -> PurePTStore {
  let defaults = try #require(
    CoreInMemoryUserDefaults(suiteName: "com.purept.tests.issue392.\(UUID().uuidString)")
  )
  let store = PurePTStore(userDefaults: defaults, credentialStore: credentialStore)
  if !profiles.isEmpty {
    try store.saveProfiles(profiles)
  }
  if let selectedID {
    store.setSelectedProfileID(selectedID)
  }
  return store
}

private func makeTorrent(
  hash: String = "1111111111111111111111111111111111111111",
  name: String = "SYNTH_TORRENT_SECRET",
  status: TorrentStatus = .seed,
  error: Int = 0,
  errorString: String = "",
  trackerHost: String = "secret-tracker.example",
  passkey: String = "SYNTH_PASSKEY_999",
  ratio: Double = 0.25,
  secondsSeeding: Int64 = 3_600,
  isPrivate: Bool = true
) -> Torrent {
  let tracker = TrackerStat(
    id: 0,
    announce: "https://\(trackerHost)/announce?passkey=\(passkey)",
    host: trackerHost,
    tier: 0,
    lastAnnounceSucceeded: error != 2 && error != 1,
    lastAnnounceResult: errorString,
    lastAnnounceTime: 1_750_000_000,
    nextAnnounceTime: 1_750_001_800,
    seederCount: 5,
    leecherCount: 1,
    downloadCount: 20,
    hasAnnounced: true
  )
  return Torrent(
    id: TorrentID(hash),
    name: name,
    status: status,
    percentDone: 1.0,
    totalSize: 1_073_741_824,
    leftUntilDone: 0,
    rateDownload: status == .download ? 2_097_152 : 0,
    rateUpload: status == .seed ? 1_048_576 : 0,
    uploadRatio: ratio,
    uploadedEver: 268_435_456,
    downloadedEver: 1_073_741_824,
    eta: -1,
    error: error,
    errorString: errorString,
    downloadDir: "/srv/private/secret",
    addedDate: 1_749_990_000,
    trackerStats: [tracker],
    isPrivate: isPrivate,
    secondsSeeding: secondsSeeding
  )
}

@Suite("Issue #392 Mobile Read-Only Query Service")
struct Issue392MobileReadOnlyQueryTests {
  private static let fixedNow = Date(timeIntervalSince1970: 1_750_000_123)

  @Test("All four actions perform zero mutating RPC calls on Transmission and qBittorrent")
  func zeroMutatingCallsAcrossBothEngines() async throws {
    for engine in [EngineKind.transmission, EngineKind.qbittorrent] {
      let profile = ServerProfile(
        name: "Server-\(engine.rawValue)",
        host: "198.51.100.42",
        port: engine == .transmission ? 9091 : 8080,
        engine: engine
      )
      let store = try makeStore(profiles: [profile], selectedID: profile.id)
      let torrents = [
        makeTorrent(
          hash: "1111111111111111111111111111111111111111",
          error: 2,
          errorString: "Unregistered torrent"
        ),
        makeTorrent(
          hash: "2222222222222222222222222222222222222222",
          status: .download,
          error: 3,
          errorString: "No space left on device"
        ),
      ]
      let backend = RecordingReadOnlyTorrentBackend(
        profile: profile,
        sessionConfig: SessionConfig(
          dhtEnabled: true,
          pexEnabled: false,
          lpdEnabled: false,
          altSpeedEnabled: true,
          altSpeedDown: 512,
          altSpeedUp: 256
        ),
        sessionStats: SessionStats(
          activeTorrentCount: 2,
          downloadSpeed: 2_097_152,
          pausedTorrentCount: 0,
          torrentCount: 2,
          uploadSpeed: 1_048_576
        ),
        torrents: torrents
      )
      let service = MobileReadOnlyQueryService(
        store: store,
        backendFactory: { _ in backend },
        nowProvider: { Self.fixedNow }
      )

      let status = await service.getTransferStatus(locale: "en")
      let errors = await service.checkErrors(locale: "en")
      let safety = await service.checkPTSafety(locale: "en")
      let hnr = await service.checkHitAndRunProtection(locale: "en")

      #expect(await backend.recordedMutatingCalls().isEmpty)
      #expect(status.availability == .live)
      #expect(status.observedAt == Self.fixedNow)
      #expect(status.uploadSpeedText == Formatters.compactSpeed(1_048_576))
      #expect(status.downloadSpeedText == Formatters.compactSpeed(2_097_152))
      #expect(status.activeTaskCount == 2)
      #expect(status.totalTaskCount == 2)
      #expect(status.isTurtleModeEnabled == true)

      #expect(errors.availability == .live)
      #expect(errors.affectedTaskCount == 2)
      #expect(errors.trackerErrorCount == 1)
      #expect(errors.localErrorCount == 1)
      #expect(errors.canOpenFilteredErrorsInApp == true)

      #expect(safety.availability == .live)
      #expect(safety.safetyStatus == .unsafe)
      #expect(safety.dhtState == .enabled)
      #expect(safety.pexState == .disabled)
      #expect(safety.lpdState == .disabled)

      #expect(hnr.availability == .live)
      #expect(hnr.ruleStatus == .configured)
      #expect(hnr.protectedTaskCount == 2)
      #expect(hnr.nearestRemainingSeconds == Int64(72 * 3_600 - 3_600))
    }
  }

  @Test("An observation that ages while the app is suspended is stale without a cache")
  func agedResponse() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30")
    let store = try makeStore(profiles: [profile])
    for action in 0..<4 {
      let calls = LockedProfileIDBox()
      let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [makeTorrent()])
      let service = MobileReadOnlyQueryService(
        store: store, backendFactory: { _ in backend },
        nowProvider: {
          calls.append(profile.id)
          return Self.fixedNow.addingTimeInterval(calls.ids().count == 1 ? 0 : 60)
        })
      let availability: MobileQueryAvailability
      switch action {
      case 0: availability = await service.getTransferStatus().availability
      case 1: availability = await service.checkErrors().availability
      case 2: availability = await service.checkPTSafety().availability
      default: availability = await service.checkHitAndRunProtection().availability
      }
      #expect(availability == .stale)
    }
  }

  @Test("Access is checked again after the request and after cache lookup")
  func recheckAccess() async throws {
    let first = ServerProfile(name: "First", host: "198.51.100.11")
    let second = ServerProfile(name: "Second", host: "198.51.100.12")
    let store = try makeStore(profiles: [first, second], selectedID: first.id)
    let backend = RecordingReadOnlyTorrentBackend(
      profile: first, torrents: [makeTorrent(error: 2)])
    let locked = MobileReadOnlyQueryService(
      store: store, backendFactory: { _ in backend },
      isAuthenticationRequired: { !(await backend.recordedReadCalls()).isEmpty }
    )
    let errors = await locked.checkErrors()
    #expect(errors.availability == .authenticationRequired)
    #expect(!errors.canOpenFilteredErrorsInApp)
    #expect(errors.affectedTaskCount == nil)

    let switching = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in
        store.setSelectedProfileID(second.id)
        return backend
      })
    let safety = await switching.checkPTSafety()
    #expect(safety.availability == .selectionRequired)
    #expect(safety.safetyStatus == .unavailable)

    store.setSelectedProfileID(first.id)
    let offline = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in
        RecordingReadOnlyTorrentBackend(profile: first, forcedError: URLError(.timedOut))
      },
      cachedSnapshotProvider: { id in
        store.setSelectedProfileID(second.id)
        return MobileCachedTransferSnapshot(
          profileID: id, observedAt: Self.fixedNow, uploadSpeedBytesPerSecond: 1,
          downloadSpeedBytesPerSecond: 2, activeTaskCount: 3, totalTaskCount: 4)
      },
      nowProvider: { Self.fixedNow })
    let status = await offline.getTransferStatus()
    #expect(status.availability == .selectionRequired)
    #expect(status.activeTaskCount == nil)
  }

  @Test("Transfer status rechecks Turtle Mode after a Transmission session rotation")
  func transferSessionRotation() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.11")
    let store = try makeStore(profiles: [profile])
    for rotateAgain in [false, true] {
      let transport = CoreMockRPCTransport { index, _, method, _ in
        if index == 0 || index == 2 || (rotateAgain && index == 4) {
          let headers = ["X-Transmission-Session-Id": "session-\(index)"]
          return (Data(), makeHTTPResponse(statusCode: 409, headers: headers))
        }
        let json: String
        if method == "session-get" {
          json = """
            {"result":"success","arguments":{"alt-speed-enabled":\(index == 1)}}
            """
        } else {
          #expect(method == "torrent-get")
          json = #"{"result":"success","arguments":{"torrents":[]}}"#
        }
        return (Data(json.utf8), makeHTTPResponse())
      }
      let result = await MobileReadOnlyQueryService(
        store: store, backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) },
        requestTimeout: 120  // Keep simulator contention from triggering the UI timeout.
      ).getTransferStatus()
      if rotateAgain {
        #expect(result.availability == .unknown)
        #expect(result.isTurtleModeEnabled == nil)
        #expect(result.totalTaskCount == nil)
      } else {
        #expect(result.availability == .empty)
        #expect(result.isTurtleModeEnabled == false)
        #expect(result.totalTaskCount == 0)
      }
      #expect(transport.calls.count == (rotateAgain ? 6 : 5))
    }
  }

  @Test("Removing the server during session-get prevents the subsequent torrent request")
  func revokeDuringQuery() async throws {
    let profile = ServerProfile(name: "First", host: "198.51.100.11")
    let store = try makeStore(profiles: [profile])
    let transport = CoreMockRPCTransport { _, _, method, _ in
      if method == "session-get" {
        try store.saveProfiles([])
      }
      let json = #"{"result":"success","arguments":{"torrents":[]}}"#
      return (Data(json.utf8), makeHTTPResponse())
    }
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) }
    ).getTransferStatus()
    #expect(transport.calls.map(\.method) == ["session-get"])
    #expect(result.availability == .unconfigured)
    #expect(result.activeTaskCount == nil)
  }

  @Test("Status applies current H&R rules when the session read overlaps an edit")
  func statusDuringRuleEdit() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.11")
    let store = try makeStore(profiles: [profile])
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: nil)))
    let backend = RecordingReadOnlyTorrentBackend(
      profile: profile, torrents: [makeTorrent(secondsSeeding: 80 * 3_600)],
      onSession: {
        try store.saveHitAndRunPolicy(
          HitAndRunPolicy(defaultRule: HitAndRunRule(minimumSeedHours: 168, targetRatio: nil)))
      })
    let service = PurePTAutomationService(store: store, backendFactory: { _ in backend })
    let report = try await service.getStatus()
    #expect(report.protectedHitAndRunCount == 1)
    #expect(report.topHitAndRunTimers.count == 1)
  }

  @Test("Older qB inventories can omit seeding time without implying zero seconds")
  func missingSeedingTime() async throws {
    let profile = ServerProfile(name: "QB", host: "198.51.100.20", engine: .qbittorrent)
    let store = try makeStore(profiles: [profile])
    for (duration, ratioOnly) in [("", false), (",\"seeding_time\":0", false), ("", true)] {
      let json = """
        {"state":"uploading","progress":1,"size":4096,"total_size":4096,
         "amount_left":0,"ratio":0.2,"is_private":true\(duration)}
        """
      let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: Data(json.utf8))
      let row = QBittorrentTorrentSnapshot(
        hash: String(repeating: "a", count: 40), patch: patch
      ).toTorrent()
      let rule = HitAndRunRule(
        minimumSeedHours: ratioOnly ? nil : 72, targetRatio: ratioOnly ? 1.5 : nil)
      try store.saveHitAndRunPolicy(HitAndRunPolicy(defaultRule: rule))
      let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [row])
      let result = await MobileReadOnlyQueryService(
        store: store, backendFactory: { _ in backend }
      ).checkHitAndRunProtection()
      if duration.isEmpty && !ratioOnly {
        #expect(result.availability == .unknown)
        #expect(result.protectedTaskCount == nil)
        #expect(result.nearestRemainingSeconds == nil)
      } else {
        #expect(result.availability == .live)
        #expect(result.protectedTaskCount == 1)
      }
    }
  }

  @Test("A rule edited during a query cannot yield live H&R clearance")
  func replacedRules() async throws {
    let profile = ServerProfile(name: "First", host: "198.51.100.11")
    let store = try makeStore(profiles: [profile])
    let stricter = HitAndRunPolicy(
      defaultRule: HitAndRunRule(minimumSeedHours: 168, targetRatio: nil))
    let result = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in
        do {
          try store.saveHitAndRunPolicy(stricter)
        } catch {
          Issue.record("Could not replace H&R policy")
        }
        return RecordingReadOnlyTorrentBackend(
          profile: profile, torrents: [makeTorrent(secondsSeeding: 80 * 3_600)])
      }
    ).checkHitAndRunProtection()
    #expect(result.availability == .unknown)
    #expect(result.ruleStatus == .unknown)
    #expect(result.protectedTaskCount == nil)
  }

  @Test("Queries leave pending server replacement and credentials untouched")
  func readOnlySelection() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30")
    let previous = UUID()
    let credentials = SeededMemoryCredentialStore()
    try credentials.savePassword("pending", for: previous)
    let store = try makeStore(
      profiles: [profile], selectedID: previous, credentialStore: credentials)
    let key = "PurePT.pendingReplacementCredential"
    let pending = [previous.uuidString, profile.id.uuidString]
    store.userDefaultsBox.defaults.set(pending, forKey: key)
    let backend = RecordingReadOnlyTorrentBackend(profile: profile)
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { _ in backend }
    ).checkHitAndRunProtection()
    #expect(result.availability == .configurationUnavailable)
    #expect(store.selectedProfileID() == previous)
    #expect(store.userDefaultsBox.defaults.stringArray(forKey: key) == pending)
    #expect(try credentials.loadPassword(for: previous) == "pending")
    #expect(await backend.recordedReadCalls().isEmpty)
  }

  @Test("Transfer counts and rates match the browser without requiring tracker details")
  func transferParity() async throws {
    for engine in [EngineKind.transmission, .qbittorrent] {
      let profile = ServerProfile(name: "Primary", host: "198.51.100.30", engine: engine)
      let store = try makeStore(profiles: [profile])
      try store.saveHitAndRunPolicy(
        HitAndRunPolicy(trackerOverrides: [
          TrackerHitAndRunOverride(trackerHost: "strict.example", rule: .defaultPTRule)
        ]))
      let backend = RecordingReadOnlyTorrentBackend(
        profile: profile, torrents: [makeTorrent(status: .seedWait)], detailedTorrents: [])
      let result = await MobileReadOnlyQueryService(
        store: store, backendFactory: { _ in backend },
        requestTimeout: 120  // Keep simulator contention from triggering the UI timeout.
      ).getTransferStatus()
      #expect(result.availability == .live)
      #expect(result.activeTaskCount == 0)
      #expect(result.uploadSpeedBytesPerSecond == 0)
      #expect(result.downloadSpeedBytesPerSecond == 0)
      #expect(!(await backend.recordedReadCalls()).contains("getTorrents(ids:)"))
    }
  }

  @Test("Incomplete Transmission metadata and corrupt qB tracker profiles fail closed")
  func incompleteRules() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30")
    let store = try makeStore(profiles: [profile])
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "strict.example",
          rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: nil))
      ]))
    var row = makeTorrent(secondsSeeding: 80 * 3_600)
    row.telemetry.trackerStats = false
    let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [row])
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { _ in backend }
    ).checkHitAndRunProtection()
    #expect(result.ruleStatus == .unknown)
    #expect(result.protectedTaskCount == nil)

    let qb = ServerProfile(name: "QB", host: "198.51.100.31", engine: .qbittorrent)
    let qbStore = try makeStore(profiles: [qb])
    qbStore.userDefaultsBox.defaults.set(Data([0]), forKey: AppPersistenceKeys.trackerProfiles)
    let automation = PurePTAutomationService(
      store: qbStore, backendFactory: { RecordingReadOnlyTorrentBackend(profile: $0) })
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await automation.getStatus()
    }
  }

  @Test("Complete qB tracker errors and explicit daemon codes take precedence over prose")
  func trackerErrors() async throws {
    for engine in [EngineKind.transmission, .qbittorrent] {
      let profile = ServerProfile(name: "Primary", host: "198.51.100.30", engine: engine)
      let store = try makeStore(profiles: [profile])
      let tracker = makeTorrent(error: 2, errorString: "Permission denied")
      let second = String(repeating: "2", count: 40)
      let failed = makeTorrent(hash: second, error: 2, errorString: "Unregistered torrent")
      let backend = RecordingReadOnlyTorrentBackend(
        profile: profile,
        torrents: [tracker, engine == .qbittorrent ? makeTorrent(hash: second) : failed],
        detailedTorrents: [tracker, failed])
      let result = await MobileReadOnlyQueryService(
        store: store, backendFactory: { _ in backend }
      ).checkErrors()
      #expect(result.affectedTaskCount == 2)
      #expect(result.trackerErrorCount == 2)
      #expect(result.localErrorCount == 0)
    }
  }

  @Test("Nearest obligation preserves a required ratio alongside remaining time")
  func combinedObligation() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30")
    let store = try makeStore(profiles: [profile])
    let rule = HitAndRunRule(
      isEnabled: true, minimumSeedHours: 2, targetRatio: 1.5, conditionMode: .both)
    try store.saveHitAndRunPolicy(HitAndRunPolicy(defaultRule: rule))
    let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [makeTorrent()])
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { _ in backend }
    ).checkHitAndRunProtection(locale: "en")
    #expect(result.nearestRemainingSeconds == 3_600)
    #expect(result.nearestObligationSummary?.contains("1.50") == true)
    #expect(result.spokenDialog.contains("1.50"))
  }

  @Test("Missing profile returns unconfigured without localhost fallback or RPC calls")
  func missingProfileNeverFallsBackToLocalhost() async throws {
    let store = try makeStore(profiles: [])
    let sentinelProfile = ServerProfile(name: "Sentinel", host: "198.51.100.10")
    let backend = RecordingReadOnlyTorrentBackend(profile: sentinelProfile)
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )

    let status = await service.getTransferStatus(locale: "en")
    let errors = await service.checkErrors(locale: "en")
    let safety = await service.checkPTSafety(locale: "en")
    let hnr = await service.checkHitAndRunProtection(locale: "en")

    #expect(status.availability == .unconfigured)
    #expect(errors.availability == .unconfigured)
    #expect(safety.availability == .unconfigured)
    #expect(hnr.availability == .unconfigured)
    #expect(await backend.recordedReadCalls().isEmpty)
    #expect(await backend.recordedMutatingCalls().isEmpty)
  }

  @Test("Multiple profiles require explicit active selection and never silently switch")
  func multipleProfilesRequireExplicitSelection() async throws {
    let first = ServerProfile(name: "First", host: "198.51.100.11")
    let second = ServerProfile(name: "Second", host: "198.51.100.12")
    let store = try makeStore(profiles: [first, second], selectedID: nil)
    let backend = RecordingReadOnlyTorrentBackend(profile: first)
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )

    let status = await service.getTransferStatus(locale: "en")
    #expect(status.availability == .selectionRequired)
    #expect(await backend.recordedReadCalls().isEmpty)

    store.setSelectedProfileID(second.id)
    var queriedIDs: [UUID] = []
    let scopedStore = try makeStore(profiles: [first, second], selectedID: second.id)
    let box = LockedProfileIDBox()
    let scopedService = MobileReadOnlyQueryService(
      store: scopedStore,
      backendFactory: { profile in
        box.append(profile.id)
        return RecordingReadOnlyTorrentBackend(profile: profile)
      },
      nowProvider: { Self.fixedNow }
    )
    let selectedStatus = await scopedService.getTransferStatus(locale: "en")
    queriedIDs = box.ids()
    #expect(selectedStatus.availability == .empty)
    #expect(queriedIDs == [second.id])
  }

  @Test("Locked device, locked Keychain, denied Keychain, and HTTP 401 reveal no details")
  func authenticationGatingHidesDetails() async throws {
    let profile = ServerProfile(
      name: "SYNTH_SERVER_NAME",
      host: "198.51.100.42",
      username: "SYNTH_USER_777",
      password: ""
    )
    let store = try makeStore(profiles: [profile], selectedID: profile.id)
    let backend = RecordingReadOnlyTorrentBackend(profile: profile)

    let lockedDeviceService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      isAuthenticationRequired: { true },
      cachedSnapshotProvider: { _ in
        MobileCachedTransferSnapshot(
          profileID: profile.id,
          observedAt: Self.fixedNow,
          uploadSpeedBytesPerSecond: 999,
          downloadSpeedBytesPerSecond: 888,
          activeTaskCount: 4,
          totalTaskCount: 5,
          affectedErrorCount: 2,
          trackerErrorCount: 1,
          localErrorCount: 1
        )
      },
      nowProvider: { Self.fixedNow }
    )

    let lockedStatus = await lockedDeviceService.getTransferStatus(locale: "en")
    let lockedErrors = await lockedDeviceService.checkErrors(locale: "en")
    let lockedSafety = await lockedDeviceService.checkPTSafety(locale: "en")
    let lockedHnr = await lockedDeviceService.checkHitAndRunProtection(locale: "en")

    #expect(lockedStatus.availability == .authenticationRequired)
    #expect(lockedStatus.uploadSpeedBytesPerSecond == nil)
    #expect(lockedErrors.canOpenFilteredErrorsInApp == false)
    #expect(lockedErrors.affectedTaskCount == nil)
    #expect(lockedSafety.dhtState == nil)
    #expect(lockedHnr.protectedTaskCount == nil)
    #expect(await backend.recordedReadCalls().isEmpty)

    let lockedKeychainStore = try makeStore(
      profiles: [profile],
      selectedID: profile.id,
      credentialStore: FailingCredentialStore(
        errorToThrow: KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)
      )
    )
    let keychainService = MobileReadOnlyQueryService(
      store: lockedKeychainStore,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )
    let keychainResult = await keychainService.getTransferStatus(locale: "en")
    #expect(keychainResult.availability == .authenticationRequired)

    let unauthorizedBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: TransmissionRPCError.unauthorized
    )
    let unauthorizedService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in unauthorizedBackend },
      cachedSnapshotProvider: { _ in
        MobileCachedTransferSnapshot(
          profileID: profile.id,
          observedAt: Self.fixedNow,
          uploadSpeedBytesPerSecond: 100,
          downloadSpeedBytesPerSecond: 200,
          activeTaskCount: 1,
          totalTaskCount: 1
        )
      },
      nowProvider: { Self.fixedNow }
    )
    let authResult = await unauthorizedService.getTransferStatus(locale: "en")
    #expect(authResult.availability == .authenticationRequired)
    #expect(authResult.uploadSpeedBytesPerSecond == nil)
  }

  @Test("Restore safety hold blocks query execution as configurationUnavailable")
  func restoreHoldBlocksQueries() async throws {
    let profile = ServerProfile(name: "HeldServer", host: "198.51.100.20")
    let store = try makeStore(profiles: [profile], selectedID: profile.id)
    var hold = RestoreSafetyHoldState()
    hold.heldProfileIDs.insert(profile.id)
    hold.save(to: store.userDefaultsBox.defaults)

    let backend = RecordingReadOnlyTorrentBackend(profile: profile)
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )
    let result = await service.getTransferStatus(locale: "en")
    #expect(result.availability == .configurationUnavailable)
    #expect(await backend.recordedReadCalls().isEmpty)
  }

  @Test("Offline, timed-out, hung timeout, empty, and stale cache fallback are distinct")
  func availabilityStatesAreDistinct() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30")
    let store = try makeStore(profiles: [profile], selectedID: profile.id)

    let emptyBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      sessionStats: SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: 0,
        uploadSpeed: 0
      ),
      torrents: []
    )
    let emptyService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in emptyBackend },
      nowProvider: { Self.fixedNow }
    )
    let emptyResult = await emptyService.getTransferStatus(locale: "en")
    #expect(emptyResult.availability == .empty)
    #expect(emptyResult.totalTaskCount == 0)

    let offlineBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: URLError(.cannotConnectToHost)
    )
    let offlineService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in offlineBackend },
      nowProvider: { Self.fixedNow }
    )
    #expect((await offlineService.getTransferStatus(locale: "en")).availability == .offline)

    let timedOutBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: URLError(.timedOut)
    )
    let timedOutService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in timedOutBackend },
      nowProvider: { Self.fixedNow }
    )
    #expect((await timedOutService.getTransferStatus(locale: "en")).availability == .timedOut)

    let hungBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      delayNanoseconds: 500_000_000
    )
    let hungService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in hungBackend },
      requestTimeout: 0.05,
      nowProvider: { Self.fixedNow }
    )
    #expect((await hungService.getTransferStatus(locale: "en")).availability == .timedOut)

    let cachedAt = Self.fixedNow.addingTimeInterval(-120)
    let staleService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in offlineBackend },
      cachedSnapshotProvider: { id in
        MobileCachedTransferSnapshot(
          profileID: id,
          observedAt: cachedAt,
          uploadSpeedBytesPerSecond: 1024,
          downloadSpeedBytesPerSecond: 2048,
          activeTaskCount: 1,
          totalTaskCount: 3,
          isTurtleModeEnabled: false
        )
      },
      nowProvider: { Self.fixedNow }
    )
    let staleResult = await staleService.getTransferStatus(locale: "en")
    #expect(staleResult.availability == .stale)
    #expect(staleResult.observedAt == cachedAt)
    #expect(staleResult.spokenDialog.contains("cached"))
    #expect(staleService.isObservationStale(cachedAt))
    #expect(!staleService.isObservationStale(Self.fixedNow))

    let timedOutSafety = await timedOutService.checkPTSafety(locale: "zh-Hans")
    #expect(timedOutSafety.availability == .timedOut)
    #expect(timedOutSafety.safetyStatus == .unavailable)
  }

  @Test("PT safety distinguishes verified safe, unsafe, missing flags, and unsupported controls")
  func ptSafetyStates() async throws {
    let profile = ServerProfile(name: "SafetyServer", host: "198.51.100.40")
    let store = try makeStore(profiles: [profile], selectedID: profile.id)

    let safeBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let safeResult = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in safeBackend },
      nowProvider: { Self.fixedNow }
    ).checkPTSafety(locale: "en")
    #expect(safeResult.availability == .live)
    #expect(safeResult.safetyStatus == .verifiedSafe)
    #expect(safeResult.dhtState == .disabled)
    #expect(safeResult.pexState == .disabled)
    #expect(safeResult.lpdState == .disabled)

    let missingBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false,
        discoveryFlagsAvailability: PeerDiscoveryFlagAvailability(
          dhtReported: true,
          pexReported: true,
          lpdReported: false
        )
      )
    )
    let missingResult = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in missingBackend },
      nowProvider: { Self.fixedNow }
    ).checkPTSafety(locale: "en")
    #expect(missingResult.availability == .unknown)
    #expect(missingResult.safetyStatus == .unavailable)
    #expect(missingResult.dhtState == .disabled)
    #expect(missingResult.pexState == .disabled)
    #expect(missingResult.lpdState == .unknown)

    let unsupportedCaps = BackendCapabilities(
      supportsLocationChangeWithoutMove: true,
      supportsTorrentBandwidthPriority: true,
      supportsHonorsSessionLimits: true,
      supportedFilePriorities: [.low, .normal, .high],
      supportsSeparateSeedQueueToggle: true,
      supportsArbitraryTurtleScheduleDays: true,
      supportsDHTControl: true,
      supportsPEXControl: true,
      supportsLPDControl: false,
      supportsReannounce: true,
      supportsCategories: false
    )
    let unsupportedBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      capabilities: unsupportedCaps,
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    let unsupportedResult = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in unsupportedBackend },
      nowProvider: { Self.fixedNow }
    ).checkPTSafety(locale: "en")
    #expect(unsupportedResult.availability == .unknown)
    #expect(unsupportedResult.safetyStatus == .unavailable)
    #expect(unsupportedResult.lpdState == .unsupported)
  }

  @Test("H&R rules distinguish unknown/disabled/corrupt from zero protected and handle boundaries")
  func hitAndRunRulesAndBoundaries() async throws {
    let profile = ServerProfile(name: "HRServer", host: "198.51.100.50")

    let disabledStore = try makeStore(profiles: [profile], selectedID: profile.id)
    try disabledStore.saveHitAndRunPolicy(HitAndRunPolicy(isEnabled: false))
    let disabledBackend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [])
    let disabledResult = await MobileReadOnlyQueryService(
      store: disabledStore,
      backendFactory: { _ in disabledBackend },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(disabledResult.availability == .unknown)
    #expect(disabledResult.ruleStatus == .unknown)
    #expect(disabledResult.protectedTaskCount == nil)

    let corruptStore = try makeStore(profiles: [profile], selectedID: profile.id)
    corruptStore.userDefaultsBox.defaults.set(
      Data("{not-json".utf8),
      forKey: AppPersistenceKeys.hitAndRunPolicy
    )
    let corruptResult = await MobileReadOnlyQueryService(
      store: corruptStore,
      backendFactory: { _ in disabledBackend },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(corruptResult.availability == .unknown)
    #expect(corruptResult.ruleStatus == .unknown)
    #expect(corruptResult.protectedTaskCount == nil)

    let zeroStore = try makeStore(profiles: [profile], selectedID: profile.id)
    let clearedTorrent = makeTorrent(
      hash: "3333333333333333333333333333333333333333",
      ratio: 1.5,
      secondsSeeding: 72 * 3_600
    )
    let zeroResult = await MobileReadOnlyQueryService(
      store: zeroStore,
      backendFactory: { _ in
        RecordingReadOnlyTorrentBackend(profile: profile, torrents: [clearedTorrent])
      },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(zeroResult.availability == .live)
    #expect(zeroResult.ruleStatus == .configured)
    #expect(zeroResult.protectedTaskCount == 0)

    let oneSecLeft = makeTorrent(
      hash: "4444444444444444444444444444444444444444",
      ratio: 0.1,
      secondsSeeding: 72 * 3_600 - 1
    )
    let sixtySecLeft = makeTorrent(
      hash: "5555555555555555555555555555555555555555",
      ratio: 0.1,
      secondsSeeding: 72 * 3_600 - 60
    )
    let boundaryResult = await MobileReadOnlyQueryService(
      store: zeroStore,
      backendFactory: { _ in
        RecordingReadOnlyTorrentBackend(
          profile: profile,
          torrents: [sixtySecLeft, oneSecLeft, clearedTorrent]
        )
      },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(boundaryResult.protectedTaskCount == 2)
    #expect(boundaryResult.nearestRemainingSeconds == 1)
    #expect(boundaryResult.nearestObligationSummary == "1s")

    let ratioOnlyStore = try makeStore(profiles: [profile], selectedID: profile.id)
    try ratioOnlyStore.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: HitAndRunRule(
          isEnabled: true,
          minimumSeedHours: nil,
          targetRatio: 1.5,
          conditionMode: .either
        )
      )
    )
    let ratioTorrent = makeTorrent(
      hash: "6666666666666666666666666666666666666666",
      ratio: 0.5,
      secondsSeeding: 100
    )
    let ratioResult = await MobileReadOnlyQueryService(
      store: ratioOnlyStore,
      backendFactory: { _ in
        RecordingReadOnlyTorrentBackend(profile: profile, torrents: [ratioTorrent])
      },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(ratioResult.protectedTaskCount == 1)
    #expect(ratioResult.nearestRemainingSeconds == nil)
    #expect(ratioResult.nearestObligationSummary?.contains("1.50") == true)
  }

  @Test("Synthetic secrets never leak in English or Simplified Chinese outputs")
  func syntheticSecretsNeverLeak() async throws {
    let secrets = [
      "SYNTH_TORRENT_SECRET",
      "secret-tracker.example",
      "198.51.100.42",
      "/srv/private/secret",
      "SYNTH_RAW_ERR",
      "SYNTH_PASSKEY_999",
      "SYNTH_PW_888",
      "SYNTH_USER_777",
      "SYNTH_COOKIE_666",
      "SYNTH_SERVER_NAME",
    ]
    let profile = ServerProfile(
      name: "SYNTH_SERVER_NAME",
      host: "198.51.100.42",
      port: 9091,
      rpcPath: "/srv/private/secret/rpc",
      username: "SYNTH_USER_777",
      password: "SYNTH_PW_888"
    )
    let store = try makeStore(profiles: [profile], selectedID: profile.id)
    let leakyTorrent = makeTorrent(
      name: "SYNTH_TORRENT_SECRET",
      error: 2,
      errorString: "SYNTH_RAW_ERR SID=SYNTH_COOKIE_666 passkey=SYNTH_PASSKEY_999",
      trackerHost: "secret-tracker.example",
      passkey: "SYNTH_PASSKEY_999"
    )
    let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [leakyTorrent])
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )

    for mode in [AppLanguageMode.english, AppLanguageMode.simplifiedChinese] {
      let locale = mode.effectiveLocale.identifier
      await L10n.withLanguageMode(mode) {
        let status = await service.getTransferStatus(locale: locale)
        let errors = await service.checkErrors(locale: locale)
        let safety = await service.checkPTSafety(locale: locale)
        let hnr = await service.checkHitAndRunProtection(locale: locale)

        let combined = [
          status.spokenDialog,
          status.accessibleSummary,
          status.uploadSpeedText ?? "",
          status.downloadSpeedText ?? "",
          errors.spokenDialog,
          errors.accessibleSummary,
          safety.spokenDialog,
          safety.accessibleSummary,
          hnr.spokenDialog,
          hnr.accessibleSummary,
          hnr.nearestObligationSummary ?? "",
        ].joined(separator: "\n")

        for secret in secrets {
          #expect(!combined.contains(secret), "Leaked secret \(secret) in \(mode.rawValue)")
        }
      }
    }
  }

  @Test("qBittorrent direct tracker overrides fetch full trackers for paused and multi-tracker")
  func qbittorrentDirectOverridesLoadTrackers() async throws {
    let profile = ServerProfile(
      name: "QBit", host: "198.51.100.60", port: 8080, engine: .qbittorrent)
    let store = try makeStore(profiles: [profile], selectedID: profile.id)
    let strictOverride = TrackerHitAndRunOverride(
      trackerHost: "strict.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 168,
        targetRatio: nil,
        conditionMode: .either
      )
    )
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil),
        trackerOverrides: [strictOverride]
      )
    )

    let pausedHash = "7777777777777777777777777777777777777777"
    var summaryPaused = makeTorrent(
      hash: pausedHash,
      status: .stopped,
      trackerHost: "primary.example",
      ratio: 0.1,
      secondsSeeding: 3_600
    )
    summaryPaused.telemetry.trackerStats = false

    let fullPaused = Torrent(
      id: TorrentID(pausedHash),
      name: "PausedMulti",
      status: .stopped,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.1,
      uploadedEver: 100,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_749_990_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://primary.example/announce",
          host: "primary.example",
          tier: 0,
          hasAnnounced: true
        ),
        TrackerStat(
          id: 1,
          announce: "https://strict.example/announce",
          host: "strict.example",
          tier: 1,
          hasAnnounced: true
        ),
      ],
      isPrivate: true,
      secondsSeeding: 3_600
    )

    let backend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      torrents: [summaryPaused],
      detailedTorrents: [fullPaused]
    )
    let result = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")

    #expect(await backend.recordedMutatingCalls().isEmpty)
    #expect(await backend.recordedReadCalls().contains("getTorrents(ids:)"))
    #expect(result.availability == .live)
    #expect(result.ruleStatus == .configured)
    #expect(result.protectedTaskCount == 1)
    #expect(result.nearestRemainingSeconds == Int64(168 * 3_600 - 3_600))
  }

  @Test("qBittorrent incomplete tracker metadata fails closed to unknown even with protected tasks")
  func qbittorrentIncompleteTrackersFailClosed() async throws {
    let profile = ServerProfile(
      name: "QBit", host: "198.51.100.61", port: 8080, engine: .qbittorrent)
    let strictOverride = TrackerHitAndRunOverride(
      trackerHost: "strict.example",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
    )

    // Case A: overrides-only with protectedCount > 0 while another torrent lacks trackerStats
    let overridesOnlyStore = try makeStore(profiles: [profile], selectedID: profile.id)
    try overridesOnlyStore.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil),
        trackerOverrides: [strictOverride]
      )
    )
    let completeProtected = makeTorrent(
      hash: "8888888888888888888888888888888888888888",
      trackerHost: "strict.example",
      ratio: 0.1,
      secondsSeeding: 3_600
    )
    var incompleteOther = makeTorrent(
      hash: "9999999999999999999999999999999999999999",
      trackerHost: "working.example",
      ratio: 0.1,
      secondsSeeding: 100
    )
    incompleteOther.telemetry.trackerStats = false

    let backendA = RecordingReadOnlyTorrentBackend(
      profile: profile,
      torrents: [completeProtected, incompleteOther],
      detailedTorrents: [completeProtected, incompleteOther]
    )
    let resultA = await MobileReadOnlyQueryService(
      store: overridesOnlyStore,
      backendFactory: { _ in backendA },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(resultA.availability == .unknown)
    #expect(resultA.ruleStatus == .unknown)
    #expect(resultA.protectedTaskCount == nil)

    // Case B: defaultRule enabled + direct stricter override + incomplete working-tracker torrent
    let defaultPlusOverrideStore = try makeStore(profiles: [profile], selectedID: profile.id)
    try defaultPlusOverrideStore.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: .defaultPTRule,
        trackerOverrides: [strictOverride]
      )
    )
    let backendB = RecordingReadOnlyTorrentBackend(
      profile: profile,
      torrents: [incompleteOther],
      detailedTorrents: [incompleteOther]
    )
    let resultB = await MobileReadOnlyQueryService(
      store: defaultPlusOverrideStore,
      backendFactory: { _ in backendB },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(resultB.availability == .unknown)
    #expect(resultB.ruleStatus == .unknown)
    #expect(resultB.protectedTaskCount == nil)
  }

  @Test("Localized network timeout, decodingError, and invalidURL map accurately")
  func localizedErrorClassification() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.62")
    let store = try makeStore(profiles: [profile], selectedID: profile.id)

    let localizedTimeoutBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: TransmissionRPCError.networkError("连接到服务器超时。"),
      observedURLErrorCode: URLError.timedOut.rawValue
    )
    let timeoutService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in localizedTimeoutBackend },
      nowProvider: { Self.fixedNow }
    )
    #expect((await timeoutService.getTransferStatus(locale: "zh-Hans")).availability == .timedOut)
    #expect((await timeoutService.checkErrors(locale: "zh-Hans")).availability == .timedOut)
    #expect((await timeoutService.checkPTSafety(locale: "zh-Hans")).availability == .timedOut)

    let decodingBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: TransmissionRPCError.decodingError("Could not verify all trackers.")
    )
    let decodingResult = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in decodingBackend },
      nowProvider: { Self.fixedNow }
    ).checkHitAndRunProtection(locale: "en")
    #expect(decodingResult.availability == .unknown)
    #expect(decodingResult.ruleStatus == .unknown)

    let invalidURLBackend = RecordingReadOnlyTorrentBackend(
      profile: profile,
      forcedError: TransmissionRPCError.invalidURL("bad")
    )
    let invalidURLResult = await MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in invalidURLBackend },
      nowProvider: { Self.fixedNow }
    ).getTransferStatus(locale: "en")
    #expect(invalidURLResult.availability == .configurationUnavailable)
  }

  @Test("Ratio-only H&R summary respects requested zh-Hans locale when global locale is en")
  func ratioOnlySummaryUsesRequestedLocale() async throws {
    let profile = ServerProfile(name: "HRServer", host: "198.51.100.63")
    let store = try makeStore(profiles: [profile], selectedID: profile.id)
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        isEnabled: true,
        defaultRule: HitAndRunRule(
          isEnabled: true,
          minimumSeedHours: nil,
          targetRatio: 1.5,
          conditionMode: .either
        )
      )
    )
    let ratioTorrent = makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      ratio: 0.5,
      secondsSeeding: 100
    )
    let backend = RecordingReadOnlyTorrentBackend(profile: profile, torrents: [ratioTorrent])
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )

    let result = await L10n.withLanguageMode(.english) {
      await service.checkHitAndRunProtection(locale: "zh-Hans")
    }
    #expect(result.protectedTaskCount == 1)
    #expect(result.nearestRemainingSeconds == nil)
    #expect(result.nearestObligationSummary == "分享率 1.50")
    #expect(result.spokenDialog.contains("分享率 1.50"))
  }
}

private final class LockedProfileIDBox: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [UUID] = []

  func append(_ id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    values.append(id)
  }

  func ids() -> [UUID] {
    lock.lock()
    defer { lock.unlock() }
    return values
  }
}
