import Foundation

/// Thread-safe qBittorrent WebUI API v2 client with isolated per-actor `SID` cookie auth.
public actor QBittorrentBackend: TorrentBackend {
  /// Daemon engine kind implemented by this backend.
  public nonisolated var engineKind: EngineKind { .qbittorrent }

  /// Dedicated ephemeral `URLSession` with shared cookie storage disabled.
  public static let defaultSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 120
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  private var profile: ServerProfile
  private var profileEpoch: UInt64 = 0
  private var sidCookie: String?
  private var authenticatedEpoch: UInt64?
  private var sessionRotationCount = 0
  private var activeLoginHandshake: LoginHandshake?
  private var cachedWebAPIVersion: QBittorrentWebAPIVersion?
  private var cachedAppVersion: String?
  private var lastRid = 0
  private var cachedTorrentsByHash: [String: QBittorrentTorrentSnapshot] = [:]
  private var cachedServerState = QBittorrentServerState()
  private var hasServerState = false
  private var cachedTrackersByHash: [String: [TrackerStat]] = [:]
  private var cachedPropertiesByHash: [String: QBittorrentTorrentProperties] = [:]
  private let transport: any RPCTransport
  private let decoder: JSONDecoder

  private struct ProfileSnapshot: Sendable {
    let profile: ServerProfile
    let epoch: UInt64
    let baseURL: URL
    let originHeader: String?
  }

  private final class LoginHandshake: @unchecked Sendable {
    let epoch: UInt64
    private let lock = NSLock()
    private var completed = false
    private var result: Result<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    init(epoch: UInt64) {
      self.epoch = epoch
    }

    func wait() async throws {
      try await withCheckedThrowingContinuation { continuation in
        lock.lock()
        if completed, let result {
          lock.unlock()
          continuation.resume(with: result)
          return
        }
        waiters.append(continuation)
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
      let continuations = waiters
      waiters.removeAll()
      lock.unlock()
      for continuation in continuations {
        continuation.resume(with: result)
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
    BackendSessionSyncState(sessionID: sidCookie, rotationCount: sessionRotationCount)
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

  /// Clears cached `SID` cookie, version cache, and `sync/maindata` state.
  public func clearSession() {
    clearCachedState()
  }

  private func clearCachedState() {
    sidCookie = nil
    authenticatedEpoch = nil
    cachedWebAPIVersion = nil
    cachedAppVersion = nil
    lastRid = 0
    cachedTorrentsByHash.removeAll()
    cachedServerState = QBittorrentServerState()
    hasServerState = false
    cachedTrackersByHash.removeAll()
    cachedPropertiesByHash.removeAll()
    if let handshake = activeLoginHandshake {
      activeLoginHandshake = nil
      handshake.finish(with: .failure(TransmissionRPCError.profileChanged))
    }
  }

  // MARK: - Session Methods

  /// Fetches daemon preferences, speed-limit mode, and version metadata.
  public func getSession() async throws -> SessionConfig {
    async let prefsData = requestData(endpoint: "app/preferences", method: "GET")
    async let altModeData = requestData(endpoint: "transfer/speedLimitsMode", method: "GET")

    let preferences = try decodeJSON(QBittorrentPreferences.self, from: try await prefsData)
    let altModeRaw =
      String(data: try await altModeData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    let altSpeedEnabled = altModeRaw == "1"

    await refreshVersionsIfNeeded()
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
    if let dir = updates.downloadDir { prefs["save_path"] = dir }
    if let peerPort = updates.peerPort { prefs["listen_port"] = peerPort }
    if let randomPort = updates.peerPortRandomOnStart { prefs["random_port"] = randomPort }
    if let upnp = updates.portForwardingEnabled { prefs["upnp"] = upnp }
    if let incompleteEnabled = updates.incompleteDirEnabled {
      prefs["temp_path_enabled"] = incompleteEnabled
    }
    if let incompleteDir = updates.incompleteDir { prefs["temp_path"] = incompleteDir }
    if let renamePartial = updates.renamePartialFiles {
      prefs["incomplete_files_ext"] = renamePartial
    }
    if let cacheSize = updates.cacheSizeMB { prefs["disk_cache"] = cacheSize }
    if let globalPeers = updates.peerLimitGlobal { prefs["max_connec"] = globalPeers }
    if let torrentPeers = updates.peerLimitPerTorrent {
      prefs["max_connec_per_torrent"] = torrentPeers
    }
    if let dlQueueEnabled = updates.downloadQueueEnabled {
      prefs["queueing_enabled"] = dlQueueEnabled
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

    if !prefs.isEmpty {
      let jsonData = try JSONSerialization.data(withJSONObject: prefs, options: [.sortedKeys])
      guard let jsonString = String(data: jsonData, encoding: .utf8) else {
        throw TransmissionRPCError.encodingError("Failed to encode preferences JSON.")
      }
      _ = try await postForm(endpoint: "app/setPreferences", fields: [("json", jsonString)])
    }

    if let desiredAltSpeed = updates.altSpeedEnabled {
      let currentData = try await requestData(endpoint: "transfer/speedLimitsMode", method: "GET")
      let currentRaw =
        String(data: currentData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
      let currentlyEnabled = currentRaw == "1"
      if currentlyEnabled != desiredAltSpeed {
        _ = try await postForm(endpoint: "transfer/toggleSpeedLimitsMode", fields: [])
      }
    }
  }

  /// Enforces PT Safe Mode (`dht: false, pex: false, lsd: false`) via `app/setPreferences`.
  public func enforcePTSafeMode() async throws {
    let payload = #"{"dht":false,"lsd":false,"pex":false}"#
    _ = try await postForm(endpoint: "app/setPreferences", fields: [("json", payload)])
  }

  /// Fetches global transfer statistics without advancing `sync/maindata` `rid`.
  public func getSessionStats() async throws -> SessionStats {
    let transferData = try await requestData(endpoint: "transfer/info", method: "GET")
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: transferData)

    if cachedTorrentsByHash.isEmpty && lastRid == 0 {
      let infoData = try await requestData(endpoint: "torrents/info", method: "GET")
      let patches = try decodeJSON([QBittorrentTorrentPatch].self, from: infoData)
      var tempState = cachedServerState
      tempState.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? 0)
      tempState.upInfoSpeed = max(0, transfer.upInfoSpeed ?? 0)
      tempState.dlInfoData = max(0, transfer.dlInfoData ?? 0)
      tempState.upInfoData = max(0, transfer.upInfoData ?? 0)
      let snapshots = patches.map { patch in
        QBittorrentTorrentSnapshot(hash: patch.hash ?? "", patch: patch)
      }
      return tempState.toSessionStats(torrents: snapshots)
    }

    var state = cachedServerState
    state.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? state.dlInfoSpeed)
    state.upInfoSpeed = max(0, transfer.upInfoSpeed ?? state.upInfoSpeed)
    state.dlInfoData = max(0, transfer.dlInfoData ?? state.dlInfoData)
    state.upInfoData = max(0, transfer.upInfoData ?? state.upInfoData)
    return state.toSessionStats(torrents: Array(cachedTorrentsByHash.values))
  }

  /// Checks whether qBittorrent reports `"connected"` in `transfer/info`.
  public func portTest() async throws -> Bool {
    let data = try await requestData(endpoint: "transfer/info", method: "GET")
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: data)
    return transfer.connectionStatus?.lowercased() == "connected"
  }

  /// Returns `free_space_on_disk` from `server_state` (or fetches `sync/maindata` if uncached).
  public func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    if !hasServerState {
      _ = try await getTorrentDelta(target: .all)
    }
    return FreeSpaceResult(path: path, sizeBytes: cachedServerState.freeSpaceOnDisk)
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
    let target: TorrentQueryTarget = ids.map(TorrentQueryTarget.ids) ?? .all
    let delta = try await getTorrentDelta(
      target: target,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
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
      lastRid = 0
      let data = try await requestData(
        endpoint: "sync/maindata",
        method: "GET",
        queryItems: [URLQueryItem(name: "rid", value: "0")]
      )
      let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
      return applyFullMainData(response)

    case .recentlyActive:
      let requestRid = lastRid
      let data = try await requestData(
        endpoint: "sync/maindata",
        method: "GET",
        queryItems: [URLQueryItem(name: "rid", value: String(requestRid))]
      )
      let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
      if requestRid == 0 || response.fullUpdate == true {
        return applyFullMainData(response)
      }
      return applyIncrementalMainData(response)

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

  /// Fetches lightweight file lists for collision checks.
  public func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    guard !ids.isEmpty else { return [:] }
    var result: [TorrentID: [TorrentFile]] = [:]
    result.reserveCapacity(ids.count)
    for id in ids {
      let hash = id.rawValue
      let data = try await requestData(
        endpoint: "torrents/files",
        method: "GET",
        queryItems: [URLQueryItem(name: "hash", value: hash)]
      )
      let dtos = try decodeJSON([QBittorrentFileDTO].self, from: data)
      result[id] = dtos.map { $0.toFileAndStat().0 }
    }
    return result
  }

  // MARK: - Torrent Mutations

  /// Adds a torrent from base64-encoded `.torrent` metainfo via multipart upload.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int]
  ) async throws -> AddTorrentResult {
    guard let torrentData = Data(base64Encoded: metainfoBase64, options: .ignoreUnknownCharacters),
      !torrentData.isEmpty
    else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Invalid torrent metainfo data."))
    }

    let metadata = try? TorrentFileParser.parse(data: torrentData)
    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)

    await refreshVersionsIfNeeded()
    let useV5 = cachedWebAPIVersion?.usesV5PauseResumeEndpoints ?? true
    let pauseKey = useV5 ? "stopped" : "paused"

    var fields: [(String, String)] = [(pauseKey, paused ? "true" : "false")]
    if let trimmedDir, !trimmedDir.isEmpty {
      fields.append(("savepath", trimmedDir))
      fields.append(("autoTMM", "false"))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let responseData = try await postMultipartTorrent(
      torrentData: torrentData,
      fields: fields
    )
    let body =
      String(data: responseData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.rpcError(result: "Fails.")
    }

    let hash = metadata?.infoHash?.lowercased() ?? ""
    let canonicalID =
      TorrentID(validating: hash)
      ?? .fallback(transmissionID: abs(metainfoBase64.hashValue))

    if !filesUnwanted.isEmpty, !hash.isEmpty {
      try await setFilesWantedWithRetry(
        torrentID: canonicalID,
        fileIndices: filesUnwanted,
        wanted: false
      )
    }

    return AddTorrentResult(
      id: canonicalID,
      transmissionID: 0,
      name: metadata?.name ?? "Torrent",
      hashString: hash,
      isDuplicate: false
    )
  }

  /// Adds a torrent from a magnet URI or URL via `torrents/add`.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String]
  ) async throws -> AddTorrentResult {
    let trimmed = filenameOrMagnet.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Torrent URL or magnet cannot be empty."))
    }

    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)

    await refreshVersionsIfNeeded()
    let useV5 = cachedWebAPIVersion?.usesV5PauseResumeEndpoints ?? true
    let pauseKey = useV5 ? "stopped" : "paused"

    var fields: [(String, String)] = [
      ("urls", trimmed),
      (pauseKey, paused ? "true" : "false"),
    ]
    if let trimmedDir, !trimmedDir.isEmpty {
      fields.append(("savepath", trimmedDir))
      fields.append(("autoTMM", "false"))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let responseData = try await postForm(endpoint: "torrents/add", fields: fields)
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
      ?? .fallback(transmissionID: abs(trimmed.hashValue))

    return AddTorrentResult(
      id: canonicalID,
      transmissionID: 0,
      name: parsedMagnet?.name ?? trimmed,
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
  }

  /// Removes the specified torrents, optionally deleting local data.
  public func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    guard !ids.isEmpty else { return }
    _ = try await postForm(
      endpoint: "torrents/delete",
      fields: [
        ("hashes", joinHashes(ids)),
        ("deleteFiles", deleteLocalData ? "true" : "false"),
      ]
    )
    for id in ids {
      cachedTorrentsByHash.removeValue(forKey: id.rawValue)
      cachedTrackersByHash.removeValue(forKey: id.rawValue)
      cachedPropertiesByHash.removeValue(forKey: id.rawValue)
    }
  }

  /// Updates wanted/unwanted selection for file indices inside `torrentID`.
  public func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    guard !fileIndices.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    let idList = fileIndices.map(String.init).joined(separator: "|")
    _ = try await postForm(
      endpoint: "torrents/filePrio",
      fields: [
        ("hash", torrentID.rawValue),
        ("id", idList),
        ("priority", wanted ? "1" : "0"),
      ]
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
    let qbPriority: String
    switch priority {
    case .high: qbPriority = "6"
    case .normal, .low: qbPriority = "1"
    }
    let idList = fileIndices.map(String.init).joined(separator: "|")
    _ = try await postForm(
      endpoint: "torrents/filePrio",
      fields: [
        ("hash", torrentID.rawValue),
        ("id", idList),
        ("priority", qbPriority),
      ]
    )
  }

  /// Updates per-torrent ratio and idle seeding limits for `ids`.
  public func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try TransmissionRPCClient.validateTorrentSeedingLimitsUpdate(update)
    guard update.hasAnyUpdate else { return }

    let ratioLimitStr: String
    switch update.seedRatioMode {
    case .global, .none:
      ratioLimitStr = "-2"
    case .unlimited:
      ratioLimitStr = "-1"
    case .single:
      ratioLimitStr = String(update.seedRatioLimit ?? 2.0)
    }

    let inactiveTimeLimitStr: String
    switch update.seedIdleMode {
    case .global, .none:
      inactiveTimeLimitStr = "-2"
    case .unlimited:
      inactiveTimeLimitStr = "-1"
    case .single:
      inactiveTimeLimitStr = String(update.seedIdleLimit ?? 30)
    }

    _ = try await postForm(
      endpoint: "torrents/setShareLimits",
      fields: [
        ("hashes", joinHashes(ids)),
        ("ratioLimit", ratioLimitStr),
        ("seedingTimeLimit", "-2"),
        ("inactiveSeedingTimeLimit", inactiveTimeLimitStr),
      ]
    )
  }

  /// Replaces the tag list on `ids` by diffing against cached or fetched tags.
  public func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let targetLabels = Set(TorrentLabelUtility.normalizeList(labels))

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
      let data = try await requestData(
        endpoint: "torrents/info",
        method: "GET",
        queryItems: [URLQueryItem(name: "hashes", value: uncachedHashes.joined(separator: "|"))]
      )
      let patches = try decodeJSON([QBittorrentTorrentPatch].self, from: data)
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? "")
        let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
        existingByHash[hash] = Set(snapshot.parsedTags)
      }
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
        fields: [("hashes", hashes), ("tags", toRemove.joined(separator: ","))]
      )
    }
    if !toAdd.isEmpty {
      _ = try await postForm(
        endpoint: "torrents/addTags",
        fields: [("hashes", hashes), ("tags", toAdd.joined(separator: ","))]
      )
    }

    let joinedTags = toAdd.joined(separator: ", ")
    for id in ids {
      cachedTorrentsByHash[id.rawValue]?.tags = joinedTags
    }
  }

  /// Relocates the download directory for `ids` via `torrents/setLocation`.
  public func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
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
      ]
    )
  }

  /// Applies per-torrent download and upload limits via `setDownloadLimit` / `setUploadLimit`.
  public func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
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

    if let trackerAdd = update.trackerAdd, !trackerAdd.isEmpty {
      let validURLs = trackerAdd.compactMap { raw -> String? in
        if case .success(let normalized) = TrackerURLValidator.normalizeAndValidate(raw) {
          return normalized
        }
        return nil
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
      let removeSet = Set(trackerRemove)
      for id in ids {
        let trackers = try await resolveTrackers(for: id.rawValue, forceRefresh: true)
        let urlsToRemove = trackers.filter { removeSet.contains($0.id) }.map(\.announce)
        if !urlsToRemove.isEmpty {
          _ = try await postForm(
            endpoint: "torrents/removeTrackers",
            fields: [("hash", id.rawValue), ("urls", urlsToRemove.joined(separator: "|"))]
          )
        }
      }
    }

    if let trackerReplace = update.trackerReplace, !trackerReplace.isEmpty {
      for id in ids {
        let trackers = try await resolveTrackers(for: id.rawValue, forceRefresh: true)
        let byID = Dictionary(uniqueKeysWithValues: trackers.map { ($0.id, $0.announce) })
        for replacement in trackerReplace {
          guard let origURL = byID[replacement.id],
            case .success(let newURL) = TrackerURLValidator.normalizeAndValidate(
              replacement.announce)
          else { continue }
          _ = try await postForm(
            endpoint: "torrents/editTracker",
            fields: [("hash", id.rawValue), ("origUrl", origURL), ("newUrl", newURL)]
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

  private func applyFullMainData(_ response: QBittorrentSyncMainDataResponse)
    -> TorrentDeltaResponse
  {
    let previousKeys = Set(cachedTorrentsByHash.keys)
    var nextTorrents: [String: QBittorrentTorrentSnapshot] = [:]
    if let rawTorrents = response.torrents {
      nextTorrents.reserveCapacity(rawTorrents.count)
      for (key, patch) in rawTorrents {
        let normalized = TorrentID.normalize(patch.hash ?? key)
        nextTorrents[normalized] = QBittorrentTorrentSnapshot(hash: normalized, patch: patch)
      }
    }

    let removedKeys = previousKeys.subtracting(nextTorrents.keys)
    for removed in removedKeys {
      cachedTrackersByHash.removeValue(forKey: removed)
      cachedPropertiesByHash.removeValue(forKey: removed)
    }

    cachedTorrentsByHash = nextTorrents
    if let serverStatePatch = response.serverState {
      cachedServerState.apply(serverStatePatch)
      hasServerState = true
    }
    lastRid = response.rid

    let snapshots = Array(cachedTorrentsByHash.values)
    let torrents = snapshots.map { snapshot in
      snapshot.toTorrent(
        cachedTrackers: cachedTrackersByHash[snapshot.hash],
        properties: cachedPropertiesByHash[snapshot.hash]
      )
    }
    let removedIDs = removedKeys.compactMap { TorrentID(validating: $0) }
    let stats = cachedServerState.toSessionStats(torrents: snapshots)
    return TorrentDeltaResponse(
      torrents: torrents,
      removedIDs: removedIDs,
      hasUnresolvedIdentityChanges: false,
      sessionStats: stats
    )
  }

  private func applyIncrementalMainData(
    _ response: QBittorrentSyncMainDataResponse
  ) -> TorrentDeltaResponse {
    var updatedHashes: [String] = []
    if let patches = response.torrents {
      updatedHashes.reserveCapacity(patches.count)
      for (key, patch) in patches {
        let normalized = TorrentID.normalize(patch.hash ?? key)
        if var existing = cachedTorrentsByHash[normalized] {
          existing.apply(patch)
          cachedTorrentsByHash[normalized] = existing
        } else {
          cachedTorrentsByHash[normalized] = QBittorrentTorrentSnapshot(
            hash: normalized,
            patch: patch
          )
        }
        updatedHashes.append(normalized)
      }
    }

    var removedIDs: [TorrentID] = []
    if let removed = response.torrentsRemoved {
      removedIDs.reserveCapacity(removed.count)
      for rawHash in removed {
        let normalized = TorrentID.normalize(rawHash)
        cachedTorrentsByHash.removeValue(forKey: normalized)
        cachedTrackersByHash.removeValue(forKey: normalized)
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

    let updatedTorrents = updatedHashes.compactMap { hash -> Torrent? in
      guard let snapshot = cachedTorrentsByHash[hash] else { return nil }
      return snapshot.toTorrent(
        cachedTrackers: cachedTrackersByHash[hash],
        properties: cachedPropertiesByHash[hash]
      )
    }
    let stats = cachedServerState.toSessionStats(torrents: Array(cachedTorrentsByHash.values))
    return TorrentDeltaResponse(
      torrents: updatedTorrents,
      removedIDs: removedIDs,
      hasUnresolvedIdentityChanges: false,
      sessionStats: stats
    )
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

    let missingHashes = ids.map(\.rawValue).filter { cachedTorrentsByHash[$0] == nil }
    if !missingHashes.isEmpty {
      let data = try await requestData(
        endpoint: "torrents/info",
        method: "GET",
        queryItems: [URLQueryItem(name: "hashes", value: missingHashes.joined(separator: "|"))]
      )
      let patches = try decodeJSON([QBittorrentTorrentPatch].self, from: data)
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? "")
        if !hash.isEmpty {
          cachedTorrentsByHash[hash] = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
        }
      }
    }

    var torrents: [Torrent] = []
    torrents.reserveCapacity(ids.count)

    for id in ids {
      let hash = id.rawValue
      guard let snapshot = cachedTorrentsByHash[hash] else { continue }

      let trackers = try await resolveTrackers(for: hash, forceRefresh: true)
      var properties = cachedPropertiesByHash[hash]
      if properties == nil || includePieces {
        let propData = try await requestData(
          endpoint: "torrents/properties",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)]
        )
        let decoded = try decodeJSON(QBittorrentTorrentProperties.self, from: propData)
        cachedPropertiesByHash[hash] = decoded
        properties = decoded
      }

      var files: [TorrentFile] = []
      var fileStats: [TorrentFileStat] = []
      if includeFiles || includeFileStats {
        let filesData = try await requestData(
          endpoint: "torrents/files",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)]
        )
        let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
        for dto in dtos {
          let (file, stat) = dto.toFileAndStat()
          if includeFiles { files.append(file) }
          if includeFileStats { fileStats.append(stat) }
        }
      }

      var peers: [TorrentPeer] = []
      if includePeers {
        let peersData = try await requestData(
          endpoint: "sync/torrentPeers",
          method: "GET",
          queryItems: [
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "rid", value: "0"),
          ]
        )
        let decoded = try decodeJSON(QBittorrentPeersResponse.self, from: peersData)
        peers = decoded.peers?.values.map { $0.toTorrentPeer() } ?? []
      }

      var piecesBase64: String?
      if includePieces {
        let pieceData = try await requestData(
          endpoint: "torrents/pieceStates",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)]
        )
        let states = try decodeJSON([Int].self, from: pieceData)
        piecesBase64 = QBittorrentPieceStatesEncoder.encodeBase64Bitfield(from: states)
      }

      torrents.append(
        snapshot.toTorrent(
          cachedTrackers: trackers,
          properties: properties,
          files: files,
          fileStats: fileStats,
          peers: peers,
          pieces: piecesBase64
        )
      )
    }

    return TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }

  private func resolveTrackers(
    for hash: String,
    forceRefresh: Bool = false
  ) async throws -> [TrackerStat] {
    if !forceRefresh, let cached = cachedTrackersByHash[hash] {
      return cached
    }
    let data = try await requestData(
      endpoint: "torrents/trackers",
      method: "GET",
      queryItems: [URLQueryItem(name: "hash", value: hash)]
    )
    let dtos = try decodeJSON([QBittorrentTrackerDTO].self, from: data)
    let realTrackers =
      dtos
      .filter { !$0.isSyntheticPseudoTracker }
      .enumerated()
      .map { idx, dto in dto.toTrackerStat(index: idx) }
    cachedTrackersByHash[hash] = realTrackers
    return realTrackers
  }

  private func performStartOrStop(ids: [TorrentID]?, isStart: Bool) async throws {
    let hashes = ids.map(joinHashes) ?? "all"
    await refreshVersionsIfNeeded()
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
      _ = try await postForm(endpoint: primary, fields: [("hashes", hashes)])
    } catch TransmissionRPCError.httpError(statusCode: 404, message: _) {
      _ = try await postForm(endpoint: fallback, fields: [("hashes", hashes)])
      if useV5 {
        cachedWebAPIVersion = QBittorrentWebAPIVersion(major: 2, minor: 9, patch: 0)
      } else {
        cachedWebAPIVersion = QBittorrentWebAPIVersion(major: 2, minor: 11, patch: 0)
      }
    }
  }

  private func refreshVersionsIfNeeded() async {
    if cachedWebAPIVersion == nil,
      let data = try? await requestData(endpoint: "app/webapiVersion", method: "GET"),
      let raw = String(data: data, encoding: .utf8)
    {
      cachedWebAPIVersion = QBittorrentWebAPIVersion(parsing: raw)
    }
    if cachedAppVersion == nil,
      let data = try? await requestData(endpoint: "app/version", method: "GET"),
      let raw = String(data: data, encoding: .utf8)
    {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        cachedAppVersion = trimmed
      }
    }
  }

  private func setFilesWantedWithRetry(
    torrentID: TorrentID,
    fileIndices: [Int],
    wanted: Bool
  ) async throws {
    var attempt = 0
    while true {
      do {
        try await setFilesWanted(torrentID: torrentID, fileIndices: fileIndices, wanted: wanted)
        return
      } catch TransmissionRPCError.httpError(statusCode: 404, message: _) where attempt < 2 {
        attempt += 1
        try await Task.sleep(nanoseconds: 100_000_000)
      }
    }
  }

  private func joinHashes(_ ids: [TorrentID]) -> String {
    ids.map(\.rawValue).joined(separator: "|")
  }

  // MARK: - HTTP Transport, Auth & 403 Re-Auth

  private func captureProfileSnapshot() throws -> ProfileSnapshot {
    guard let baseURL = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }
    var origin: String?
    if let scheme = baseURL.scheme, let host = baseURL.host {
      if let port = baseURL.port {
        origin = "\(scheme)://\(host):\(port)"
      } else {
        origin = "\(scheme)://\(host)"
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

  private func ensureAuthenticated(for snapshot: ProfileSnapshot) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard hasCredentials(for: snapshot) else { return }
    if sidCookie != nil && authenticatedEpoch == snapshot.epoch {
      return
    }
    try await performSingleFlightLogin(for: snapshot)
  }

  private func performSingleFlightLogin(for snapshot: ProfileSnapshot) async throws {
    if let existing = activeLoginHandshake, existing.epoch == snapshot.epoch {
      try await existing.wait()
      return
    }

    let handshake = LoginHandshake(epoch: snapshot.epoch)
    activeLoginHandshake = handshake

    do {
      try await executeLogin(for: snapshot)
      if activeLoginHandshake === handshake {
        activeLoginHandshake = nil
      }
      handshake.finish(with: .success(()))
    } catch {
      if activeLoginHandshake === handshake {
        activeLoginHandshake = nil
      }
      handshake.finish(with: .failure(error))
      throw error
    }
  }

  private func executeLogin(for snapshot: ProfileSnapshot) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: "auth/login")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.timeoutInterval = 15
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
    guard snapshot.epoch == profileEpoch else {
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

    if let extractedSID = Self.extractSIDCookie(from: http) {
      sidCookie = extractedSID
      authenticatedEpoch = snapshot.epoch
    } else if body == "Ok." {
      authenticatedEpoch = snapshot.epoch
    } else {
      throw TransmissionRPCError.unauthorized
    }
  }

  private func postForm(endpoint: String, fields: [(String, String)]) async throws -> Data {
    try await requestData(
      endpoint: endpoint,
      method: "POST",
      contentType: "application/x-www-form-urlencoded; charset=utf-8",
      body: formEncode(fields)
    )
  }

  private func postMultipartTorrent(
    torrentData: Data,
    fields: [(String, String)]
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
      timeout: 30
    )
  }

  private func requestData(
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem] = [],
    contentType: String? = nil,
    body: Data? = nil,
    timeout: TimeInterval = 10
  ) async throws -> Data {
    let snapshot = try captureProfileSnapshot()
    try await ensureAuthenticated(for: snapshot)

    let sentSID = (authenticatedEpoch == snapshot.epoch) ? sidCookie : nil
    do {
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sid: sentSID
      )
    } catch TransmissionRPCError.forbidden {
      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      guard hasCredentials(for: snapshot) else {
        throw TransmissionRPCError.forbidden
      }

      if sidCookie == nil || sidCookie == sentSID {
        sidCookie = nil
        authenticatedEpoch = nil
        sessionRotationCount += 1
        try await performSingleFlightLogin(for: snapshot)
      }

      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      let rotatedSID = (authenticatedEpoch == snapshot.epoch) ? sidCookie : nil
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sid: rotatedSID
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
    sid: String?
  ) async throws -> Data {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: endpoint, queryItems: queryItems)
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.timeoutInterval = timeout
    if let contentType {
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    if let origin = snapshot.originHeader {
      request.setValue(origin, forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    if let sid {
      request.setValue("SID=\(sid)", forHTTPHeaderField: "Cookie")
    }
    request.httpBody = body

    let (data, response) = try await executeTransport(request)
    guard snapshot.epoch == profileEpoch else {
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

  /// Extracts `SID=<value>` from `Set-Cookie` headers (case-insensitive, supports multi-cookie).
  public static func extractSIDCookie(from response: HTTPURLResponse) -> String? {
    guard let url = response.url else { return nil }
    var stringHeaders: [String: String] = [:]
    for (rawKey, rawValue) in response.allHeaderFields {
      if let key = rawKey as? String, let value = rawValue as? String {
        stringHeaders[key] = value
      }
    }
    let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
    for cookie in cookies where cookie.name.caseInsensitiveCompare("SID") == .orderedSame {
      if !cookie.value.isEmpty {
        return cookie.value
      }
    }
    return nil
  }
}
