import Foundation
import PurePTCore

/// Credential-free `TorrentBackend` test double for previews, unit tests, and local verification.
actor StubTorrentBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind

  private(set) var currentProfile: ServerProfile
  private(set) var currentProfileEpoch: UInt64 = 1
  private(set) var sessionSyncState = BackendSessionSyncState(
    sessionID: "stub-session",
    rotationCount: 0
  )

  private var sessionConfig: SessionConfig
  private var sessionStats: SessionStats
  private var torrents: [Torrent]
  private var forcedError: (any Error & Sendable)?

  private(set) var getSessionCallCount = 0
  private(set) var getSessionStatsCallCount = 0
  private(set) var getTorrentsCallCount = 0

  /// Default sample profile requiring no real server or credentials.
  static let defaultProfile = ServerProfile(
    id: UUID(uuidString: "00000000-0000-0000-0000-000000000334") ?? UUID(),
    name: "Stub Verification Server",
    host: "stub.invalid",
    port: 9091,
    rpcPath: "/transmission/rpc",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .transmission
  )

  /// Creates a stub backend preloaded with legal Linux ISO sample data and PT Safe Mode enabled.
  init(
    profile: ServerProfile = StubTorrentBackend.defaultProfile,
    sessionConfig: SessionConfig = SessionConfig(
      version: "Transmission 4.0.6 (Stub)",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    sessionStats: SessionStats = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 1,
      uploadSpeed: 524_288
    ),
    torrents: [Torrent] = StubTorrentBackend.defaultTorrents,
    forcedError: (any Error & Sendable)? = nil
  ) {
    self.engineKind = profile.engine
    self.currentProfile = profile
    self.sessionConfig = sessionConfig
    self.sessionStats = sessionStats
    self.torrents = torrents
    self.forcedError = forcedError
  }

  static let defaultTorrents: [Torrent] = [
    Torrent(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      name: "debian-12.9.0-arm64-netinst.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 681_574_400,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 524_288,
      uploadRatio: 2.4,
      uploadedEver: 1_635_778_560,
      downloadedEver: 681_574_400,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_735_000_000,
      isPrivate: true
    )
  ]

  func setForcedError(_ error: (any Error & Sendable)?) {
    forcedError = error
  }

  func updateProfile(_ newProfile: ServerProfile) {
    currentProfile = newProfile
    currentProfileEpoch &+= 1
  }

  func clearSession() {
    sessionSyncState = BackendSessionSyncState(sessionID: nil, rotationCount: 0)
  }

  func getSession() async throws -> SessionConfig {
    try await getSession(timeout: 15)
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    getSessionCallCount += 1
    if let forcedError {
      throw forcedError
    }
    return sessionConfig
  }

  func setSession(_ updates: SessionUpdate) async throws {
    if let forcedError {
      throw forcedError
    }
    sessionConfig = SessionConfig(
      version: sessionConfig.version,
      rpcVersion: sessionConfig.rpcVersion,
      downloadDir: updates.downloadDir ?? sessionConfig.downloadDir,
      dhtEnabled: updates.dhtEnabled ?? sessionConfig.dhtEnabled,
      pexEnabled: updates.pexEnabled ?? sessionConfig.pexEnabled,
      lpdEnabled: updates.lpdEnabled ?? sessionConfig.lpdEnabled
    )
  }

  func enforcePTSafeMode() async throws {
    try await setSession(SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
  }

  func getSessionStats() async throws -> SessionStats {
    try await getSessionStats(timeout: 15)
  }

  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    getSessionStatsCallCount += 1
    if let forcedError {
      throw forcedError
    }
    return sessionStats
  }

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    if let forcedError {
      throw forcedError
    }
    return torrents.map(FleetTorrentSummary.init(torrent:))
  }

  func portTest() async throws -> Bool {
    if let forcedError {
      throw forcedError
    }
    return true
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    if let forcedError {
      throw forcedError
    }
    return FreeSpaceResult(path: path, sizeBytes: 100_000_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    getTorrentsCallCount += 1
    if let forcedError {
      throw forcedError
    }
    guard let ids else { return torrents }
    let idSet = Set(ids)
    return torrents.filter { idSet.contains($0.id) }
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    let items = try await getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    return TorrentDeltaResponse(torrents: items, removedIDs: [], sessionStats: sessionStats)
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
    if let forcedError {
      throw forcedError
    }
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
    if let forcedError {
      throw forcedError
    }
    return AddTorrentResult(
      id: torrents.first?.id ?? TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 1,
      name: "stub-added.iso",
      hashString: "0123456789abcdef0123456789abcdef01234567",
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

  func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
  func getCategories() async throws -> [TorrentCategory] {
    if let forcedError {
      throw forcedError
    }
    guard engineKind == .qbittorrent else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Categories are not supported by this backend.")
      )
    }
    return [
      TorrentCategory(name: "Movies", savePath: "/downloads/movies"),
      TorrentCategory(name: "TV", savePath: "/downloads/tv"),
      TorrentCategory(name: "Music", savePath: "/downloads/music"),
    ]
  }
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
