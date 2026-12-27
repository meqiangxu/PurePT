import Foundation

/// Thread-safe qBittorrent WebUI API v2 client with isolated per-actor session cookie auth.
public actor QBittorrentBackend: TorrentBackend {
  /// Recognized qBittorrent WebUI session cookie (`SID` or `QBT_SID_<port>`).
  public struct SessionCookie: Equatable, Sendable {
    /// Exact cookie name returned by the daemon (for example `SID` or `QBT_SID_8080`).
    public let name: String
    /// Raw session cookie value returned by the daemon.
    public let value: String

    /// Creates a `SessionCookie`.
    public init(name: String, value: String) {
      self.name = name
      self.value = value
    }

    /// Outgoing `Cookie` header pair formatted as `<name>=<value>`.
    public var headerValue: String {
      "\(name)=\(value)"
    }
  }
  /// Daemon engine kind implemented by this backend.
  public nonisolated var engineKind: EngineKind { .qbittorrent }

  /// Maximum number of concurrent `torrents/files` requests issued by `getTorrentFileLists(ids:)`.
  public static let maxConcurrentFileListRequests = 8

  /// Dedicated ephemeral `URLSession` with shared cookie storage disabled.
  public static let defaultSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.httpMaximumConnectionsPerHost = maxConcurrentFileListRequests
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 120
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  private var profile: ServerProfile
  private var profileEpoch: UInt64 = 0
  private var sessionCookie: SessionCookie?
  private var authenticatedEpoch: UInt64?
  private var authGeneration: UInt64 = 0
  private var sessionRotationCount = 0
  private var activeLoginHandshake: LoginHandshake?
  private var cachedWebAPIVersion: QBittorrentWebAPIVersion?
  private var cachedAppVersion: String?
  private var lastRid = 0
  private var hasCompletedFullSync = false
  private var syncGeneration: UInt64 = 0
  private var syncChain = MainDataChain()
  private var undeliveredRemovals: [String: UInt64] = [:]
  private var cacheResetGeneration: UInt64 = 0
  private var syncMainDataInFlight = false
  private var syncMainDataWaiters: [SyncSlotWaiter] = []
  private var altSpeedUpdateInFlight = false
  private var altSpeedUpdateWaiters: [SyncSlotWaiter] = []
  private var cachedTorrentsByHash: [String: QBittorrentTorrentSnapshot] = [:]
  private var cachedPausedTorrentCount = 0
  private var hasReportedShareLimitAction = false
  private var pendingShareLimits: [String: PendingShareLimitUpdate] = [:]
  private var cachedServerState = QBittorrentServerState()
  private var hasServerState = false
  private var cachedTrackersByHash: [String: CachedTrackersEntry] = [:]
  private var cachedInferredPrivateByHash: [String: Bool] = [:]
  private var cachedFileIndicesByHash: [String: [Int]] = [:]
  private var pendingFileIndexScans: [UUID: Set<String>] = [:]
  private var trackerErrorProbeLastAttempt: [String: Date] = [:]
  private var cachedPropertiesByHash: [String: QBittorrentTorrentProperties] = [:]
  private let transport: any RPCTransport
  private let decoder: JSONDecoder
  private let beforeRequestSnapshot: (@Sendable (String) async -> Void)?
  private let onAltSpeedUpdateQueued: (@Sendable () -> Void)?
  private let retrySleep: @Sendable (UInt64) async throws -> Void

  private static let trackerCacheTTL: TimeInterval = 60
  private static let trackerErrorProbeCooldown: TimeInterval = 15
  private static let maxTrackerProbesPerSync = 8
  private static let torrentInfoHashChunkSize = 100

  private struct CachedTrackersEntry: Sendable {
    let trackers: [TrackerStat]
    let fetchedAt: Date
  }

  private struct ProfileSnapshot: Sendable {
    let profile: ServerProfile
    let epoch: UInt64
    let baseURL: URL
    let originHeader: String?
  }

  private final class LoginHandshake: @unchecked Sendable {
    private enum WaiterState {
      case cancelled
      case waiting(CheckedContinuation<Void, Error>)
    }

    let epoch: UInt64
    private let lock = NSLock()
    private var completed = false
    private var result: Result<Void, Error>?
    private var waiters: [UUID: WaiterState] = [:]

    init(epoch: UInt64) {
      self.epoch = epoch
    }

    func wait() async throws {
      try Task.checkCancellation()
      let waiterID = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          lock.lock()
          if completed, let result {
            lock.unlock()
            continuation.resume(with: result)
            return
          }
          if case .cancelled = waiters.removeValue(forKey: waiterID) {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          waiters[waiterID] = .waiting(continuation)
          lock.unlock()
        }
      } onCancel: {
        cancelWaiter(id: waiterID)
      }
      try Task.checkCancellation()
    }

    private func cancelWaiter(id: UUID) {
      lock.lock()
      if completed {
        lock.unlock()
        return
      }
      switch waiters.removeValue(forKey: id) {
      case .waiting(let continuation):
        lock.unlock()
        continuation.resume(throwing: CancellationError())
      case .cancelled, nil:
        waiters[id] = .cancelled
        lock.unlock()
      }
    }

    func finish(with result: Result<Void, Error>) {
      lock.lock()
      guard !completed else {
        lock.unlock()
        return
      }
      completed = true
      self.result = result
      let states = Array(waiters.values)
      waiters.removeAll()
      lock.unlock()
      for state in states {
        if case .waiting(let continuation) = state {
          continuation.resume(with: result)
        }
      }
    }
  }

  private final class SyncSlotWaiter: @unchecked Sendable {
    private enum State {
      case pending
      case waiting(CheckedContinuation<Void, Error>)
      case granted
      case cancelled
    }

    private let lock = NSLock()
    private var state: State = .pending

    var wasGranted: Bool {
      lock.withLock {
        if case .granted = state {
          return true
        }
        return false
      }
    }

    func wait() async throws {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          lock.lock()
          switch state {
          case .pending:
            if Task.isCancelled {
              state = .cancelled
              lock.unlock()
              continuation.resume(throwing: CancellationError())
              return
            }
            state = .waiting(continuation)
            lock.unlock()

          case .granted:
            lock.unlock()
            continuation.resume()

          case .cancelled, .waiting:
            lock.unlock()
            continuation.resume(throwing: CancellationError())
          }
        }
      } onCancel: {
        cancel()
      }
    }

    func tryGrant() -> Bool {
      lock.lock()
      switch state {
      case .pending:
        state = .granted
        lock.unlock()
        return true

      case .waiting(let continuation):
        state = .granted
        lock.unlock()
        continuation.resume()
        return true

      case .granted, .cancelled:
        lock.unlock()
        return false
      }
    }

    func cancel() {
      lock.lock()
      switch state {
      case .pending:
        state = .cancelled
        lock.unlock()

      case .waiting(let continuation):
        state = .cancelled
        lock.unlock()
        continuation.resume(throwing: CancellationError())

      case .granted, .cancelled:
        lock.unlock()
      }
    }
  }

  /// Creates a qBittorrent backend bound to `profile` and an optional custom `transport`.
  public init(
    profile: ServerProfile,
    transport: any RPCTransport = QBittorrentBackend.defaultSession
  ) {
    self.profile = profile
    self.transport = transport
    self.decoder = JSONDecoder()
    self.beforeRequestSnapshot = nil
    self.onAltSpeedUpdateQueued = nil
    self.retrySleep = { try await Task.sleep(nanoseconds: $0) }
  }

  /// Internal initializer allowing deterministic concurrency hook injection in unit tests.
  init(
    profile: ServerProfile,
    transport: any RPCTransport,
    beforeRequestSnapshot: (@Sendable (String) async -> Void)?,
    onAltSpeedUpdateQueued: (@Sendable () -> Void)? = nil,
    retrySleep: @escaping @Sendable (UInt64) async throws -> Void
  ) {
    self.profile = profile
    self.transport = transport
    self.decoder = JSONDecoder()
    self.beforeRequestSnapshot = beforeRequestSnapshot
    self.onAltSpeedUpdateQueued = onAltSpeedUpdateQueued
    self.retrySleep = retrySleep
  }

  /// Active server profile used for outgoing API requests.
  public var currentProfile: ServerProfile {
    profile
  }

  /// Monotonically incremented epoch bumped whenever connection or credential fields change.
  public var currentProfileEpoch: UInt64 {
    profileEpoch
  }

  /// Current session cookie token and re-authentication count snapshot.
  public var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(
      sessionID: sessionCookie?.value,
      rotationCount: sessionRotationCount
    )
  }

  /// Active recognized session cookie (`SID` or `QBT_SID_<port>`) retained for the current profile.
  public var activeSessionCookie: SessionCookie? {
    sessionCookie
  }

  /// Updates the active server profile, invalidating session cookies and sync caches when needed.
  public func updateProfile(_ newProfile: ServerProfile) {
    let connectionOrCredentialsChanged =
      profile.id != newProfile.id
      || profile.engine != newProfile.engine
      || profile.rpcURL != newProfile.rpcURL
      || profile.host != newProfile.host
      || profile.port != newProfile.port
      || profile.rpcPath != newProfile.rpcPath
      || profile.useHTTPS != newProfile.useHTTPS
      || profile.username != newProfile.username
      || profile.password != newProfile.password

    if connectionOrCredentialsChanged {
      profileEpoch &+= 1
      clearCachedState()
    }
    profile = newProfile
  }

  /// Clears cached session cookie, version cache, and `sync/maindata` state.
  public func clearSession() {
    clearCachedState()
  }

  private func clearCachedTorrents() {
    cachedTorrentsByHash.removeAll()
    cachedPausedTorrentCount = 0
  }

  private func replaceCachedTorrents(
    _ nextTorrents: [String: QBittorrentTorrentSnapshot],
    pausedCount: Int
  ) {
    cachedTorrentsByHash = nextTorrents
    cachedPausedTorrentCount = pausedCount
  }

  private func upsertCachedTorrent(_ snapshot: QBittorrentTorrentSnapshot) {
    let previousStopped = cachedTorrentsByHash[snapshot.hash]?.isStoppedStatus
    cachedTorrentsByHash[snapshot.hash] = snapshot
    let nextStopped = snapshot.isStoppedStatus
    switch (previousStopped, nextStopped) {
    case (nil, true), (false?, true):
      cachedPausedTorrentCount += 1
    case (true?, false):
      cachedPausedTorrentCount = max(0, cachedPausedTorrentCount - 1)
    default:
      break
    }
  }

  @discardableResult
  private func removeCachedTorrent(forHash hash: String) -> QBittorrentTorrentSnapshot? {
    guard let removed = cachedTorrentsByHash.removeValue(forKey: hash) else {
      return nil
    }
    if removed.isStoppedStatus {
      cachedPausedTorrentCount = max(0, cachedPausedTorrentCount - 1)
    }
    return removed
  }

  private func clearCachedState() {
    sessionCookie = nil
    authenticatedEpoch = nil
    authGeneration &+= 1
    cachedWebAPIVersion = nil
    cachedAppVersion = nil
    lastRid = 0
    hasCompletedFullSync = false
    syncGeneration &+= 1
    syncChain = MainDataChain()
    undeliveredRemovals.removeAll()
    cacheResetGeneration &+= 1
    clearCachedTorrents()
    pendingShareLimits.removeAll()
    hasReportedShareLimitAction = false
    cachedServerState = QBittorrentServerState()
    hasServerState = false
    cachedTrackersByHash.removeAll()
    cachedInferredPrivateByHash.removeAll()
    cachedFileIndicesByHash.removeAll()
    pendingFileIndexScans.removeAll()
    trackerErrorProbeLastAttempt.removeAll()
    cachedPropertiesByHash.removeAll()
    if let handshake = activeLoginHandshake {
      activeLoginHandshake = nil
      handshake.finish(with: .failure(TransmissionRPCError.profileChanged))
    }
  }

  // MARK: - Session Methods

  /// Fetches daemon preferences, speed-limit mode, and version metadata.
  public func getSession() async throws -> SessionConfig {
    try await getSession(timeout: 10)
  }

  /// Fetches daemon preferences, speed-limit mode, and version metadata with a custom timeout.
  public func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    async let prefsData = requestData(
      endpoint: "app/preferences",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch
    )
    async let altModeData = requestData(
      endpoint: "transfer/speedLimitsMode",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch
    )

    let rawPrefs = try await prefsData
    let rawAltMode = try await altModeData
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let preferences = try decodeJSON(QBittorrentPreferences.self, from: rawPrefs)
    let altSpeedEnabled = try Self.parseSpeedLimitsMode(rawAltMode)

    try await refreshVersionsIfNeeded(timeout: timeout, expectedEpoch: expectedEpoch)
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let version = cachedAppVersion ?? "qBittorrent"
    return preferences.toSessionConfig(version: version, altSpeedEnabled: altSpeedEnabled)
  }

  /// Applies partial session configuration updates via `app/setPreferences`.
  public func setSession(_ updates: SessionUpdate) async throws {
    try TransmissionRPCClient.validateSessionUpdate(updates)

    var prefs: [String: Any] = [:]
    if let dht = updates.dhtEnabled { prefs["dht"] = dht }
    if let pex = updates.pexEnabled { prefs["pex"] = pex }
    if let lsd = updates.lpdEnabled { prefs["lsd"] = lsd }
    if let dir = updates.downloadDir {
      prefs["save_path"] = dir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let peerPort = updates.peerPort { prefs["listen_port"] = peerPort }
    if let randomPort = updates.peerPortRandomOnStart { prefs["random_port"] = randomPort }
    if let upnp = updates.portForwardingEnabled { prefs["upnp"] = upnp }
    if let incompleteEnabled = updates.incompleteDirEnabled {
      prefs["temp_path_enabled"] = incompleteEnabled
    }
    if let incompleteDir = updates.incompleteDir {
      prefs["temp_path"] = incompleteDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let renamePartial = updates.renamePartialFiles {
      prefs["incomplete_files_ext"] = renamePartial
    }
    if let cacheSize = updates.cacheSizeMB { prefs["disk_cache"] = cacheSize }
    if let globalPeers = updates.peerLimitGlobal { prefs["max_connec"] = globalPeers }
    if let torrentPeers = updates.peerLimitPerTorrent {
      prefs["max_connec_per_torrent"] = torrentPeers
    }
    switch (updates.downloadQueueEnabled, updates.seedQueueEnabled) {
    case (let dlQueueEnabled?, let seedQueueEnabled?):
      prefs["queueing_enabled"] = dlQueueEnabled || seedQueueEnabled
    case (let dlQueueEnabled?, nil):
      prefs["queueing_enabled"] = dlQueueEnabled
    case (nil, let seedQueueEnabled?):
      prefs["queueing_enabled"] = seedQueueEnabled
    case (nil, nil):
      break
    }
    if let dlQueueSize = updates.downloadQueueSize {
      prefs["max_active_downloads"] = dlQueueSize
    }
    if let seedQueueSize = updates.seedQueueSize {
      prefs["max_active_uploads"] = seedQueueSize
    }

    if let dlLimited = updates.speedLimitDownEnabled {
      if !dlLimited {
        prefs["dl_limit"] = 0
      } else if let dlKB = updates.speedLimitDown {
        prefs["dl_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(dlKB)
      }
    } else if let dlKB = updates.speedLimitDown {
      prefs["dl_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(dlKB)
    }

    if let upLimited = updates.speedLimitUpEnabled {
      if !upLimited {
        prefs["up_limit"] = 0
      } else if let upKB = updates.speedLimitUp {
        prefs["up_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(upKB)
      }
    } else if let upKB = updates.speedLimitUp {
      prefs["up_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(upKB)
    }

    if let altDl = updates.altSpeedDown {
      prefs["alt_dl_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(altDl)
    }
    if let altUp = updates.altSpeedUp {
      prefs["alt_up_limit"] = QBittorrentTorrentSnapshot.kibToBytesPerSecond(altUp)
    }
    if let schedEnabled = updates.altSpeedTimeEnabled {
      prefs["scheduler_enabled"] = schedEnabled
    }
    if let beginMin = updates.altSpeedTimeBegin {
      prefs["schedule_from_hour"] = beginMin / 60
      prefs["schedule_from_min"] = beginMin % 60
    }
    if let endMin = updates.altSpeedTimeEnd {
      prefs["schedule_to_hour"] = endMin / 60
      prefs["schedule_to_min"] = endMin % 60
    }
    if let dayMask = updates.altSpeedTimeDay {
      prefs["scheduler_days"] = QBittorrentPreferences.mapBitmaskToSchedulerDays(dayMask)
    }
    if let encryption = updates.encryption {
      switch encryption {
      case .preferred: prefs["encryption"] = 0
      case .required: prefs["encryption"] = 1
      case .tolerated: prefs["encryption"] = 2
      }
    }
    if let utp = updates.utpEnabled {
      prefs["bittorrent_protocol"] = utp ? 0 : 1
    }

    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration

    if !prefs.isEmpty {
      let jsonData = try JSONSerialization.data(withJSONObject: prefs, options: [.sortedKeys])
      guard let jsonString = String(data: jsonData, encoding: .utf8) else {
        throw TransmissionRPCError.encodingError("Failed to encode preferences JSON.")
      }
      _ = try await postForm(
        endpoint: "app/setPreferences",
        fields: [("json", jsonString)],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
    }

    if let desiredAltSpeed = updates.altSpeedEnabled {
      try await acquireAltSpeedUpdateSlot()
      defer { releaseAltSpeedUpdateSlot() }
      guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      let currentData = try await requestData(
        endpoint: "transfer/speedLimitsMode",
        method: "GET",
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      let currentlyEnabled = try Self.parseSpeedLimitsMode(currentData)
      if currentlyEnabled != desiredAltSpeed {
        _ = try await postForm(
          endpoint: "transfer/toggleSpeedLimitsMode",
          fields: [],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
      }
    }
  }

  private static func parseSpeedLimitsMode(_ data: Data) throws -> Bool {
    guard
      let raw = String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    else {
      throw TransmissionRPCError.decodingError(
        "Malformed speedLimitsMode response: expected UTF-8 \"0\" or \"1\"."
      )
    }
    switch raw {
    case "0":
      return false
    case "1":
      return true
    default:
      let preview = String(SensitiveTextRedactor.redactSensitiveText(raw).prefix(32))
      throw TransmissionRPCError.decodingError(
        "Malformed speedLimitsMode response: expected \"0\" or \"1\", got \"\(preview)\"."
      )
    }
  }

  /// Enforces PT Safe Mode (`dht: false, pex: false, lsd: false`) via `app/setPreferences`.
  public func enforcePTSafeMode() async throws {
    try await enforcePTSafeMode(timeout: 10)
  }

  /// Enforces PT Safe Mode (`dht: false, pex: false, lsd: false`) with a custom timeout.
  public func enforcePTSafeMode(timeout: TimeInterval) async throws {
    let payload = #"{"dht":false,"lsd":false,"pex":false}"#
    _ = try await postForm(
      endpoint: "app/setPreferences",
      fields: [("json", payload)],
      timeout: timeout
    )
  }

  /// Fetches global transfer statistics without advancing `sync/maindata` `rid`.
  public func getSessionStats() async throws -> SessionStats {
    try await getSessionStats(timeout: 10)
  }

  /// Fetches global transfer statistics with a custom timeout without advancing `rid`.
  public func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    let transferData = try await requestData(
      endpoint: "transfer/info",
      method: "GET",
      timeout: timeout
    )
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: transferData)

    if !hasCompletedFullSync || (cachedTorrentsByHash.isEmpty && lastRid == 0) {
      let infoData = try await requestData(
        endpoint: "torrents/info",
        method: "GET",
        timeout: timeout
      )
      let patches = try decodeTorrentInfo(from: infoData)
      var tempState = cachedServerState
      tempState.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? 0)
      tempState.upInfoSpeed = max(0, transfer.upInfoSpeed ?? 0)
      tempState.dlInfoData = max(0, transfer.dlInfoData ?? 0)
      tempState.upInfoData = max(0, transfer.upInfoData ?? 0)
      let snapshots = patches.map { patch in
        QBittorrentTorrentSnapshot(hash: patch.hash ?? patch.infohashV1 ?? "", patch: patch)
      }
      return tempState.toSessionStats(torrents: snapshots)
    }

    var state = cachedServerState
    state.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? state.dlInfoSpeed)
    state.upInfoSpeed = max(0, transfer.upInfoSpeed ?? state.upInfoSpeed)
    state.dlInfoData = max(0, transfer.dlInfoData ?? state.dlInfoData)
    state.upInfoData = max(0, transfer.upInfoData ?? state.upInfoData)
    return state.toSessionStats(
      totalCount: cachedTorrentsByHash.count,
      pausedCount: cachedPausedTorrentCount
    )
  }

  /// Fetches global transfer speeds via `transfer/info` without requesting `torrents/info` or
  /// mutating `sync/maindata` `rid` caches.
  public func getTransferSpeeds(timeout: TimeInterval) async throws -> SessionTransferSpeeds {
    let transferData = try await requestData(
      endpoint: "transfer/info",
      method: "GET",
      timeout: timeout
    )
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: transferData)
    return SessionTransferSpeeds(
      downloadSpeed: transfer.dlInfoSpeed ?? 0,
      uploadSpeed: transfer.upInfoSpeed ?? 0
    )
  }

  /// Fetches lightweight torrent summaries via `torrents/info` without mutating `rid` caches.
  public func getFleetTorrentSummaries(
    timeout: TimeInterval = 8
  ) async throws -> [FleetTorrentSummary] {
    let infoData = try await requestData(
      endpoint: "torrents/info",
      method: "GET",
      timeout: timeout
    )
    let patches = try decodeTorrentInfo(from: infoData)
    return patches.map { patch in
      let snapshot = QBittorrentTorrentSnapshot(
        hash: patch.hash ?? patch.infohashV1 ?? "",
        patch: patch
      )
      return FleetTorrentSummary(torrent: snapshot.toTorrent())
    }
  }

  /// Fetches `transfer/info` and `torrents/info` concurrently without mutating `rid` caches.
  public func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    async let transferData = requestData(
      endpoint: "transfer/info",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch
    )
    async let infoData = requestData(
      endpoint: "torrents/info",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch
    )

    let rawTransfer = try await transferData
    let rawInfo = try await infoData
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: rawTransfer)
    let patches = try decodeTorrentInfo(from: rawInfo)

    var tempState = QBittorrentServerState()
    tempState.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? 0)
    tempState.upInfoSpeed = max(0, transfer.upInfoSpeed ?? 0)
    tempState.dlInfoData = max(0, transfer.dlInfoData ?? 0)
    tempState.upInfoData = max(0, transfer.upInfoData ?? 0)

    let snapshots = patches.map { patch in
      QBittorrentTorrentSnapshot(hash: patch.hash ?? patch.infohashV1 ?? "", patch: patch)
    }
    let stats = tempState.toSessionStats(torrents: snapshots)
    let summaries = snapshots.map { FleetTorrentSummary(torrent: $0.toTorrent()) }
    return FleetPollTelemetry(stats: stats, summaries: summaries)
  }

  /// Checks whether qBittorrent reports `"connected"` in `transfer/info`.
  public func portTest() async throws -> Bool {
    let data = try await requestData(endpoint: "transfer/info", method: "GET")
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: data)
    return transfer.connectionStatus?.lowercased() == "connected"
  }

  /// Returns `free_space_on_disk` from `server_state` (or fetches `sync/maindata` read-only if
  /// uncached without mutating `lastRid` or `cachedTorrentsByHash`).
  public func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    if hasServerState {
      return FreeSpaceResult(path: path, sizeBytes: cachedServerState.freeSpaceOnDisk)
    }
    let data = try await requestData(
      endpoint: "sync/maindata",
      method: "GET",
      queryItems: [URLQueryItem(name: "rid", value: "0")]
    )
    let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
    if let torrents = response.torrents {
      for (hash, patch) in torrents { observeShareLimits(patch, fallbackHash: hash) }
    }
    return FreeSpaceResult(
      path: path,
      sizeBytes: response.serverState?.freeSpaceOnDisk ?? -1
    )
  }

  // MARK: - Torrent Queries

  /// Fetches all torrents or a specific subset identified by canonical `TorrentID` values.
  public func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    if let ids {
      let delta = try await fetchInspectorTorrents(
        ids: ids,
        includeFiles: includeFiles,
        includeFileStats: includeFileStats ?? includeFiles,
        includePeers: includePeers,
        includePieces: includePieces
      )
      return delta.torrents
    }

    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration
    let data = try await requestData(endpoint: "torrents/info", method: "GET")
    let patches = try decodeTorrentInfo(from: data)
    let needsDetails =
      includeFiles || (includeFileStats ?? false) || includePeers || includePieces
    if !needsDetails {
      let now = Date()
      let snapshots = patches.map { patch in
        let normalizedHash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
        return QBittorrentTorrentSnapshot(hash: normalizedHash, patch: patch)
      }
      for snapshot in snapshots where !snapshot.hash.isEmpty {
        guard let entry = cachedTrackersByHash[snapshot.hash] else { continue }
        let isExpired = now.timeIntervalSince(entry.fetchedAt) >= Self.trackerCacheTTL
        let recoveredToWorkingTracker =
          !snapshot.tracker.isEmpty
          && !entry.trackers.contains {
            $0.announce == snapshot.tracker && $0.lastAnnounceSucceeded
          }
        if isExpired || recoveredToWorkingTracker {
          cachedTrackersByHash.removeValue(forKey: snapshot.hash)
        }
      }
      await probeTrackersForSnapshots(
        snapshots,
        now: now,
        expectedEpoch: expectedEpoch,
        expectedResetGen: expectedResetGen
      )
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      return snapshots.map { snapshot in
        snapshot.toTorrent(
          cachedTrackers: cachedTrackersByHash[snapshot.hash]?.trackers,
          properties: cachedPropertiesByHash[snapshot.hash],
          inferredPrivate: cachedInferredPrivateByHash[snapshot.hash]
        )
      }
    }

    let resolvedIDs = patches.compactMap { patch -> TorrentID? in
      let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      return TorrentID(validating: hash)
    }
    guard !resolvedIDs.isEmpty else { return [] }
    let delta = try await fetchInspectorTorrents(
      ids: resolvedIDs,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats ?? includeFiles,
      includePeers: includePeers,
      includePieces: includePieces
    )
    return delta.torrents
  }

  /// Queries incremental `sync/maindata` deltas since `lastRid`.
  public func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    try await getTorrentDelta(
      target: .recentlyActive,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
  }

  /// Executes `sync/maindata` or per-torrent inspector queries for `target`.
  public func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> TorrentDeltaResponse {
    switch target {
    case .all:
      return try await performSyncMainData(resetToFull: true)

    case .recentlyActive:
      return try await performSyncMainData(resetToFull: false)

    case .ids(let ids):
      return try await fetchInspectorTorrents(
        ids: ids,
        includeFiles: includeFiles,
        includeFileStats: includeFileStats ?? includeFiles,
        includePeers: includePeers,
        includePieces: includePieces
      )
    }
  }

  // A full snapshot starts a new chain. Probes still running on the old chain must
  // see its cancellations without invalidating the new snapshot or its deltas.
  private final class MainDataChain {
    var firstCancelledGeneration: UInt64?
  }

  private struct PendingMainDataSync: Sendable {
    let snapshotsToEmit: [QBittorrentTorrentSnapshot]
    let sessionStats: SessionStats
    let removedIDs: [TorrentID]
    let now: Date
  }

  private func performSyncMainData(resetToFull: Bool) async throws -> TorrentDeltaResponse {
    try await acquireSyncMainDataSlot()
    let expectedEpoch = profileEpoch
    let expectedSyncGen = syncGeneration
    let expectedResetGen = cacheResetGeneration
    let requestRid = resetToFull ? 0 : lastRid
    let pending: PendingMainDataSync
    do {
      let data = try await requestData(
        endpoint: "sync/maindata",
        method: "GET",
        queryItems: [URLQueryItem(name: "rid", value: String(requestRid))]
      )
      let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
      guard
        profileEpoch == expectedEpoch,
        syncGeneration == expectedSyncGen,
        cacheResetGeneration == expectedResetGen
      else {
        throw TransmissionRPCError.profileChanged
      }
      if requestRid == 0 || response.fullUpdate == true {
        pending = applyFullMainDataSyncState(response)
      } else {
        guard syncChain.firstCancelledGeneration == nil else {
          throw TransmissionRPCError.profileChanged
        }
        pending = applyIncrementalMainDataSyncState(response)
      }
      releaseSyncMainDataSlot()
    } catch {
      releaseSyncMainDataSlot()
      throw error
    }

    let chain = syncChain
    let appliedGeneration = syncGeneration
    // Cache eviction precedes tracker probes. A full read can start before this
    // response is delivered or discarded, so remember its removals until delivery.
    for id in pending.removedIDs {
      undeliveredRemovals[id.rawValue] = appliedGeneration
    }
    await probeTrackersForSnapshots(
      pending.snapshotsToEmit,
      now: pending.now,
      expectedEpoch: expectedEpoch,
      expectedResetGen: expectedResetGen
    )
    if Task.isCancelled {
      if profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen {
        chain.firstCancelledGeneration = min(
          chain.firstCancelledGeneration ?? appliedGeneration, appliedGeneration
        )
        if chain === syncChain {
          lastRid = 0
        }
      }
      throw CancellationError()
    }
    guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    if let cancelled = chain.firstCancelledGeneration, cancelled < appliedGeneration {
      throw TransmissionRPCError.profileChanged
    }
    for id in pending.removedIDs where undeliveredRemovals[id.rawValue] == appliedGeneration {
      undeliveredRemovals.removeValue(forKey: id.rawValue)
    }
    return buildMainDataResponse(from: pending)
  }

  private func acquireSyncMainDataSlot() async throws {
    try Task.checkCancellation()
    if !syncMainDataInFlight {
      syncMainDataInFlight = true
      return
    }
    let waiter = SyncSlotWaiter()
    syncMainDataWaiters.append(waiter)
    do {
      try await waiter.wait()
    } catch {
      syncMainDataWaiters.removeAll { $0 === waiter }
      if waiter.wasGranted {
        releaseSyncMainDataSlot()
      }
      throw error
    }
    if Task.isCancelled {
      releaseSyncMainDataSlot()
      throw CancellationError()
    }
  }

  private func releaseSyncMainDataSlot() {
    while !syncMainDataWaiters.isEmpty {
      let next = syncMainDataWaiters.removeFirst()
      if next.tryGrant() {
        return
      }
    }
    syncMainDataInFlight = false
  }

  private func acquireAltSpeedUpdateSlot() async throws {
    try Task.checkCancellation()
    if !altSpeedUpdateInFlight {
      altSpeedUpdateInFlight = true
      return
    }
    let waiter = SyncSlotWaiter()
    altSpeedUpdateWaiters.append(waiter)
    onAltSpeedUpdateQueued?()
    do {
      try await waiter.wait()
    } catch {
      altSpeedUpdateWaiters.removeAll { $0 === waiter }
      if waiter.wasGranted {
        releaseAltSpeedUpdateSlot()
      }
      throw error
    }
    if Task.isCancelled {
      releaseAltSpeedUpdateSlot()
      throw CancellationError()
    }
  }

  private func releaseAltSpeedUpdateSlot() {
    while !altSpeedUpdateWaiters.isEmpty {
      let next = altSpeedUpdateWaiters.removeFirst()
      if next.tryGrant() {
        return
      }
    }
    altSpeedUpdateInFlight = false
  }

  /// Fetches lightweight file lists for collision checks using bounded concurrency.
  public func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    guard !ids.isEmpty else { return [:] }
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration

    var seen = Set<TorrentID>()
    let uniqueIDs = ids.filter { seen.insert($0).inserted }

    // Track missing mappings per scan so removing a torrent invalidates all pending writes.
    let scanID = UUID()
    pendingFileIndexScans[scanID] = Set(
      uniqueIDs.map(\.rawValue).filter { cachedFileIndicesByHash[$0]?.isEmpty ?? true }
    )
    defer { pendingFileIndexScans.removeValue(forKey: scanID) }
    let result: [TorrentID: [TorrentFile]]
    do {
      result = try await withThrowingTaskGroup(
        of: (id: TorrentID, indices: [Int], files: [TorrentFile]).self
      ) { group in
        var iterator = uniqueIDs.makeIterator()
        var entries: [TorrentID: [TorrentFile]] = [:]
        entries.reserveCapacity(uniqueIDs.count)

        func enqueueNext() throws -> Bool {
          try Task.checkCancellation()
          guard
            profileEpoch == expectedEpoch,
            cacheResetGeneration == expectedResetGen
          else {
            throw TransmissionRPCError.profileChanged
          }
          guard let nextID = iterator.next() else { return false }
          group.addTask {
            let data = try await self.fetchFileListData(
              forHash: nextID.rawValue,
              expectedEpoch: expectedEpoch,
              expectedResetGen: expectedResetGen
            )
            try Task.checkCancellation()
            let decoded = try Self.decodeSortedFiles(from: data)
            return (id: nextID, indices: decoded.indices, files: decoded.files)
          }
          return true
        }

        let initialBatch = min(Self.maxConcurrentFileListRequests, uniqueIDs.count)
        for _ in 0..<initialBatch {
          guard try enqueueNext() else { break }
        }

        while let entry = try await group.next() {
          try Task.checkCancellation()
          guard
            profileEpoch == expectedEpoch,
            cacheResetGeneration == expectedResetGen
          else {
            group.cancelAll()
            throw TransmissionRPCError.profileChanged
          }
          entries[entry.id] = entry.files
          // A later sibling failure invalidates the collision report, but this hash's
          // wire indices are already known. Preserve any newer inspector mapping.
          let hash = entry.id.rawValue
          if !entry.indices.isEmpty,
            pendingFileIndexScans[scanID]?.contains(hash) == true,
            cachedFileIndicesByHash[hash]?.isEmpty ?? true
          {
            cachedFileIndicesByHash[hash] = entry.indices
          }
          _ = try enqueueNext()
        }
        return entries
      }
    } catch is CancellationError {
      if Task.isCancelled {
        throw CancellationError()
      }
      if profileEpoch != expectedEpoch || cacheResetGeneration != expectedResetGen {
        throw TransmissionRPCError.profileChanged
      }
      throw CancellationError()
    } catch {
      if profileEpoch != expectedEpoch || cacheResetGeneration != expectedResetGen {
        throw TransmissionRPCError.profileChanged
      }
      throw error
    }

    try Task.checkCancellation()
    guard
      profileEpoch == expectedEpoch,
      cacheResetGeneration == expectedResetGen
    else {
      throw TransmissionRPCError.profileChanged
    }

    return result
  }

  private func fetchFileListData(
    forHash hash: String,
    expectedEpoch: UInt64,
    expectedResetGen: UInt64
  ) async throws -> Data {
    try Task.checkCancellation()
    guard
      profileEpoch == expectedEpoch,
      cacheResetGeneration == expectedResetGen
    else {
      throw TransmissionRPCError.profileChanged
    }
    let data = try await requestData(
      endpoint: "torrents/files",
      method: "GET",
      queryItems: [URLQueryItem(name: "hash", value: hash)],
      expectedCacheResetGeneration: expectedResetGen
    )
    try Task.checkCancellation()
    guard
      profileEpoch == expectedEpoch,
      cacheResetGeneration == expectedResetGen
    else {
      throw TransmissionRPCError.profileChanged
    }
    return data
  }

  private static func decodeSortedFiles(
    from data: Data
  ) throws -> (indices: [Int], files: [TorrentFile]) {
    let dtos: [QBittorrentFileDTO]
    do {
      dtos = try JSONDecoder().decode([QBittorrentFileDTO].self, from: data)
    } catch {
      throw TransmissionRPCError.decodingError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    let sorted = sortFileDTOs(dtos)
    return (extractFileIndices(from: sorted), sorted.map { $0.toFileAndStat().0 })
  }

  private func evictFileIndices(for hash: String) {
    cachedFileIndicesByHash.removeValue(forKey: hash)
    for scanID in pendingFileIndexScans.keys {
      pendingFileIndexScans[scanID]?.remove(hash)
    }
  }

  // MARK: - Torrent Mutations

  /// Adds a torrent from base64-encoded `.torrent` metainfo via multipart upload.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck? = nil
  ) async throws -> AddTorrentResult {
    guard let torrentData = Data(base64Encoded: metainfoBase64, options: .ignoreUnknownCharacters),
      !torrentData.isEmpty
    else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Invalid torrent metainfo data."))
    }

    let metadata = try? TorrentFileParser.parse(data: torrentData)
    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let normalizedUnwanted = try Self.validateNonNegativeFileIndices(filesUnwanted)
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)

    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    try await refreshVersionsIfNeeded(expectedEpoch: expectedEpoch)
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let effectivePaused = !normalizedUnwanted.isEmpty ? true : paused
    var fields = pauseFieldsForAddTorrent(paused: effectivePaused)
    if let trimmedDir, !trimmedDir.isEmpty {
      fields.append(("savepath", trimmedDir))
      fields.append(("autoTMM", "false"))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let responseData = try await postMultipartTorrent(
      torrentData: torrentData,
      fields: fields,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch
    )
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let body =
      String(data: responseData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.rpcError(result: "Fails.")
    }

    let hash = metadata?.infoHash?.lowercased() ?? ""
    let canonicalID =
      TorrentID(validating: hash)
      ?? .fallback(
        transmissionID: QBittorrentTorrentSnapshot.nonTrappingFallbackID(for: metainfoBase64)
      )

    var effectiveTargetID = canonicalID
    if !normalizedUnwanted.isEmpty, !hash.isEmpty {
      effectiveTargetID = try await setFilesWantedForAddedTorrent(
        canonicalID: canonicalID,
        hash: hash,
        fileIndices: normalizedUnwanted,
        wanted: false,
        expectedEpoch: expectedEpoch
      )
      guard profileEpoch == expectedEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if !paused {
        try await performStartOrStop(
          ids: [effectiveTargetID],
          isStart: true,
          expectedEpoch: expectedEpoch
        )
      }
    }

    return AddTorrentResult(
      id: effectiveTargetID,
      transmissionID: 0,
      name: SensitiveTextRedactor.redactSensitiveText(metadata?.name ?? "Torrent"),
      hashString: effectiveTargetID.isFallbackTransmissionID ? hash : effectiveTargetID.rawValue,
      isDuplicate: false
    )
  }

  /// Adds a torrent from a magnet URI or URL via `torrents/add`.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck? = nil
  ) async throws -> AddTorrentResult {
    let trimmed = filenameOrMagnet.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Torrent URL or magnet cannot be empty."))
    }

    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)

    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    try await refreshVersionsIfNeeded(expectedEpoch: expectedEpoch)
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    var fields: [(String, String)] = [("urls", trimmed)]
    fields.append(contentsOf: pauseFieldsForAddTorrent(paused: paused))
    if let trimmedDir, !trimmedDir.isEmpty {
      fields.append(("savepath", trimmedDir))
      fields.append(("autoTMM", "false"))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let responseData = try await postForm(
      endpoint: "torrents/add",
      fields: fields,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch
    )
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let body =
      String(data: responseData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.rpcError(result: "Fails.")
    }

    let parsedMagnet = MagnetLinkParser.parse(trimmed)
    let hash = parsedMagnet?.infoHash ?? ""
    let canonicalID =
      TorrentID(validating: hash)
      ?? .fallback(
        transmissionID: QBittorrentTorrentSnapshot.nonTrappingFallbackID(for: trimmed)
      )

    return AddTorrentResult(
      id: canonicalID,
      transmissionID: 0,
      name: SensitiveTextRedactor.redactTorrentSourceName(
        parsedMagnet?.name ?? trimmed,
        matchesSource: trimmed
      ),
      hashString: hash,
      isDuplicate: false
    )
  }

  /// Starts the specified torrents (or all torrents when `ids` is `nil`).
  public func startTorrents(ids: [TorrentID]?) async throws {
    try await performStartOrStop(ids: ids, isStart: true)
  }

  /// Stops the specified torrents (or all torrents when `ids` is `nil`).
  public func stopTorrents(ids: [TorrentID]?) async throws {
    try await performStartOrStop(ids: ids, isStart: false)
  }

  /// Re-checks local data for the specified torrents.
  public func verifyTorrents(ids: [TorrentID]) async throws {
    guard !ids.isEmpty else { return }
    _ = try await postForm(
      endpoint: "torrents/recheck",
      fields: [("hashes", joinHashes(ids))]
    )
  }

  /// Re-announces the specified torrents to their trackers.
  public func reannounceTorrents(ids: [TorrentID]) async throws {
    guard !ids.isEmpty else { return }
    _ = try await postForm(
      endpoint: "torrents/reannounce",
      fields: [("hashes", joinHashes(ids))]
    )
    for id in ids {
      cachedTrackersByHash.removeValue(forKey: id.rawValue)
      trackerErrorProbeLastAttempt.removeValue(forKey: id.rawValue)
    }
  }

  /// Removes the specified torrents, optionally deleting local data.
  public func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    guard !ids.isEmpty else { return }
    _ = try await postForm(
      endpoint: "torrents/delete",
      fields: [
        ("hashes", joinHashes(ids)),
        ("deleteFiles", deleteLocalData ? "true" : "false"),
      ],
      timeout: deleteLocalData ? 60 : 10
    )
    for id in ids {
      pendingShareLimits.removeValue(forKey: id.rawValue)
      removeCachedTorrent(forHash: id.rawValue)
      cachedTrackersByHash.removeValue(forKey: id.rawValue)
      cachedInferredPrivateByHash.removeValue(forKey: id.rawValue)
      evictFileIndices(for: id.rawValue)
      trackerErrorProbeLastAttempt.removeValue(forKey: id.rawValue)
      cachedPropertiesByHash.removeValue(forKey: id.rawValue)
    }
  }

  /// Updates wanted/unwanted selection for file indices inside `torrentID`.
  public func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    try await performSetFilesWanted(
      torrentID: torrentID,
      fileIndices: fileIndices,
      wanted: wanted,
      expectedEpoch: nil
    )
  }

  private func performSetFilesWanted(
    torrentID: TorrentID,
    fileIndices: [Int],
    wanted: Bool,
    expectedEpoch: UInt64?
  ) async throws {
    guard !fileIndices.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    let normalized = try Self.validateNonNegativeFileIndices(fileIndices)
    let hash = torrentID.rawValue
    let targetEpoch = expectedEpoch ?? profileEpoch
    guard profileEpoch == targetEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let expectedResetGen = cacheResetGeneration
    if cachedFileIndicesByHash[hash] == nil {
      do {
        let filesData = try await requestData(
          endpoint: "torrents/files",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)],
          expectedEpoch: targetEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
        try Task.checkCancellation()
        guard profileEpoch == targetEpoch && cacheResetGeneration == expectedResetGen else {
          throw TransmissionRPCError.profileChanged
        }
        let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
        if !dtos.isEmpty {
          let sortedDTOs = Self.sortFileDTOs(dtos)
          cachedFileIndicesByHash[hash] = Self.extractFileIndices(from: sortedDTOs)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch let rpcError as TransmissionRPCError {
        switch rpcError {
        case .profileChanged, .unauthorized, .forbidden:
          throw rpcError
        default:
          break
        }
      } catch {
        // Best-effort fallback to raw positional indices when file listing cannot be decoded.
      }
    }
    try Task.checkCancellation()
    guard profileEpoch == targetEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let mappedIndices = mapFileIndices(normalized, for: hash)
    let idList = mappedIndices.map(String.init).joined(separator: "|")
    _ = try await postForm(
      endpoint: "torrents/filePrio",
      fields: [
        ("hash", hash),
        ("id", idList),
        ("priority", wanted ? "1" : "0"),
      ],
      expectedEpoch: targetEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
  }

  /// Updates download priority for file indices inside `torrentID`.
  public func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    guard !fileIndices.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    let normalized = try Self.validateNonNegativeFileIndices(fileIndices)
    let hash = torrentID.rawValue
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration
    let expectedSyncGen = syncGeneration
    let operationID = UUID()
    pendingFileIndexScans[operationID] = [hash]
    defer { pendingFileIndexScans.removeValue(forKey: operationID) }

    let filesData = try await requestData(
      endpoint: "torrents/files",
      method: "GET",
      queryItems: [URLQueryItem(name: "hash", value: hash)],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
    let sortedDTOs = Self.sortFileDTOs(dtos)
    if syncGeneration == expectedSyncGen,
      pendingFileIndexScans[operationID]?.contains(hash) == true
    {
      cachedFileIndicesByHash[hash] = Self.extractFileIndices(from: sortedDTOs)
    }

    var targetWireIDs: [Int] = []
    for position in normalized {
      guard position < sortedDTOs.count else { continue }
      let dto = sortedDTOs[position]
      guard dto.priority != 0 else { continue }
      targetWireIDs.append(dto.index ?? position)
    }
    guard !targetWireIDs.isEmpty else { return }

    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let qbPriority: String
    switch priority {
    case .high: qbPriority = "6"
    case .normal, .low: qbPriority = "1"
    }
    let idList = targetWireIDs.map(String.init).joined(separator: "|")
    _ = try await postForm(
      endpoint: "torrents/filePrio",
      fields: [
        ("hash", hash),
        ("id", idList),
        ("priority", qbPriority),
      ],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
  }

  /// Updates per-torrent ratio and idle seeding limits for `ids`, preserving unspecified limits.
  public func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try TransmissionRPCClient.validateTorrentSeedingLimitsUpdate(update)
    guard update.hasAnyUpdate else { return }

    try validateBoundProfile()
    let expectedReset = cacheResetGeneration
    // A newer edit supersedes this operation for overlapping hashes, even if the
    // numeric limits are unchanged or the torrent has never been cached.
    let operation = UUID()
    for id in ids { pendingShareLimits[id.rawValue] = PendingShareLimitUpdate(id: operation) }
    defer {
      for id in ids where pendingShareLimits[id.rawValue]?.id == operation {
        pendingShareLimits.removeValue(forKey: id.rawValue)
      }
    }
    try await refreshVersionsIfNeeded()
    try validateShareLimits(ids, operation: operation, reset: expectedReset)
    let requiresAction =
      cachedWebAPIVersion?.requiresShareLimitAction
      ?? (cachedAppVersion.flatMap(QBittorrentWebAPIVersion.init(parsing:))
        .map { $0 >= QBittorrentWebAPIVersion(major: 5, minor: 2, patch: 0) } ?? false)
    let snapshotsByHash = try await shareLimitSnapshots(ids: ids, requiresAction: requiresAction)
    // A sync may finish after info even though it sampled the torrent first. Neither
    // response can safely override the other if they disagree.
    let refreshed = snapshotsByHash.mapValues(ShareLimitKey.from)
    try validateShareLimits(
      ids, operation: operation, refreshed: refreshed, reset: expectedReset
    )

    var orderedGroups: [(key: ShareLimitKey, ids: [TorrentID])] = []
    var groupIndexByKey: [ShareLimitKey: Int] = [:]

    for id in ids {
      let existing = snapshotsByHash[id.rawValue]
      let resolvedAction = existing?.shareLimitAction
      let resolvedRatio: Double
      switch update.seedRatioMode {
      case .none:
        if let explicitLimit = update.seedRatioLimit {
          resolvedRatio = explicitLimit
        } else {
          resolvedRatio = existing?.ratioLimit ?? -2
        }
      case .global:
        resolvedRatio = -2
      case .unlimited:
        resolvedRatio = -1
      case .single:
        if let explicitLimit = update.seedRatioLimit {
          resolvedRatio = explicitLimit
        } else if let existingRatio = existing?.ratioLimit, existingRatio >= 0 {
          resolvedRatio = existingRatio
        } else {
          resolvedRatio = 2.0
        }
      }

      let resolvedSeedingTime = existing?.seedingTimeLimit ?? -2

      let resolvedIdleLimit: Int
      switch update.seedIdleMode {
      case .none:
        if let explicitIdle = update.seedIdleLimit {
          resolvedIdleLimit = explicitIdle
        } else {
          resolvedIdleLimit = existing?.inactiveSeedingTimeLimit ?? -2
        }
      case .global:
        resolvedIdleLimit = -2
      case .unlimited:
        resolvedIdleLimit = -1
      case .single:
        if let explicitIdle = update.seedIdleLimit {
          resolvedIdleLimit = explicitIdle
        } else if let existingIdle = existing?.inactiveSeedingTimeLimit, existingIdle > 0 {
          resolvedIdleLimit = existingIdle
        } else {
          resolvedIdleLimit = 30
        }
      }

      let key = ShareLimitKey(
        ratioLimit: resolvedRatio,
        seedingTimeLimit: resolvedSeedingTime,
        inactiveSeedingTimeLimit: resolvedIdleLimit,
        shareLimitAction: resolvedAction
      )
      if let idx = groupIndexByKey[key] {
        orderedGroups[idx].ids.append(id)
      } else {
        groupIndexByKey[key] = orderedGroups.count
        orderedGroups.append((key: key, ids: [id]))
      }
    }

    for group in orderedGroups {
      var fields: [(String, String)] = [
        ("hashes", joinHashes(group.ids)),
        ("ratioLimit", String(group.key.ratioLimit)),
        ("seedingTimeLimit", String(group.key.seedingTimeLimit)),
        ("inactiveSeedingTimeLimit", String(group.key.inactiveSeedingTimeLimit)),
      ]
      if let shareLimitAction = group.key.shareLimitAction {
        fields.append(("shareLimitAction", shareLimitAction))
      }
      // Check again after authentication, including a retry following a 403. An earlier
      // group may have been in flight when a sync changed a later group's action.
      _ = try await postForm(endpoint: "torrents/setShareLimits", fields: fields) {
        try await self.validateShareLimits(
          group.ids, operation: operation, refreshed: refreshed, reset: expectedReset
        )
        return true
      }
      for id in group.ids {
        guard let pending = pendingShareLimits[id.rawValue], pending.id == operation,
          pending.observed == nil || pending.observed == refreshed[id.rawValue]
        else { continue }
        cachedTorrentsByHash[id.rawValue]?.ratioLimit = group.key.ratioLimit
        cachedTorrentsByHash[id.rawValue]?.seedingTimeLimit = group.key.seedingTimeLimit
        cachedTorrentsByHash[id.rawValue]?.inactiveSeedingTimeLimit =
          group.key.inactiveSeedingTimeLimit
      }
    }
  }

  /// Replaces the tag list on `ids` by diffing against cached or fetched tags.
  public func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let targetLabels = Set(try Self.validateOutgoingLabels(labels))

    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration

    var existingByHash: [String: Set<String>] = [:]
    var uncachedHashes: [String] = []
    for id in ids {
      if let snapshot = cachedTorrentsByHash[id.rawValue] {
        existingByHash[id.rawValue] = Set(snapshot.parsedTags)
      } else {
        uncachedHashes.append(id.rawValue)
      }
    }

    if !uncachedHashes.isEmpty {
      let patches = try await fetchTorrentInfoPatches(
        hashes: uncachedHashes,
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? "")
        let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
        existingByHash[hash] = Set(snapshot.parsedTags)
      }
    }

    guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }

    var allExisting = Set<String>()
    for tags in existingByHash.values {
      allExisting.formUnion(tags)
    }

    let toRemove = allExisting.subtracting(targetLabels).sorted()
    let toAdd = targetLabels.sorted()
    let hashes = joinHashes(ids)

    if !toRemove.isEmpty {
      _ = try await postForm(
        endpoint: "torrents/removeTags",
        fields: [("hashes", hashes), ("tags", toRemove.joined(separator: ","))],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
    }
    if !toAdd.isEmpty {
      _ = try await postForm(
        endpoint: "torrents/addTags",
        fields: [("hashes", hashes), ("tags", toAdd.joined(separator: ","))],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
    }

    guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let joinedTags = toAdd.joined(separator: ", ")
    for id in ids {
      cachedTorrentsByHash[id.rawValue]?.tags = joinedTags
    }
  }

  private static func validateOutgoingLabels(_ labels: [String]) throws -> [String] {
    var seenKeys = Set<String>()
    var normalized: [String] = []
    for raw in labels {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw TransmissionRPCError.invalidArgument(L10n.string("Label cannot be empty."))
      }
      guard !trimmed.contains(",") else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Labels cannot contain commas.")
        )
      }
      let key = trimmed.lowercased()
      if seenKeys.insert(key).inserted {
        normalized.append(trimmed)
      }
    }
    return normalized
  }

  /// Relocates the download directory for `ids` via `torrents/setLocation`.
  public func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    guard move else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string(
          "qBittorrent always moves files on disk when changing location and does not support "
            + "metadata-only relinking."
        )
      )
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Destination path cannot be empty."))
    }
    _ = try await postForm(
      endpoint: "torrents/setLocation",
      fields: [
        ("hashes", joinHashes(ids)),
        ("location", trimmed),
      ],
      timeout: 60
    )
    for id in ids {
      cachedTorrentsByHash[id.rawValue]?.savePath = trimmed
      cachedPropertiesByHash.removeValue(forKey: id.rawValue)
    }
  }

  /// Applies per-torrent download and upload limits via `setDownloadLimit` / `setUploadLimit`.
  public func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    if update.downloadLimited == true && update.downloadLimit == nil {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled download limit must be at least 1 KB/s.")
      )
    }
    if update.uploadLimited == true && update.uploadLimit == nil {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled upload limit must be at least 1 KB/s.")
      )
    }
    try TransmissionRPCClient.validateTorrentBandwidthUpdate(update)
    guard update.hasAnyUpdate else { return }

    let hashes = joinHashes(ids)
    if let dlLimited = update.downloadLimited {
      let bytes =
        dlLimited
        ? QBittorrentTorrentSnapshot.kibToBytesPerSecond(update.downloadLimit ?? 0)
        : 0
      _ = try await postForm(
        endpoint: "torrents/setDownloadLimit",
        fields: [("hashes", hashes), ("limit", String(bytes))]
      )
    } else if let dlLimit = update.downloadLimit {
      let bytes = QBittorrentTorrentSnapshot.kibToBytesPerSecond(dlLimit)
      _ = try await postForm(
        endpoint: "torrents/setDownloadLimit",
        fields: [("hashes", hashes), ("limit", String(bytes))]
      )
    }

    if let upLimited = update.uploadLimited {
      let bytes =
        upLimited
        ? QBittorrentTorrentSnapshot.kibToBytesPerSecond(update.uploadLimit ?? 0)
        : 0
      _ = try await postForm(
        endpoint: "torrents/setUploadLimit",
        fields: [("hashes", hashes), ("limit", String(bytes))]
      )
    } else if let upLimit = update.uploadLimit {
      let bytes = QBittorrentTorrentSnapshot.kibToBytesPerSecond(upLimit)
      _ = try await postForm(
        endpoint: "torrents/setUploadLimit",
        fields: [("hashes", hashes), ("limit", String(bytes))]
      )
    }
  }

  /// Reorders the specified torrents in the qBittorrent queue.
  public func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let endpoint: String
    switch action {
    case .moveToTop: endpoint = "torrents/topPrio"
    case .moveUp: endpoint = "torrents/increasePrio"
    case .moveDown: endpoint = "torrents/decreasePrio"
    case .moveToBottom: endpoint = "torrents/bottomPrio"
    }
    _ = try await postForm(endpoint: endpoint, fields: [("hashes", joinHashes(ids))])
  }

  /// Applies tracker add/remove/replace mutations on `ids`.
  public func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try TransmissionRPCClient.validateTorrentTrackerUpdate(update)
    guard update.hasAnyUpdate else { return }
    if update.trackerList != nil && !update.hasLegacyMutations {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("qBittorrent does not support replacing trackerList directly.")
      )
    }

    defer {
      for id in ids {
        cachedTrackersByHash.removeValue(forKey: id.rawValue)
      }
    }

    let needsPreMutationSnapshot =
      !(update.trackerRemove ?? []).isEmpty || !(update.trackerReplace ?? []).isEmpty
    var resolvedRemoveURLsByHash: [String: [String]] = [:]
    var resolvedReplacementsByHash: [String: [(origURL: String, newURL: String)]] = [:]
    if needsPreMutationSnapshot {
      for id in ids {
        let trackers = try await resolveTrackers(
          for: id.rawValue,
          forceRefresh: true
        ).trackers
        if let trackerRemove = update.trackerRemove, !trackerRemove.isEmpty {
          var urlsToRemove: [String] = []
          var seen = Set<Data>()
          for targetID in trackerRemove {
            let expectedURL: String?
            if let expectedRemoveURLs = update.expectedTrackerRemoveURLs {
              guard let mappedURL = expectedRemoveURLs[targetID] else {
                throw TransmissionRPCError.invalidArgument(
                  L10n.string("Tracker is no longer available on this torrent.")
                )
              }
              expectedURL = mappedURL
            } else {
              expectedURL = nil
            }
            guard
              let url = resolveTrackerURL(
                id: targetID,
                expectedURL: expectedURL,
                in: trackers
              )
            else {
              throw TransmissionRPCError.invalidArgument(
                L10n.string("Tracker is no longer available on this torrent.")
              )
            }
            if seen.insert(TrackerURLValidator.identityBytes(url)).inserted {
              urlsToRemove.append(url)
            }
          }
          resolvedRemoveURLsByHash[id.rawValue] = urlsToRemove
        }
        if let trackerReplace = update.trackerReplace, !trackerReplace.isEmpty {
          var replacements: [(origURL: String, newURL: String)] = []
          for replacement in trackerReplace {
            guard
              let origURL = resolveTrackerURL(
                id: replacement.id,
                expectedURL: replacement.expectedAnnounce,
                in: trackers
              )
            else {
              throw TransmissionRPCError.invalidArgument(
                L10n.string("Tracker is no longer available on this torrent.")
              )
            }
            switch TrackerURLValidator.normalizeAndValidate(replacement.announce) {
            case .success(let newURL):
              replacements.append((origURL: origURL, newURL: newURL))
            case .failure(let error):
              throw TransmissionRPCError.invalidArgument(error.localizedDescription)
            }
          }
          resolvedReplacementsByHash[id.rawValue] = replacements
        }
      }
    }

    if let trackerAdd = update.trackerAdd, !trackerAdd.isEmpty {
      var seenURLs = Set<String>()
      var validURLs: [String] = []
      for raw in trackerAdd {
        if case .success(let normalized) = TrackerURLValidator.normalizeAndValidate(raw),
          seenURLs.insert(normalized).inserted
        {
          validURLs.append(normalized)
        }
      }
      if !validURLs.isEmpty {
        let joined = validURLs.joined(separator: "\n")
        for id in ids {
          _ = try await postForm(
            endpoint: "torrents/addTrackers",
            fields: [("hash", id.rawValue), ("urls", joined)]
          )
        }
      }
    }

    if let trackerRemove = update.trackerRemove, !trackerRemove.isEmpty {
      for id in ids {
        let urlsToRemove = resolvedRemoveURLsByHash[id.rawValue] ?? []
        if !urlsToRemove.isEmpty {
          _ = try await postForm(
            endpoint: "torrents/removeTrackers",
            fields: [("hash", id.rawValue), ("urls", urlsToRemove.joined(separator: "|"))]
          )
        }
      }
    }

    if let trackerReplace = update.trackerReplace, !trackerReplace.isEmpty {
      try await refreshVersionsIfNeeded()
      for id in ids {
        for replacement in resolvedReplacementsByHash[id.rawValue] ?? [] {
          _ = try await postForm(
            endpoint: "torrents/editTracker",
            fields: editTrackerFields(
              hash: id.rawValue,
              origURL: replacement.origURL,
              newURL: replacement.newURL
            )
          )
        }
      }
    }
  }

  /// Updates trackers on `ids`, using `fallbackUpdate` since qBittorrent lacks `trackerList`.
  public func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    if fallbackUpdate.hasLegacyMutations {
      try await setTorrentTrackers(ids: ids, update: fallbackUpdate)
    } else if trackerList != nil {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("qBittorrent does not support replacing trackerList directly.")
      )
    }
  }

  // MARK: - Sync & Inspector Helpers

  private func applyFullMainDataSyncState(
    _ response: QBittorrentSyncMainDataResponse
  ) -> PendingMainDataSync {
    let now = Date()
    let previousTorrents = cachedTorrentsByHash
    let previousKeys = Set(previousTorrents.keys)
    var nextTorrents: [String: QBittorrentTorrentSnapshot] = [:]
    var nextPausedCount = 0
    if let rawTorrents = response.torrents {
      nextTorrents.reserveCapacity(rawTorrents.count)
      for (key, patch) in rawTorrents {
        let normalized = TorrentID.normalize(patch.hash ?? key)
        let snapshot = QBittorrentTorrentSnapshot(hash: normalized, patch: patch)
        if let overwritten = nextTorrents.updateValue(snapshot, forKey: normalized),
          overwritten.isStoppedStatus
        {
          nextPausedCount -= 1
        }
        if snapshot.isStoppedStatus {
          nextPausedCount += 1
        }
        observeShareLimits(snapshot)
        if let prev = previousTorrents[normalized],
          prev.tracker != snapshot.tracker || prev.state != snapshot.state
        {
          cachedTrackersByHash.removeValue(forKey: normalized)
        } else if let entry = cachedTrackersByHash[normalized],
          now.timeIntervalSince(entry.fetchedAt) >= Self.trackerCacheTTL
        {
          cachedTrackersByHash.removeValue(forKey: normalized)
        }
      }
    }

    let removedKeys = previousKeys.subtracting(nextTorrents.keys)
    for removed in removedKeys {
      pendingShareLimits.removeValue(forKey: removed)
      cachedTrackersByHash.removeValue(forKey: removed)
      cachedInferredPrivateByHash.removeValue(forKey: removed)
      evictFileIndices(for: removed)
      trackerErrorProbeLastAttempt.removeValue(forKey: removed)
      cachedPropertiesByHash.removeValue(forKey: removed)
    }

    syncChain = MainDataChain()
    replaceCachedTorrents(nextTorrents, pausedCount: nextPausedCount)
    if let serverStatePatch = response.serverState {
      cachedServerState.apply(serverStatePatch)
      hasServerState = true
    }
    lastRid = response.rid
    hasCompletedFullSync = true
    syncGeneration &+= 1

    let allSnapshots = Array(nextTorrents.values)
    let sessionStats = cachedServerState.toSessionStats(
      totalCount: cachedTorrentsByHash.count,
      pausedCount: cachedPausedTorrentCount
    )
    let missing = undeliveredRemovals.keys.filter { nextTorrents[$0] == nil }
    undeliveredRemovals.removeAll()
    let removedIDs = removedKeys.union(missing).compactMap { TorrentID(validating: $0) }
    return PendingMainDataSync(
      snapshotsToEmit: allSnapshots,
      sessionStats: sessionStats,
      removedIDs: removedIDs,
      now: now
    )
  }

  private func applyIncrementalMainDataSyncState(
    _ response: QBittorrentSyncMainDataResponse
  ) -> PendingMainDataSync {
    let now = Date()
    var updatedHashes: [String] = []
    if let patches = response.torrents {
      updatedHashes.reserveCapacity(patches.count)
      for (key, patch) in patches {
        let normalized = TorrentID.normalize(patch.hash ?? key)
        if var existing = cachedTorrentsByHash[normalized] {
          let trackerChanged = patch.tracker != nil && patch.tracker != existing.tracker
          let stateChanged = patch.state != nil && patch.state != existing.state
          if trackerChanged || stateChanged {
            cachedTrackersByHash.removeValue(forKey: normalized)
          } else if let entry = cachedTrackersByHash[normalized],
            now.timeIntervalSince(entry.fetchedAt) >= Self.trackerCacheTTL
          {
            cachedTrackersByHash.removeValue(forKey: normalized)
          }
          existing.apply(patch)
          upsertCachedTorrent(existing)
        } else {
          upsertCachedTorrent(
            QBittorrentTorrentSnapshot(
              hash: normalized,
              patch: patch
            )
          )
        }
        if patch.shareLimitAction != nil || patch.ratioLimit != nil
          || patch.seedingTimeLimit != nil || patch.inactiveSeedingTimeLimit != nil,
          let snapshot = cachedTorrentsByHash[normalized]
        {
          observeShareLimits(snapshot)
        }
        updatedHashes.append(normalized)
      }
    }

    var removedIDs: [TorrentID] = []
    if let removed = response.torrentsRemoved {
      removedIDs.reserveCapacity(removed.count)
      for rawHash in removed {
        let normalized = TorrentID.normalize(rawHash)
        pendingShareLimits.removeValue(forKey: normalized)
        removeCachedTorrent(forHash: normalized)
        cachedTrackersByHash.removeValue(forKey: normalized)
        cachedInferredPrivateByHash.removeValue(forKey: normalized)
        evictFileIndices(for: normalized)
        trackerErrorProbeLastAttempt.removeValue(forKey: normalized)
        cachedPropertiesByHash.removeValue(forKey: normalized)
        if let id = TorrentID(validating: normalized) {
          removedIDs.append(id)
        }
      }
    }

    if let serverStatePatch = response.serverState {
      cachedServerState.apply(serverStatePatch)
      hasServerState = true
    }
    lastRid = response.rid
    syncGeneration &+= 1

    let emittedSnapshots = updatedHashes.compactMap { cachedTorrentsByHash[$0] }
    let sessionStats = cachedServerState.toSessionStats(
      totalCount: cachedTorrentsByHash.count,
      pausedCount: cachedPausedTorrentCount
    )
    return PendingMainDataSync(
      snapshotsToEmit: emittedSnapshots,
      sessionStats: sessionStats,
      removedIDs: removedIDs,
      now: now
    )
  }

  private func buildMainDataResponse(from pending: PendingMainDataSync) -> TorrentDeltaResponse {
    let torrents = pending.snapshotsToEmit.map { snapshot in
      snapshot.toTorrent(
        cachedTrackers: cachedTrackersByHash[snapshot.hash]?.trackers,
        properties: cachedPropertiesByHash[snapshot.hash],
        inferredPrivate: cachedInferredPrivateByHash[snapshot.hash]
      )
    }
    return TorrentDeltaResponse(
      torrents: torrents,
      removedIDs: pending.removedIDs,
      hasUnresolvedIdentityChanges: false,
      sessionStats: pending.sessionStats
    )
  }

  private enum TrackerProbeOutcome: Sendable {
    case completed
    case cancelled
    case profileChanged
  }

  private func probeTrackersForSnapshots(
    _ snapshots: [QBittorrentTorrentSnapshot],
    now: Date,
    expectedEpoch: UInt64,
    expectedResetGen: UInt64
  ) async {
    var candidates: [String] = []
    candidates.reserveCapacity(min(snapshots.count, Self.maxTrackerProbesPerSync))
    var seen = Set<String>()

    for snapshot in snapshots {
      guard
        !Task.isCancelled,
        profileEpoch == expectedEpoch,
        cacheResetGeneration == expectedResetGen,
        candidates.count < Self.maxTrackerProbesPerSync
      else {
        break
      }
      guard !snapshot.hash.isEmpty,
        QBittorrentTorrentSnapshot.mapStatus(snapshot.state) != .stopped,
        snapshot.tracker.isEmpty,
        snapshot.trackersCount > 0,
        seen.insert(snapshot.hash).inserted
      else { continue }

      if let entry = cachedTrackersByHash[snapshot.hash],
        now.timeIntervalSince(entry.fetchedAt) < Self.trackerCacheTTL
      {
        continue
      }
      if let lastProbe = trackerErrorProbeLastAttempt[snapshot.hash],
        now.timeIntervalSince(lastProbe) < Self.trackerErrorProbeCooldown
      {
        continue
      }
      candidates.append(snapshot.hash)
    }

    guard !candidates.isEmpty,
      !Task.isCancelled,
      profileEpoch == expectedEpoch,
      cacheResetGeneration == expectedResetGen
    else {
      return
    }

    let probeOperationID = UUID()
    pendingFileIndexScans[probeOperationID] = Set(candidates)
    defer { pendingFileIndexScans.removeValue(forKey: probeOperationID) }

    let maxConcurrency = min(Self.maxConcurrentFileListRequests, candidates.count)
    await withTaskGroup(of: (hash: String, outcome: TrackerProbeOutcome).self) { group in
      var iterator = candidates.makeIterator()
      var aborted = false

      func enqueueNext() -> Bool {
        while let hash = iterator.next() {
          guard
            !aborted,
            !Task.isCancelled,
            profileEpoch == expectedEpoch,
            cacheResetGeneration == expectedResetGen
          else {
            aborted = true
            return false
          }
          guard pendingFileIndexScans[probeOperationID]?.contains(hash) == true else {
            continue
          }
          if let lastProbe = trackerErrorProbeLastAttempt[hash],
            now.timeIntervalSince(lastProbe) < Self.trackerErrorProbeCooldown
          {
            continue
          }
          trackerErrorProbeLastAttempt[hash] = now
          group.addTask {
            do {
              try Task.checkCancellation()
              _ = try await self.resolveTrackers(
                for: hash,
                forceRefresh: true,
                expectedEpoch: expectedEpoch,
                expectedResetGen: expectedResetGen,
                operationID: probeOperationID
              )
              return (hash: hash, outcome: .completed)
            } catch is CancellationError {
              return (hash: hash, outcome: .cancelled)
            } catch TransmissionRPCError.profileChanged {
              return (hash: hash, outcome: .profileChanged)
            } catch {
              // Best-effort probe ignores transient per-torrent errors.
              return (hash: hash, outcome: .completed)
            }
          }
          return true
        }
        return false
      }

      for _ in 0..<maxConcurrency {
        guard enqueueNext() else { break }
      }

      while let result = await group.next() {
        switch result.outcome {
        case .cancelled:
          if profileEpoch == expectedEpoch
            && cacheResetGeneration == expectedResetGen
            && trackerErrorProbeLastAttempt[result.hash] == now
          {
            trackerErrorProbeLastAttempt.removeValue(forKey: result.hash)
          }
          if !aborted {
            aborted = true
            group.cancelAll()
          }
        case .profileChanged:
          if !aborted {
            aborted = true
            group.cancelAll()
          }
        case .completed:
          break
        }

        if Task.isCancelled
          || profileEpoch != expectedEpoch
          || cacheResetGeneration != expectedResetGen
        {
          if !aborted {
            aborted = true
            group.cancelAll()
          }
        } else if !aborted {
          _ = enqueueNext()
        }
      }
    }
  }

  private enum InspectorWorkItem: Sendable {
    case trackers(String)
    case properties(String)
    case files(String)
    case peers(String)
    case pieceStates(String)

    var hash: String {
      switch self {
      case .trackers(let hash),
        .properties(let hash),
        .files(let hash),
        .peers(let hash),
        .pieceStates(let hash):
        return hash
      }
    }
  }

  private enum InspectorWorkResult: Sendable {
    case trackers(hash: String, trackers: [TrackerStat], inferredPrivate: Bool?)
    case properties(hash: String, properties: QBittorrentTorrentProperties)
    case files(
      hash: String,
      indices: [Int],
      files: [TorrentFile],
      fileStats: [TorrentFileStat]
    )
    case peers(hash: String, peers: [TorrentPeer])
    case pieceStates(hash: String, piecesBase64: String?)
  }

  private struct InspectorPartialResult: Sendable {
    let snapshot: QBittorrentTorrentSnapshot
    var trackers: [TrackerStat] = []
    var inferredPrivate: Bool?
    var properties: QBittorrentTorrentProperties?
    var files: [TorrentFile] = []
    var fileStats: [TorrentFileStat] = []
    var peers: [TorrentPeer] = []
    var piecesBase64: String?
  }

  private func executeInspectorWorkItem(
    _ item: InspectorWorkItem,
    includeFiles: Bool,
    includeFileStats: Bool,
    expectedEpoch: UInt64,
    expectedResetGen: UInt64,
    expectedSyncGen: UInt64,
    operationID: UUID
  ) async throws -> InspectorWorkResult {
    func checkSession() throws {
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
    }

    try checkSession()
    switch item {
    case .trackers(let hash):
      let result = try await resolveTrackers(
        for: hash,
        forceRefresh: true,
        expectedEpoch: expectedEpoch,
        expectedResetGen: expectedResetGen,
        expectedSyncGen: expectedSyncGen,
        operationID: operationID
      )
      try checkSession()
      return .trackers(
        hash: hash,
        trackers: result.trackers,
        inferredPrivate: result.inferredPrivate
      )

    case .properties(let hash):
      let propData = try await requestData(
        endpoint: "torrents/properties",
        method: "GET",
        queryItems: [URLQueryItem(name: "hash", value: hash)],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try checkSession()
      let decoded = try decodeJSON(QBittorrentTorrentProperties.self, from: propData)
      return .properties(hash: hash, properties: decoded)

    case .files(let hash):
      let filesData = try await requestData(
        endpoint: "torrents/files",
        method: "GET",
        queryItems: [URLQueryItem(name: "hash", value: hash)],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try checkSession()
      let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
      let sortedDTOs = Self.sortFileDTOs(dtos)
      var files: [TorrentFile] = []
      var fileStats: [TorrentFileStat] = []
      if includeFiles { files.reserveCapacity(sortedDTOs.count) }
      if includeFileStats { fileStats.reserveCapacity(sortedDTOs.count) }
      for dto in sortedDTOs {
        let (file, stat) = dto.toFileAndStat()
        if includeFiles { files.append(file) }
        if includeFileStats { fileStats.append(stat) }
      }
      return .files(
        hash: hash,
        indices: Self.extractFileIndices(from: sortedDTOs),
        files: files,
        fileStats: fileStats
      )

    case .peers(let hash):
      let peersData = try await requestData(
        endpoint: "sync/torrentPeers",
        method: "GET",
        queryItems: [
          URLQueryItem(name: "hash", value: hash),
          URLQueryItem(name: "rid", value: "0"),
        ],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try checkSession()
      let decoded = try decodeJSON(QBittorrentPeersResponse.self, from: peersData)
      let peers = decoded.peers?.values.map { $0.toTorrentPeer() } ?? []
      return .peers(hash: hash, peers: peers)

    case .pieceStates(let hash):
      let pieceData = try await requestData(
        endpoint: "torrents/pieceStates",
        method: "GET",
        queryItems: [URLQueryItem(name: "hash", value: hash)],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try checkSession()
      let states = try decodeJSON([Int].self, from: pieceData)
      return .pieceStates(
        hash: hash,
        piecesBase64: QBittorrentPieceStatesEncoder.encodeBase64Bitfield(from: states)
      )
    }
  }

  private func fetchInspectorTorrents(
    ids: [TorrentID],
    includeFiles: Bool,
    includeFileStats: Bool,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    guard !ids.isEmpty else {
      return TorrentDeltaResponse(torrents: [], removedIDs: [])
    }

    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cacheResetGeneration
    let expectedSyncGen = syncGeneration

    let operationID = UUID()
    pendingFileIndexScans[operationID] = Set(ids.map(\.rawValue))
    defer { pendingFileIndexScans.removeValue(forKey: operationID) }

    func requireSameSession() throws {
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
    }

    func canWriteCache(for hash: String) -> Bool {
      profileEpoch == expectedEpoch
        && cacheResetGeneration == expectedResetGen
        && syncGeneration == expectedSyncGen
        && pendingFileIndexScans[operationID]?.contains(hash) == true
    }

    var localSnapshotsByHash: [String: QBittorrentTorrentSnapshot] = [:]
    let missingHashes = ids.map(\.rawValue).filter { cachedTorrentsByHash[$0] == nil }
    if !missingHashes.isEmpty {
      let patches = try await fetchTorrentInfoPatches(
        hashes: missingHashes,
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try requireSameSession()
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
        if !hash.isEmpty {
          let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
          localSnapshotsByHash[hash] = snapshot
          if canWriteCache(for: hash) {
            upsertCachedTorrent(snapshot)
          }
        }
      }
    }

    try requireSameSession()

    var partialResultsByHash: [String: InspectorPartialResult] = [:]
    var workItems: [InspectorWorkItem] = []
    var seenHashes = Set<String>()
    let shouldFetchFiles = includeFiles || includeFileStats

    for id in ids {
      let hash = id.rawValue
      guard seenHashes.insert(hash).inserted,
        pendingFileIndexScans[operationID]?.contains(hash) == true,
        let snapshot = cachedTorrentsByHash[hash] ?? localSnapshotsByHash[hash]
      else { continue }

      let cachedProperties = cachedPropertiesByHash[hash]
      partialResultsByHash[hash] = InspectorPartialResult(
        snapshot: snapshot,
        properties: cachedProperties
      )
      workItems.append(.trackers(hash))
      let needsProperties =
        cachedProperties == nil || (includePieces && (cachedProperties?.piecesNum ?? 0) <= 0)
      if needsProperties {
        workItems.append(.properties(hash))
      }
      if shouldFetchFiles {
        workItems.append(.files(hash))
      }
      if includePeers {
        workItems.append(.peers(hash))
      }
      if includePieces {
        workItems.append(.pieceStates(hash))
      }
    }

    if !workItems.isEmpty {
      do {
        try await withThrowingTaskGroup(of: InspectorWorkResult.self) { group in
          var iterator = workItems.makeIterator()

          func enqueueNext() throws -> Bool {
            while let item = iterator.next() {
              try requireSameSession()
              guard pendingFileIndexScans[operationID]?.contains(item.hash) == true else {
                continue
              }
              group.addTask {
                try await self.executeInspectorWorkItem(
                  item,
                  includeFiles: includeFiles,
                  includeFileStats: includeFileStats,
                  expectedEpoch: expectedEpoch,
                  expectedResetGen: expectedResetGen,
                  expectedSyncGen: expectedSyncGen,
                  operationID: operationID
                )
              }
              return true
            }
            return false
          }

          let initialBatch = min(Self.maxConcurrentFileListRequests, workItems.count)
          for _ in 0..<initialBatch {
            guard try enqueueNext() else { break }
          }

          while let outcome = try await group.next() {
            do {
              try requireSameSession()
            } catch {
              group.cancelAll()
              throw error
            }

            switch outcome {
            case .trackers(let hash, let trackers, let inferredPrivate):
              if pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.trackers = trackers
                partialResultsByHash[hash]?.inferredPrivate = inferredPrivate
              }
            case .properties(let hash, let decoded):
              if canWriteCache(for: hash) {
                cachedPropertiesByHash[hash] = decoded
              }
              if pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.properties = decoded
              }
            case .files(let hash, let indices, let files, let fileStats):
              if canWriteCache(for: hash) {
                cachedFileIndicesByHash[hash] = indices
              }
              if pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.files = files
                partialResultsByHash[hash]?.fileStats = fileStats
              }
            case .peers(let hash, let peers):
              if pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.peers = peers
              }
            case .pieceStates(let hash, let piecesBase64):
              if pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.piecesBase64 = piecesBase64
              }
            }

            do {
              _ = try enqueueNext()
            } catch {
              group.cancelAll()
              throw error
            }
          }
        }
      } catch is CancellationError {
        if Task.isCancelled {
          throw CancellationError()
        }
        if profileEpoch != expectedEpoch || cacheResetGeneration != expectedResetGen {
          throw TransmissionRPCError.profileChanged
        }
        throw CancellationError()
      } catch {
        if profileEpoch != expectedEpoch || cacheResetGeneration != expectedResetGen {
          throw TransmissionRPCError.profileChanged
        }
        throw error
      }
    }

    try requireSameSession()
    var torrents: [Torrent] = []
    torrents.reserveCapacity(ids.count)
    for id in ids {
      let hash = id.rawValue
      guard pendingFileIndexScans[operationID]?.contains(hash) == true,
        let partial = partialResultsByHash[hash]
      else { continue }
      let latestSnapshot: QBittorrentTorrentSnapshot
      if hasCompletedFullSync && syncGeneration != expectedSyncGen {
        guard let syncedSnapshot = cachedTorrentsByHash[hash] else { continue }
        latestSnapshot = syncedSnapshot
      } else {
        latestSnapshot = cachedTorrentsByHash[hash] ?? partial.snapshot
      }
      torrents.append(
        latestSnapshot.toTorrent(
          cachedTrackers: partial.trackers,
          properties: partial.properties,
          inferredPrivate: partial.inferredPrivate,
          files: partial.files,
          fileStats: partial.fileStats,
          peers: partial.peers,
          pieces: partial.piecesBase64
        )
      )
    }

    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  private func resolveTrackers(
    for hash: String,
    forceRefresh: Bool = false,
    expectedEpoch: UInt64? = nil,
    expectedResetGen: UInt64? = nil,
    expectedSyncGen: UInt64? = nil,
    operationID: UUID? = nil
  ) async throws -> (trackers: [TrackerStat], inferredPrivate: Bool?) {
    let now = Date()
    if !forceRefresh,
      let cached = cachedTrackersByHash[hash],
      now.timeIntervalSince(cached.fetchedAt) < Self.trackerCacheTTL
    {
      return (cached.trackers, cachedInferredPrivateByHash[hash])
    }
    let targetEpoch = expectedEpoch ?? profileEpoch
    let targetResetGen = expectedResetGen ?? cacheResetGeneration
    guard profileEpoch == targetEpoch && cacheResetGeneration == targetResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let data = try await requestData(
      endpoint: "torrents/trackers",
      method: "GET",
      queryItems: [URLQueryItem(name: "hash", value: hash)],
      expectedEpoch: targetEpoch,
      expectedCacheResetGeneration: targetResetGen
    )
    try Task.checkCancellation()
    guard profileEpoch == targetEpoch && cacheResetGeneration == targetResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let dtos = try decodeJSON([QBittorrentTrackerDTO].self, from: data)
    var inferredPrivate: Bool?
    for dto in dtos {
      if let inferred = dto.inferredPrivateFromPseudoTracker {
        if inferred {
          inferredPrivate = true
          break
        } else if inferredPrivate == nil {
          inferredPrivate = false
        }
      }
    }
    let realTrackers =
      dtos
      .filter { !$0.isSyntheticPseudoTracker }
      .enumerated()
      .map { idx, dto in dto.toTrackerStat(index: idx) }
    let isOperationActive: Bool
    if let operationID {
      isOperationActive = pendingFileIndexScans[operationID]?.contains(hash) == true
    } else {
      isOperationActive = true
    }
    if (expectedSyncGen == nil || syncGeneration == expectedSyncGen) && isOperationActive {
      if let inferredPrivate {
        cachedInferredPrivateByHash[hash] = inferredPrivate
      } else {
        cachedInferredPrivateByHash.removeValue(forKey: hash)
      }
      cachedTrackersByHash[hash] = CachedTrackersEntry(trackers: realTrackers, fetchedAt: now)
    }
    return (realTrackers, inferredPrivate)
  }

  private func resolveTrackerURL(
    id: Int,
    expectedURL: String?,
    in trackers: [TrackerStat]
  ) -> String? {
    if let expectedURL {
      guard !expectedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      let expectedBytes = TrackerURLValidator.identityBytes(expectedURL)
      return trackers.first(where: {
        TrackerURLValidator.identityBytes($0.announce) == expectedBytes
      })?.announce
    }
    if let bySyntheticID = trackers.first(where: {
      QBittorrentTrackerID.syntheticID(for: $0.announce) == id
    }) {
      return bySyntheticID.announce
    }
    return trackers.first(where: { $0.id == id })?.announce
  }

  private func pauseFieldsForAddTorrent(paused: Bool) -> [(String, String)] {
    let value = paused ? "true" : "false"
    if let version = cachedWebAPIVersion {
      return [(version.usesV5PauseResumeEndpoints ? "stopped" : "paused", value)]
    }
    return [("stopped", value), ("paused", value)]
  }

  private func editTrackerFields(
    hash: String,
    origURL: String,
    newURL: String
  ) -> [(String, String)] {
    if let version = cachedWebAPIVersion {
      let existingKey = version.usesEditTrackerURLParam ? "url" : "origUrl"
      return [
        ("hash", hash),
        (existingKey, origURL),
        ("newUrl", newURL),
      ]
    }
    return [
      ("hash", hash),
      ("url", origURL),
      ("origUrl", origURL),
      ("newUrl", newURL),
    ]
  }

  private struct ShareLimitKey: Hashable {
    let ratioLimit: Double
    let seedingTimeLimit: Int
    let inactiveSeedingTimeLimit: Int
    let shareLimitAction: String?

    static func from(_ snapshot: QBittorrentTorrentSnapshot) -> Self {
      Self(
        ratioLimit: snapshot.ratioLimit,
        seedingTimeLimit: snapshot.seedingTimeLimit,
        inactiveSeedingTimeLimit: snapshot.inactiveSeedingTimeLimit,
        shareLimitAction: snapshot.shareLimitAction
      )
    }
  }

  private struct PendingShareLimitUpdate {
    let id: UUID
    var observed: ShareLimitKey?
  }

  // Fleet, inspector and list reads can see changes without advancing the sync cache.
  private func decodeTorrentInfo(from data: Data) throws -> [QBittorrentTorrentPatch] {
    let patches = try decodeJSON([QBittorrentTorrentPatch].self, from: data)
    for patch in patches { observeShareLimits(patch) }
    return patches
  }

  private func observeShareLimits(_ patch: QBittorrentTorrentPatch, fallbackHash: String? = nil) {
    if patch.shareLimitAction != nil { hasReportedShareLimitAction = true }
    guard !pendingShareLimits.isEmpty else { return }
    let hash = TorrentID.normalize(patch.hash ?? fallbackHash ?? patch.infohashV1 ?? "")
    guard pendingShareLimits[hash] != nil else { return }
    if var snapshot = cachedTorrentsByHash[hash] {
      snapshot.apply(patch)
      observeShareLimits(snapshot)
    } else {
      observeShareLimits(QBittorrentTorrentSnapshot(hash: hash, patch: patch))
    }
  }

  private func observeShareLimits(_ snapshot: QBittorrentTorrentSnapshot) {
    if snapshot.shareLimitAction != nil { hasReportedShareLimitAction = true }
    guard let pending = pendingShareLimits[snapshot.hash] else { return }
    let limits = ShareLimitKey.from(snapshot)
    if let previous = pending.observed, previous != limits {
      pendingShareLimits.removeValue(forKey: snapshot.hash)
    } else {
      pendingShareLimits[snapshot.hash]?.observed = limits
    }
  }

  private func validateShareLimits(
    _ ids: [TorrentID],
    operation: UUID,
    refreshed: [String: ShareLimitKey]? = nil,
    reset: UInt64
  ) throws {
    guard reset == cacheResetGeneration else { throw TransmissionRPCError.profileChanged }
    for id in ids {
      guard let pending = pendingShareLimits[id.rawValue], pending.id == operation,
        refreshed == nil || pending.observed == nil || pending.observed == refreshed?[id.rawValue],
        refreshed == nil || !hasReportedShareLimitAction
          || refreshed?[id.rawValue]?.shareLimitAction != nil
      else {
        throw TransmissionRPCError.rpcError(
          result: L10n.string("Share limits changed during the update. Please try again.")
        )
      }
    }
  }

  private func shareLimitSnapshots(
    ids: [TorrentID], requiresAction: Bool
  ) async throws -> [String: QBittorrentTorrentSnapshot] {
    let reset = cacheResetGeneration
    var seen = Set<TorrentID>()
    let uniqueIDs = ids.filter { seen.insert($0).inserted }
    var snapshots: [String: QBittorrentTorrentSnapshot] = [:]
    var uncached: [String] = []
    var cached: [String] = []
    for id in uniqueIDs {
      if let snapshot = cachedTorrentsByHash[id.rawValue] {
        snapshots[id.rawValue] = snapshot
        cached.append(id.rawValue)
      } else {
        uncached.append(id.rawValue)
      }
    }

    // Even a full sync can lag behind torrents/info after another client changes an
    // action. Refresh actions before writing limits, including potentially destructive ones.
    for (index, hashes) in [uncached, cached].enumerated() {
      if index == 1 && !requiresAction && !hasReportedShareLimitAction && cachedWebAPIVersion != nil
      {
        break
      }
      // Bound the GET URL even when selecting the entire torrent list.
      for hash in hashes { snapshots[hash]?.shareLimitAction = nil }
      let requested = Set(hashes)
      let patches = try await fetchTorrentInfoPatches(
        hashes: hashes,
        expectedCacheResetGeneration: reset,
        observeShareLimits: false
      )
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? "")
        guard requested.contains(hash) else { continue }
        if snapshots[hash] != nil {
          snapshots[hash]?.apply(patch)
        } else {
          snapshots[hash] = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
        }
        if patch.shareLimitAction != nil { hasReportedShareLimitAction = true }
      }
    }

    if requiresAction || hasReportedShareLimitAction,
      uniqueIDs.contains(where: { snapshots[$0.rawValue]?.shareLimitAction == nil })
    {
      throw TransmissionRPCError.rpcError(
        result: L10n.string(
          "Unable to update share limits because qBittorrent did not report an existing "
            + "share limit action for one or more torrents."
        )
      )
    }
    return snapshots
  }

  /// Fetches `torrents/info` patches for `hashes` in bounded GET URL chunks of 100 unique hashes.
  private func fetchTorrentInfoPatches(
    hashes: [String],
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil,
    observeShareLimits: Bool = true
  ) async throws -> [QBittorrentTorrentPatch] {
    var seen = Set<String>()
    let uniqueHashes = hashes.filter { seen.insert($0).inserted }
    guard !uniqueHashes.isEmpty else { return [] }

    var allPatches: [QBittorrentTorrentPatch] = []
    for start in stride(from: 0, to: uniqueHashes.count, by: Self.torrentInfoHashChunkSize) {
      let end = min(start + Self.torrentInfoHashChunkSize, uniqueHashes.count)
      let batch = uniqueHashes[start..<end]
      let data = try await requestData(
        endpoint: "torrents/info",
        method: "GET",
        queryItems: [URLQueryItem(name: "hashes", value: batch.joined(separator: "|"))],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )
      try Task.checkCancellation()
      if let expectedEpoch, profileEpoch != expectedEpoch {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
        throw TransmissionRPCError.profileChanged
      }
      let patches =
        observeShareLimits
        ? try decodeTorrentInfo(from: data)
        : try decodeJSON([QBittorrentTorrentPatch].self, from: data)
      allPatches.append(contentsOf: patches)
    }
    return allPatches
  }

  private func setFilesWantedForAddedTorrent(
    canonicalID: TorrentID,
    hash: String,
    fileIndices: [Int],
    wanted: Bool,
    expectedEpoch: UInt64
  ) async throws -> TorrentID {
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    do {
      try await setFilesWantedWithRetry(
        torrentID: canonicalID,
        fileIndices: fileIndices,
        wanted: wanted,
        expectedEpoch: expectedEpoch
      )
      return canonicalID
    } catch TransmissionRPCError.httpError(statusCode: 404, message: _) where hash.count == 64 {
      guard profileEpoch == expectedEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      let truncated = String(hash.prefix(40))
      if let truncatedID = TorrentID(validating: truncated) {
        try await setFilesWantedWithRetry(
          torrentID: truncatedID,
          fileIndices: fileIndices,
          wanted: wanted,
          expectedEpoch: expectedEpoch
        )
        return truncatedID
      }
      throw TransmissionRPCError.httpError(statusCode: 404, message: nil)
    }
  }

  private static func validateNonNegativeFileIndices(_ indices: [Int]) throws -> [Int] {
    for index in indices where index < 0 {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be negative."))
    }
    return Array(Set(indices)).sorted()
  }

  private static func sortFileDTOs(_ dtos: [QBittorrentFileDTO]) -> [QBittorrentFileDTO] {
    dtos.enumerated()
      .sorted { lhs, rhs in
        let lIdx = lhs.element.index ?? lhs.offset
        let rIdx = rhs.element.index ?? rhs.offset
        if lIdx != rIdx { return lIdx < rIdx }
        return lhs.offset < rhs.offset
      }
      .map(\.element)
  }

  private static func extractFileIndices(from sortedDTOs: [QBittorrentFileDTO]) -> [Int] {
    sortedDTOs.enumerated().map { idx, dto in dto.index ?? idx }
  }

  private func mapFileIndices(_ positions: [Int], for hash: String) -> [Int] {
    guard let cached = cachedFileIndicesByHash[hash] else { return positions }
    return positions.map { pos in
      pos < cached.count ? cached[pos] : pos
    }
  }

  private func performStartOrStop(
    ids: [TorrentID]?,
    isStart: Bool,
    expectedEpoch: UInt64? = nil
  ) async throws {
    if let ids, ids.isEmpty { return }
    let targetEpoch = expectedEpoch ?? profileEpoch
    guard profileEpoch == targetEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let hashes = ids.map(joinHashes) ?? "all"
    try await refreshVersionsIfNeeded(expectedEpoch: targetEpoch)
    guard profileEpoch == targetEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let useV5 = cachedWebAPIVersion?.usesV5PauseResumeEndpoints ?? true
    let primary =
      isStart
      ? (useV5 ? "torrents/start" : "torrents/resume")
      : (useV5 ? "torrents/stop" : "torrents/pause")
    let fallback =
      isStart
      ? (useV5 ? "torrents/resume" : "torrents/start")
      : (useV5 ? "torrents/pause" : "torrents/stop")

    do {
      _ = try await postForm(
        endpoint: primary,
        fields: [("hashes", hashes)],
        expectedEpoch: targetEpoch
      )
    } catch TransmissionRPCError.httpError(statusCode: 404, message: _) {
      guard profileEpoch == targetEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      _ = try await postForm(
        endpoint: fallback,
        fields: [("hashes", hashes)],
        expectedEpoch: targetEpoch
      )
      guard profileEpoch == targetEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if useV5 {
        cachedWebAPIVersion = QBittorrentWebAPIVersion(major: 2, minor: 9, patch: 0)
      } else {
        cachedWebAPIVersion = QBittorrentWebAPIVersion(major: 2, minor: 11, patch: 0)
      }
    }
  }

  private func refreshVersionsIfNeeded(
    timeout: TimeInterval = 10,
    expectedEpoch: UInt64? = nil
  ) async throws {
    // Version discovery is best-effort, but a caller must never continue on another daemon.
    try validateBoundProfile()
    let targetEpoch = expectedEpoch ?? profileEpoch
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
    if cachedWebAPIVersion == nil {
      do {
        let data = try await requestData(
          endpoint: "app/webapiVersion",
          method: "GET",
          timeout: timeout,
          expectedEpoch: targetEpoch
        )
        guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
        if let raw = String(data: data, encoding: .utf8) {
          cachedWebAPIVersion = QBittorrentWebAPIVersion(parsing: raw)
        }
      } catch TransmissionRPCError.profileChanged {
        throw TransmissionRPCError.profileChanged
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Ignore non-identity version discovery failures.
      }
    }
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
    if cachedAppVersion == nil {
      do {
        let data = try await requestData(
          endpoint: "app/version",
          method: "GET",
          timeout: timeout,
          expectedEpoch: targetEpoch
        )
        guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
        if let raw = String(data: data, encoding: .utf8) {
          let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            cachedAppVersion = trimmed
          }
        }
      } catch TransmissionRPCError.profileChanged {
        throw TransmissionRPCError.profileChanged
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Ignore non-identity version discovery failures.
      }
    }
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
  }

  private func setFilesWantedWithRetry(
    torrentID: TorrentID,
    fileIndices: [Int],
    wanted: Bool,
    expectedEpoch: UInt64
  ) async throws {
    var attempt = 0
    while true {
      guard profileEpoch == expectedEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      do {
        try await performSetFilesWanted(
          torrentID: torrentID,
          fileIndices: fileIndices,
          wanted: wanted,
          expectedEpoch: expectedEpoch
        )
        return
      } catch TransmissionRPCError.httpError(statusCode: 404, message: _) where attempt < 2 {
        attempt += 1
        guard profileEpoch == expectedEpoch else {
          throw TransmissionRPCError.profileChanged
        }
        try await retrySleep(100_000_000)
        guard profileEpoch == expectedEpoch else {
          throw TransmissionRPCError.profileChanged
        }
      }
    }
  }

  private func joinHashes(_ ids: [TorrentID]) -> String {
    ids.map(\.rawValue).joined(separator: "|")
  }

  // MARK: - HTTP Transport, Auth & 403 Re-Auth

  private func validateBoundProfile() throws {
    try BackendProfileBinding.current?.validate(
      for: self,
      currentProfileID: profile.id,
      currentEpoch: profileEpoch
    )
  }

  private func captureProfileSnapshot(expectedEpoch: UInt64? = nil) throws -> ProfileSnapshot {
    try validateBoundProfile()
    if let expectedEpoch, profileEpoch != expectedEpoch {
      throw TransmissionRPCError.profileChanged
    }
    guard let baseURL = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }
    var origin: String?
    if let scheme = baseURL.scheme, let host = baseURL.host {
      let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
      if let port = baseURL.port {
        origin = "\(scheme)://\(formattedHost):\(port)"
      } else {
        origin = "\(scheme)://\(formattedHost)"
      }
    }
    return ProfileSnapshot(
      profile: profile,
      epoch: profileEpoch,
      baseURL: baseURL,
      originHeader: origin
    )
  }

  private func endpointURL(
    baseURL: URL,
    endpoint: String,
    queryItems: [URLQueryItem] = []
  ) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw TransmissionRPCError.invalidURL(baseURL.absoluteString)
    }
    var basePath = components.path
    while basePath.hasSuffix("/") {
      basePath.removeLast()
    }
    let cleanEndpoint = endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint
    components.path = "\(basePath)/\(cleanEndpoint)"
    if !queryItems.isEmpty {
      var merged = components.queryItems ?? []
      merged.append(contentsOf: queryItems)
      components.queryItems = merged
    }
    guard let url = components.url else {
      throw TransmissionRPCError.invalidURL(baseURL.absoluteString)
    }
    return url
  }

  private func hasCredentials(for snapshot: ProfileSnapshot) -> Bool {
    !snapshot.profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !snapshot.profile.password.isEmpty
  }

  private func ensureAuthenticated(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
      throw TransmissionRPCError.profileChanged
    }
    guard hasCredentials(for: snapshot) else { return }
    if authenticatedEpoch == snapshot.epoch {
      return
    }
    try await performSingleFlightLogin(
      for: snapshot,
      timeout: timeout,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
  }

  private func performSingleFlightLogin(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws {
    while true {
      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
        throw TransmissionRPCError.profileChanged
      }
      if authenticatedEpoch == snapshot.epoch {
        return
      }
      if let existing = activeLoginHandshake, existing.epoch == snapshot.epoch {
        do {
          try await existing.wait()
          continue
        } catch is CancellationError where !Task.isCancelled {
          continue
        }
      }

      let handshake = LoginHandshake(epoch: snapshot.epoch)
      activeLoginHandshake = handshake

      do {
        try await executeLogin(for: snapshot, timeout: timeout)
        if activeLoginHandshake === handshake {
          activeLoginHandshake = nil
        }
        handshake.finish(with: .success(()))
        return
      } catch {
        if activeLoginHandshake === handshake {
          activeLoginHandshake = nil
        }
        handshake.finish(with: .failure(error))
        throw error
      }
    }
  }

  private static func sanitizedTimeout(_ timeout: TimeInterval) -> TimeInterval {
    (timeout.isFinite && timeout > 0) ? timeout : 10
  }

  private func executeLogin(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval
  ) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let expectedResetGeneration = cacheResetGeneration
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: "auth/login")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.timeoutInterval = Self.sanitizedTimeout(timeout)
    request.setValue(
      "application/x-www-form-urlencoded; charset=utf-8",
      forHTTPHeaderField: "Content-Type"
    )
    if let origin = snapshot.originHeader {
      request.setValue(origin, forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    request.httpBody = formEncode([
      ("username", snapshot.profile.username),
      ("password", snapshot.profile.password),
    ])

    let (data, response) = try await executeTransport(request)
    guard snapshot.epoch == profileEpoch,
      cacheResetGeneration == expectedResetGeneration
    else {
      throw TransmissionRPCError.profileChanged
    }
    guard let http = response as? HTTPURLResponse else {
      throw TransmissionRPCError.networkError(L10n.string("Invalid HTTP response from daemon."))
    }
    if http.statusCode == 403 {
      throw TransmissionRPCError.forbidden
    }
    if http.statusCode == 401 {
      throw TransmissionRPCError.unauthorized
    }
    guard (200...299).contains(http.statusCode) else {
      let snippet = String(data: data.prefix(200), encoding: .utf8)
      throw TransmissionRPCError.httpError(statusCode: http.statusCode, message: snippet)
    }

    let body =
      String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.unauthorized
    }

    if let extractedCookie = Self.extractSessionCookie(from: http, for: snapshot.baseURL) {
      sessionCookie = extractedCookie
      authenticatedEpoch = snapshot.epoch
      authGeneration &+= 1
    } else if body == "Ok." || (http.statusCode == 204 && body.isEmpty) {
      sessionCookie = nil
      authenticatedEpoch = snapshot.epoch
      authGeneration &+= 1
    } else {
      throw TransmissionRPCError.unauthorized
    }
  }

  private typealias SubmissionCheck = @Sendable () async throws -> Bool

  private func postForm(
    endpoint: String,
    fields: [(String, String)],
    timeout: TimeInterval = 10,
    canSubmit: SubmissionCheck? = nil,
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> Data {
    try await requestData(
      endpoint: endpoint,
      method: "POST",
      contentType: "application/x-www-form-urlencoded; charset=utf-8",
      body: formEncode(fields),
      timeout: timeout,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
  }

  private func postMultipartTorrent(
    torrentData: Data,
    fields: [(String, String)],
    canSubmit: SubmissionCheck?,
    expectedEpoch: UInt64? = nil
  ) async throws -> Data {
    let boundary = "PurePT-\(UUID().uuidString)"
    var body = Data()
    for (name, value) in fields {
      body.append(Data("--\(boundary)\r\n".utf8))
      body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
      body.append(Data("\(value)\r\n".utf8))
    }
    body.append(Data("--\(boundary)\r\n".utf8))
    body.append(
      Data(
        "Content-Disposition: form-data; name=\"torrents\"; filename=\"torrent.torrent\"\r\n".utf8
      )
    )
    body.append(Data("Content-Type: application/x-bittorrent\r\n\r\n".utf8))
    body.append(torrentData)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))

    return try await requestData(
      endpoint: "torrents/add",
      method: "POST",
      contentType: "multipart/form-data; boundary=\(boundary)",
      body: body,
      timeout: 30,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch
    )
  }

  private func requestData(
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem] = [],
    contentType: String? = nil,
    body: Data? = nil,
    timeout: TimeInterval = 10,
    canSubmit: SubmissionCheck? = nil,
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> Data {
    if let beforeRequestSnapshot {
      await beforeRequestSnapshot(endpoint)
    }
    let snapshot = try captureProfileSnapshot(expectedEpoch: expectedEpoch)
    if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
      throw TransmissionRPCError.profileChanged
    }
    try await ensureAuthenticated(
      for: snapshot,
      timeout: timeout,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
    if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
      throw TransmissionRPCError.profileChanged
    }

    let sentCookie = (authenticatedEpoch == snapshot.epoch) ? sessionCookie : nil
    let sentAuthGeneration = authGeneration
    do {
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sessionCookie: sentCookie,
        expectedAuthGeneration: sentAuthGeneration,
        canSubmit: canSubmit,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )
    } catch TransmissionRPCError.forbidden {
      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
        throw TransmissionRPCError.profileChanged
      }
      guard hasCredentials(for: snapshot) else {
        throw TransmissionRPCError.forbidden
      }

      if let existing = activeLoginHandshake, existing.epoch == snapshot.epoch {
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      } else if authGeneration == sentAuthGeneration {
        sessionCookie = nil
        authenticatedEpoch = nil
        sessionRotationCount += 1
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      } else if authenticatedEpoch != snapshot.epoch {
        sessionCookie = nil
        authenticatedEpoch = nil
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      }

      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
        throw TransmissionRPCError.profileChanged
      }
      let rotatedCookie = (authenticatedEpoch == snapshot.epoch) ? sessionCookie : nil
      let rotatedAuthGeneration = authGeneration
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sessionCookie: rotatedCookie,
        expectedAuthGeneration: rotatedAuthGeneration,
        canSubmit: canSubmit,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )
    }
  }

  private func sendOnce(
    snapshot: ProfileSnapshot,
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem],
    contentType: String?,
    body: Data?,
    timeout: TimeInterval,
    sessionCookie: SessionCookie?,
    expectedAuthGeneration: UInt64,
    canSubmit: SubmissionCheck?,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> Data {
    if let canSubmit, !(try await canSubmit()) { throw CancellationError() }
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
      throw TransmissionRPCError.profileChanged
    }
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: endpoint, queryItems: queryItems)
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.timeoutInterval = Self.sanitizedTimeout(timeout)
    if let contentType {
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    if let origin = snapshot.originHeader {
      request.setValue(origin, forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    if let sessionCookie {
      request.setValue(sessionCookie.headerValue, forHTTPHeaderField: "Cookie")
    }
    request.httpBody = body

    let (data, response) = try await executeTransport(request)
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration, cacheResetGeneration != expectedCacheResetGeneration {
      throw TransmissionRPCError.profileChanged
    }
    guard let http = response as? HTTPURLResponse else {
      throw TransmissionRPCError.networkError(L10n.string("Invalid HTTP response from daemon."))
    }
    if http.statusCode == 401 {
      throw TransmissionRPCError.unauthorized
    }
    if http.statusCode == 403 {
      throw TransmissionRPCError.forbidden
    }
    guard (200...299).contains(http.statusCode) else {
      let snippet = String(data: data.prefix(200), encoding: .utf8)
      throw TransmissionRPCError.httpError(statusCode: http.statusCode, message: snippet)
    }
    // Only login can select a different cookie name. A proxy may set its own SID.
    if let sessionCookie,
      authenticatedEpoch == snapshot.epoch,
      authGeneration == expectedAuthGeneration,
      let refreshedCookie = Self.extractSessionCookie(
        from: http, for: snapshot.baseURL, matching: sessionCookie.name
      ),
      refreshedCookie != sessionCookie
    {
      self.sessionCookie = refreshedCookie
      self.authGeneration &+= 1
    }
    return data
  }

  private func executeTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
    do {
      return try await transport.data(for: request)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as TransmissionRPCError {
      throw error
    } catch let error as URLError {
      if Task.isCancelled {
        throw CancellationError()
      }
      throw TransmissionRPCError.networkError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    } catch {
      if Task.isCancelled {
        throw CancellationError()
      }
      throw TransmissionRPCError.networkError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  private func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
      return try decoder.decode(T.self, from: data)
    } catch {
      throw TransmissionRPCError.decodingError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  private func formEncode(_ fields: [(String, String)]) -> Data {
    let encoded = fields.map { key, value in
      let k = DiagnosticsBuilder.percentEncodeRFC3986(key)
      let v = DiagnosticsBuilder.percentEncodeRFC3986(value)
      return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(encoded.utf8)
  }

  /// Extracts a recognized session cookie (`QBT_SID_<port>` or legacy `SID`) from `Set-Cookie`.
  ///
  /// Preserves the exact cookie name casing returned by the daemon, ignores empty, expired, and
  /// unrelated cookies, and prefers port-qualified `QBT_SID_<port>` over legacy `SID`.
  public static func extractSessionCookie(from response: HTTPURLResponse) -> SessionCookie? {
    extractSessionCookie(from: response, for: nil)
  }

  private static func extractSessionCookie(
    from response: HTTPURLResponse,
    for apiBaseURL: URL?,
    matching name: String? = nil
  ) -> SessionCookie? {
    guard let url = response.url else { return nil }
    // The actor replays a single cookie across all endpoints. Match the API directory
    // on a path boundary before considering same-name replacements or clears.
    var scope = (apiBaseURL ?? url).path(percentEncoded: true)
    if apiBaseURL != nil {
      while scope.hasSuffix("/") { scope.removeLast() }
      scope += "/"
    }
    var stringHeaders: [String: String] = [:]
    for (rawKey, rawValue) in response.allHeaderFields {
      if let key = rawKey as? String, let value = rawValue as? String {
        stringHeaders[key] = value
      }
    }
    let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
    let now = Date()
    var seenNames = Set<String>()
    var portQualified: [SessionCookie] = []
    var legacy: [SessionCookie] = []

    // The last directive wins for each exact name, including empty or expired clears.
    for cookie in cookies.reversed() {
      if let name, cookie.name != name { continue }
      let directory = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
      guard scope == cookie.path || scope.hasPrefix(directory) else { continue }
      guard seenNames.insert(cookie.name).inserted, !cookie.value.isEmpty else { continue }
      if let expiry = cookie.expiresDate, expiry <= now { continue }

      if isPortQualifiedSessionCookieName(cookie.name) {
        portQualified.append(SessionCookie(name: cookie.name, value: cookie.value))
      } else if cookie.name.lowercased() == "sid" {
        legacy.append(SessionCookie(name: cookie.name, value: cookie.value))
      }
    }
    // Prefer the daemon's canonical spelling when a proxy sets a case variant.
    return portQualified.first { $0.name.hasPrefix("QBT_SID_") } ?? portQualified.first
      ?? legacy.first { $0.name == "SID" } ?? legacy.first
  }

  /// Extracts the session cookie value (`QBT_SID_<port>` or legacy `SID`) from `Set-Cookie`.
  public static func extractSIDCookie(from response: HTTPURLResponse) -> String? {
    extractSessionCookie(from: response)?.value
  }

  private static func isPortQualifiedSessionCookieName(_ name: String) -> Bool {
    let prefix = "qbt_sid_"
    let lower = name.lowercased()
    guard lower.hasPrefix(prefix) else { return false }
    let portSuffix = lower.dropFirst(prefix.count)
    guard !portSuffix.isEmpty, portSuffix.first != "0" else { return false }
    guard portSuffix.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
    guard let port = Int(portSuffix), (1...65535).contains(port) else { return false }
    return true
  }
}
