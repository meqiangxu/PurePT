import Foundation

extension QBittorrentBackend {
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
    if updates.diskCacheAutomatic == true {
      prefs["disk_cache"] = -1
    } else if let cacheSize = updates.cacheSizeMB {
      prefs["disk_cache"] = cacheSize
    }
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
    if let protocolMode = updates.bittorrentProtocol {
      prefs["bittorrent_protocol"] = protocolMode.rawValue
    } else if let utp = updates.utpEnabled {
      prefs["bittorrent_protocol"] = utp ? 0 : 1
    }

    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let changesSavePath = updates.downloadDir != nil

    if !prefs.isEmpty {
      let jsonData = try JSONSerialization.data(withJSONObject: prefs, options: [.sortedKeys])
      guard let jsonString = String(data: jsonData, encoding: .utf8) else {
        throw TransmissionRPCError.encodingError("Failed to encode preferences JSON.")
      }
      if changesSavePath {
        cache.invalidateFreeSpaceCache()
      }
      _ = try await postForm(
        endpoint: "app/setPreferences",
        fields: [("json", jsonString)],
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      if changesSavePath,
        profileEpoch == expectedEpoch,
        cache.cacheResetGeneration == expectedResetGen
      {
        cache.invalidateFreeSpaceCache()
      }
    }

    if let desiredAltSpeed = updates.altSpeedEnabled {
      try await acquireAltSpeedUpdateSlot()
      defer { releaseAltSpeedUpdateSlot() }
      guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      let currentData = try await requestData(
        endpoint: "transfer/speedLimitsMode",
        method: "GET",
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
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

    if !cache.hasCompletedFullSync || (cache.torrentsByHash.isEmpty && cache.lastRid == 0) {
      let infoData = try await requestData(
        endpoint: "torrents/info",
        method: "GET",
        timeout: timeout
      )
      let patches = try decodeTorrentInfo(from: infoData)
      var tempState = cache.serverState
      tempState.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? 0)
      tempState.upInfoSpeed = max(0, transfer.upInfoSpeed ?? 0)
      tempState.dlInfoData = max(0, transfer.dlInfoData ?? 0)
      tempState.upInfoData = max(0, transfer.upInfoData ?? 0)
      let snapshots = patches.map { patch in
        QBittorrentTorrentSnapshot(hash: patch.hash ?? patch.infohashV1 ?? "", patch: patch)
      }
      return tempState.toSessionStats(torrents: snapshots)
    }

    var state = cache.serverState
    state.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? state.dlInfoSpeed)
    state.upInfoSpeed = max(0, transfer.upInfoSpeed ?? state.upInfoSpeed)
    state.dlInfoData = max(0, transfer.dlInfoData ?? state.dlInfoData)
    state.upInfoData = max(0, transfer.upInfoData ?? state.upInfoData)
    return state.toSessionStats(
      totalCount: cache.torrentsByHash.count,
      pausedCount: cache.pausedTorrentCount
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

  /// Fetches fleet telemetry and optionally inspects secondary trackers for error detection.
  public func getFleetTelemetry(
    timeout: TimeInterval,
    inspectAllErrors: Bool
  ) async throws -> FleetPollTelemetry {
    guard inspectAllErrors else {
      return try await getFleetTelemetry(timeout: timeout)
    }
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    async let transferData = requestData(
      endpoint: "transfer/info",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    async let infoData = requestData(
      endpoint: "torrents/info",
      method: "GET",
      timeout: timeout,
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )

    let rawTransfer = try await transferData
    let rawInfo = try await infoData
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: rawTransfer)
    let patches = try decodeTorrentInfo(from: rawInfo)

    var tempState = QBittorrentServerState()
    tempState.dlInfoSpeed = max(0, transfer.dlInfoSpeed ?? 0)
    tempState.upInfoSpeed = max(0, transfer.upInfoSpeed ?? 0)
    tempState.dlInfoData = max(0, transfer.dlInfoData ?? 0)
    tempState.upInfoData = max(0, transfer.upInfoData ?? 0)

    let now = Date()
    let snapshots = patches.map { patch in
      let normalizedHash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      return QBittorrentTorrentSnapshot(hash: normalizedHash, patch: patch)
    }
    for snapshot in snapshots where !snapshot.hash.isEmpty {
      guard let entry = cache.trackersByHash[snapshot.hash] else { continue }
      let isExpired = now.timeIntervalSince(entry.fetchedAt) >= Self.trackerCacheTTL
      let recoveredToWorkingTracker =
        !snapshot.tracker.isEmpty
        && !entry.trackers.contains {
          $0.announce == snapshot.tracker && $0.lastAnnounceSucceeded
        }
      let announces = Set(entry.trackers.map { TrackerURLValidator.identityBytes($0.announce) })
      let countMismatched =
        snapshot.hasTrackersCount && announces.count != snapshot.trackersCount
      if isExpired || entry.healthInvalidated || recoveredToWorkingTracker || countMismatched {
        cache.trackersByHash.removeValue(forKey: snapshot.hash)
      }
    }
    let (_, incomplete) = await probeTrackersForSnapshots(
      snapshots,
      now: now,
      expectedEpoch: expectedEpoch,
      expectedResetGen: expectedResetGen,
      resolveTrackers: false,
      inspectAllErrors: true
    )
    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let stats = tempState.toSessionStats(torrents: snapshots)
    let summaries = snapshots.map { snapshot in
      let isCompleteWithoutProbe =
        snapshot.hasTrackersCount
        && (snapshot.trackersCount == 0
          || (snapshot.trackersCount == 1 && !snapshot.tracker.isEmpty))
      let cachedTrackers =
        isCompleteWithoutProbe
        ? nil
        : cache.trackersByHash[snapshot.hash]?.snapshotTrackers(forRules: false)
      return FleetTorrentSummary(torrent: snapshot.toTorrent(cachedTrackers: cachedTrackers))
    }
    return FleetPollTelemetry(
      stats: stats,
      summaries: summaries,
      hasIncompleteTrackerInspection: incomplete
    )
  }

  /// Checks whether qBittorrent reports `"connected"` in `transfer/info`.
  public func portTest() async throws -> Bool {
    let data = try await requestData(endpoint: "transfer/info", method: "GET")
    let transfer = try decodeJSON(QBittorrentTransferInfo.self, from: data)
    return transfer.connectionStatus?.lowercased() == "connected"
  }

  /// Returns `free_space_on_disk` for `path` only when it matches the default `save_path`.
  ///
  /// Fetches `app/preferences` to verify qBittorrent's current default `save_path`. For arbitrary
  /// or unverified destinations, returns unknown free space (`sizeBytes: -1`). Fetches
  /// `sync/maindata?rid=0` read-only when uncached or after a default-path change without mutating
  /// `cache.lastRid` or `cache.torrentsByHash`.
  public func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    try validateBoundProfile()
    guard let normalizedRequestedPath = DownloadDirectoryCatalog.normalizePath(path) else {
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }

    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let expectedSavePathGen = cache.savePathGeneration
    let expectedFreeSpaceRev = cache.freeSpaceRevision
    let prefsData = try await requestData(
      endpoint: "app/preferences",
      method: "GET",
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    let preferences = try decodeJSON(QBittorrentPreferences.self, from: prefsData)
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    guard cache.savePathGeneration == expectedSavePathGen else {
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }
    guard
      let rawSavePath = preferences.savePath,
      let normalizedSavePath = DownloadDirectoryCatalog.normalizePath(rawSavePath),
      normalizedSavePath == normalizedRequestedPath
    else {
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }

    if cache.hasServerState,
      cache.freeSpaceSavePath == normalizedSavePath,
      cache.freeSpaceRevision == expectedFreeSpaceRev
    {
      return FreeSpaceResult(path: path, sizeBytes: cache.serverState.freeSpaceOnDisk)
    }

    let data = try await requestData(
      endpoint: "sync/maindata",
      method: "GET",
      queryItems: [URLQueryItem(name: "rid", value: "0")],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    guard cache.savePathGeneration == expectedSavePathGen else {
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }
    if let torrents = response.torrents {
      for (hash, patch) in torrents { observeShareLimits(patch, fallbackHash: hash) }
    }
    let canCommit = cache.freeSpaceRevision == expectedFreeSpaceRev
    guard let freshFreeSpace = response.serverState?.freeSpaceOnDisk else {
      if canCommit {
        cache.freeSpaceSavePath = nil
        cache.freeSpaceRevision &+= 1
      }
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }
    if canCommit {
      cache.freeSpaceSavePath = normalizedSavePath
      if cache.hasServerState {
        cache.serverState.freeSpaceOnDisk = freshFreeSpace
      }
      cache.freeSpaceRevision &+= 1
    } else if let currentCachedPath = cache.freeSpaceSavePath,
      currentCachedPath != normalizedSavePath
    {
      return FreeSpaceResult(path: path, sizeBytes: -1)
    }
    return FreeSpaceResult(path: path, sizeBytes: freshFreeSpace)
  }

  // MARK: - Torrent Queries

  /// Retains the original wire fields while file inspection identifies affected siblings.
  struct SafetyInventory: Sendable {
    let snapshots: [QBittorrentTorrentSnapshot]
    let epoch: UInt64
    let reset: UInt64
  }

  func safetyInventory() async throws -> SafetyInventory {
    let epoch = profileEpoch
    let reset = cache.cacheResetGeneration
    let data = try await requestData(endpoint: "torrents/info", method: "GET")
    let snapshots = try decodeTorrentInfo(from: data).map { patch in
      let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      return QBittorrentTorrentSnapshot(hash: hash, patch: patch)
    }
    guard profileEpoch == epoch && cache.cacheResetGeneration == reset else {
      throw TransmissionRPCError.profileChanged
    }
    return SafetyInventory(snapshots: snapshots, epoch: epoch, reset: reset)
  }

  static func isTrackerListComplete(
    _ trackers: [TrackerStat], for snapshot: QBittorrentTorrentSnapshot
  ) -> Bool {
    guard snapshot.hasTrackersCount, snapshot.trackersCount >= 0 else { return false }
    let announces = Set(trackers.map { TrackerURLValidator.identityBytes($0.announce) })
    guard announces.count >= snapshot.trackersCount,
      snapshot.tracker.isEmpty
        || announces.contains(TrackerURLValidator.identityBytes(snapshot.tracker))
    else {
      return false
    }
    return trackers.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
  }

  // Use the wire count and explicit privacy from the same fresh inventory. Only
  // rows that cannot establish both need the full tracker and properties lookup.
  func ruleReportTorrents() async throws -> [Torrent] {
    let source = try await safetyInventory()
    var rows = source.snapshots.map { $0.toTorrent() }
    let ids = Set(source.snapshots.compactMap { TorrentID(validating: $0.hash) })
    guard ids.count == rows.count else {
      throw TransmissionRPCError.decodingError("Incomplete torrent inventory")
    }
    let pending = rows.indices.filter {
      rows[$0].isPrivateUnknown
        || !Self.isTrackerListComplete(rows[$0].trackerStats, for: source.snapshots[$0])
    }
    let verified = try await DaemonSafetyOperations.loadTargetsWithTrackers(
      pending.map { rows[$0] }, using: self, includePaused: true)
    try Task.checkCancellation()
    guard profileEpoch == source.epoch && cache.cacheResetGeneration == source.reset else {
      throw TransmissionRPCError.profileChanged
    }
    for (index, row) in zip(pending, verified) {
      rows[index] = row
    }
    return rows
  }

  // A sole working tracker is already fully represented in torrents/info.
  // Bound simultaneous requests for the remaining rows, keeping the original order.
  func mobileErrorTorrents() async throws -> [Torrent] {
    let source = try await safetyInventory()
    var rows = source.snapshots.map { $0.toTorrent() }
    let ids = Set(source.snapshots.compactMap { TorrentID(validating: $0.hash) })
    guard ids.count == rows.count else {
      throw TransmissionRPCError.decodingError("Incomplete torrent inventory")
    }
    let pending = rows.indices.filter {
      !Self.isTrackerListComplete(rows[$0].trackerStats, for: source.snapshots[$0])
    }
    try await withThrowingTaskGroup(of: (Int, Torrent).self) { group in
      for (offset, index) in pending.enumerated() {
        try Task.checkCancellation()
        if offset >= Self.maxConcurrentFileListRequests, let (i, row) = try await group.next() {
          rows[i] = row
        }
        let snapshot = source.snapshots[index]
        group.addTask {
          let live = try await self.resolveTrackers(
            for: snapshot.hash, forceRefresh: true, expectedEpoch: source.epoch,
            expectedResetGen: source.reset, validateAgainst: snapshot)
          let row = snapshot.toTorrent(
            cachedTrackers: live.trackers, inferredPrivate: live.inferredPrivate)
          return (index, row)
        }
      }
      for try await (index, row) in group {
        rows[index] = row
      }
    }
    try Task.checkCancellation()
    guard profileEpoch == source.epoch && cache.cacheResetGeneration == source.reset else {
      throw TransmissionRPCError.profileChanged
    }
    return rows
  }

  /// Resolve all trackers for the actual affected set, including stopped siblings.
  func safetyTorrents(in source: SafetyInventory, affectedIDs: Set<TorrentID>) async throws
    -> [TorrentID: Torrent]
  {
    let epoch = source.epoch
    let reset = source.reset
    var inventory: [TorrentID: Torrent] = [:]
    for snapshot in source.snapshots {
      let hash = snapshot.hash
      guard let id = TorrentID(validating: hash), affectedIDs.contains(id) else { continue }
      let live = try await resolveTrackers(
        for: hash,
        forceRefresh: true,
        expectedEpoch: epoch,
        expectedResetGen: reset,
        validateAgainst: snapshot
      )
      inventory[id] = snapshot.toTorrent(
        cachedTrackers: live.trackers, inferredPrivate: live.inferredPrivate)
    }
    try Task.checkCancellation()
    guard profileEpoch == epoch && cache.cacheResetGeneration == reset else {
      throw TransmissionRPCError.profileChanged
    }
    guard inventory.count == affectedIDs.count else {
      throw TransmissionRPCError.decodingError(L10n.string("Tracker list is incomplete."))
    }
    return inventory
  }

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
    let expectedResetGen = cache.cacheResetGeneration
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
        guard let entry = cache.trackersByHash[snapshot.hash] else { continue }
        let isExpired = now.timeIntervalSince(entry.fetchedAt) >= Self.trackerCacheTTL
        let recoveredToWorkingTracker =
          !snapshot.tracker.isEmpty
          && !entry.trackers.contains {
            $0.announce == snapshot.tracker && $0.lastAnnounceSucceeded
          }
        if isExpired || recoveredToWorkingTracker {
          cache.trackersByHash.removeValue(forKey: snapshot.hash)
        }
      }
      await probeTrackersForSnapshots(
        snapshots,
        now: now,
        expectedEpoch: expectedEpoch,
        expectedResetGen: expectedResetGen
      )
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      return snapshots.map { snapshot in
        snapshot.toTorrent(
          cachedTrackers: cache.trackersByHash[snapshot.hash]?.snapshotTrackers(forRules: false),
          properties: cache.propertiesByHash[snapshot.hash],
          inferredPrivate: cache.inferredPrivateByHash[snapshot.hash]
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

  /// Queries incremental `sync/maindata` deltas since `cache.lastRid`.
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

  private struct PendingMainDataSync: Sendable {
    var snapshotsToEmit: [QBittorrentTorrentSnapshot]
    let sessionStats: SessionStats
    let rateAvailability: TorrentDeltaResponse.RateAvailability
    let removedIDs: [TorrentID]
    let now: Date
  }

  func performSyncMainData(
    resetToFull: Bool, resolveTrackers: Bool = false, inspectAllErrors: Bool = false
  ) async throws -> TorrentDeltaResponse {
    try await acquireSyncMainDataSlot()
    let expectedEpoch = profileEpoch
    let expectedSyncGen = cache.syncGeneration
    let expectedResetGen = cache.cacheResetGeneration
    let requestRid = resetToFull ? 0 : cache.lastRid
    var pending: PendingMainDataSync
    do {
      let data = try await requestData(
        endpoint: "sync/maindata",
        method: "GET",
        queryItems: [URLQueryItem(name: "rid", value: String(requestRid))]
      )
      let response = try decodeJSON(QBittorrentSyncMainDataResponse.self, from: data)
      guard
        profileEpoch == expectedEpoch,
        cache.syncGeneration == expectedSyncGen,
        cache.cacheResetGeneration == expectedResetGen
      else {
        throw TransmissionRPCError.profileChanged
      }
      if requestRid == 0 || response.fullUpdate == true {
        pending = applyFullMainDataSyncState(response)
      } else {
        guard cache.syncChain.firstCancelledGeneration == nil else {
          throw TransmissionRPCError.profileChanged
        }
        pending = applyIncrementalMainDataSyncState(response)
      }
      releaseSyncMainDataSlot()
    } catch {
      releaseSyncMainDataSlot()
      throw error
    }

    let chain = cache.syncChain
    let appliedGeneration = cache.syncGeneration
    // Cache eviction precedes tracker probes. A full read can start before this
    // response is delivered or discarded, so remember its removals until delivery.
    for id in pending.removedIDs {
      cache.undeliveredRemovals[id.rawValue] = appliedGeneration
    }
    // Stopped rows may never appear in subsequent deltas. Use the existing bounded
    // probe budget across the inventory and emit newly inspected rows as well.
    let candidates = resolveTrackers ? Array(cache.torrentsByHash.values) : pending.snapshotsToEmit
    let (probed, incomplete) = await probeTrackersForSnapshots(
      candidates,
      now: pending.now,
      expectedEpoch: expectedEpoch,
      expectedResetGen: expectedResetGen,
      resolveTrackers: resolveTrackers,
      inspectAllErrors: inspectAllErrors && resetToFull
    )
    if resolveTrackers && !probed.isEmpty {
      let emitted = Set(pending.snapshotsToEmit.map(\.hash))
      pending.snapshotsToEmit += candidates.filter {
        probed.contains($0.hash) && !emitted.contains($0.hash)
      }
    }
    // A failed Errors read has consumed the cursor but cannot deliver its rows.
    // Invalidate that chain just as for cancellation so the retry starts at rid 0.
    if Task.isCancelled || incomplete {
      if profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen {
        chain.firstCancelledGeneration = min(
          chain.firstCancelledGeneration ?? appliedGeneration, appliedGeneration
        )
        if chain === cache.syncChain {
          cache.lastRid = 0
        }
      }
      try Task.checkCancellation()
    }
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    if incomplete {
      throw TransmissionRPCError.decodingError(L10n.string("Tracker list is incomplete."))
    }
    if let cancelled = chain.firstCancelledGeneration, cancelled < appliedGeneration {
      throw TransmissionRPCError.profileChanged
    }
    for id in pending.removedIDs where cache.undeliveredRemovals[id.rawValue] == appliedGeneration {
      cache.undeliveredRemovals.removeValue(forKey: id.rawValue)
    }
    return buildMainDataResponse(from: pending, preservePrimaryTracker: resolveTrackers)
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

  // MARK: - Sync & Inspector Helpers

  private func refreshTrackerCache(
    previous: QBittorrentTorrentSnapshot?, current: QBittorrentTorrentSnapshot, now: Date
  ) {
    let hash = current.hash
    guard let entry = cache.trackersByHash[hash] else { return }
    guard now.timeIntervalSince(entry.fetchedAt) < Self.trackerCacheTTL else {
      cache.trackersByHash.removeValue(forKey: hash)
      return
    }
    guard let previous else { return }
    let changed = previous.tracker != current.tracker
    // qBittorrent clears its working tracker on stop. Keep only known identities
    // across that transition, without treating old announce results as current.
    let stopped =
      changed && current.tracker.isEmpty
      && entry.trackers.contains {
        $0.announce == previous.tracker
      }
    // On resume, an earlier tier may have been removed while the count stayed
    // constant. Only reuse the list when its first rule still matches the wire.
    let resumed =
      changed && previous.tracker.isEmpty
      && entry.trackers.min(by: { $0.tier < $1.tier })?.announce == current.tracker
    if previous.trackersCount != current.trackersCount || (changed && !stopped && !resumed) {
      // A backup becoming active and a removed primary look identical here.
      // Let the bounded probe queue resolve membership without the old cooldown.
      if changed, previous.tracker.isEmpty,
        entry.trackers.contains(where: { $0.announce == current.tracker })
      {
        cache.trackerErrorProbeLastAttempt.removeValue(forKey: hash)
      }
      cache.trackersByHash.removeValue(forKey: hash)
    } else if changed || previous.state != current.state {
      cache.trackersByHash[hash]?.healthInvalidated = true
    }
  }

  private func applyFullMainDataSyncState(
    _ response: QBittorrentSyncMainDataResponse
  ) -> PendingMainDataSync {
    let now = Date()
    let previousTorrents = cache.torrentsByHash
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
        refreshTrackerCache(previous: previousTorrents[normalized], current: snapshot, now: now)
      }
    }

    let nextKeys = Set(nextTorrents.keys)
    let removedKeys = previousKeys.subtracting(nextKeys)
    for removed in removedKeys {
      cache.evict(hash: removed)
    }
    cache.pruneAbsentHashes(retaining: nextKeys)

    cache.syncChain = MainDataChain()
    cache.replaceTorrents(nextTorrents, pausedCount: nextPausedCount)
    // Only incremental patches can inherit the previous snapshot's rates.
    cache.serverState.rateAvailability = .init()
    if let serverStatePatch = response.serverState {
      cache.serverState.apply(serverStatePatch)
      cache.hasServerState = true
      if serverStatePatch.freeSpaceOnDisk != nil {
        cache.freeSpaceRevision &+= 1
      }
    }
    if let rawCategories = response.categories {
      var nextCategories: [String: TorrentCategory] = [:]
      nextCategories.reserveCapacity(rawCategories.count)
      for (key, dto) in rawCategories {
        guard
          let name = TorrentCategoryUtility.normalizeName(dto.name)
            ?? TorrentCategoryUtility.normalizeName(key)
        else { continue }
        let savePath = TorrentCategoryUtility.normalizeSavePath(dto.savePath)
        nextCategories[name] = TorrentCategory(name: name, savePath: savePath)
      }
      cache.categoriesByName = nextCategories
    } else {
      cache.categoriesByName.removeAll()
    }
    cache.lastRid = response.rid
    cache.hasCompletedFullSync = true
    cache.syncGeneration &+= 1

    let allSnapshots = Array(nextTorrents.values)
    let sessionStats = cache.serverState.toSessionStats(
      totalCount: cache.torrentsByHash.count,
      pausedCount: cache.pausedTorrentCount
    )
    let missing = cache.undeliveredRemovals.keys.filter { nextTorrents[$0] == nil }
    cache.undeliveredRemovals.removeAll()
    let removedIDs = removedKeys.union(missing).compactMap { TorrentID(validating: $0) }
    return PendingMainDataSync(
      snapshotsToEmit: allSnapshots,
      sessionStats: sessionStats,
      rateAvailability: cache.serverState.rateAvailability,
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
        if var existing = cache.torrentsByHash[normalized] {
          let previous = existing
          existing.apply(patch)
          refreshTrackerCache(previous: previous, current: existing, now: now)
          cache.upsertTorrent(existing)
        } else {
          cache.upsertTorrent(
            QBittorrentTorrentSnapshot(
              hash: normalized,
              patch: patch
            )
          )
        }
        if patch.shareLimitAction != nil || patch.ratioLimit != nil
          || patch.seedingTimeLimit != nil || patch.inactiveSeedingTimeLimit != nil,
          let snapshot = cache.torrentsByHash[normalized]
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
        cache.evict(hash: normalized)
        if let id = TorrentID(validating: normalized) {
          removedIDs.append(id)
        }
      }
    }

    if let serverStatePatch = response.serverState {
      cache.serverState.apply(serverStatePatch)
      cache.hasServerState = true
      if serverStatePatch.freeSpaceOnDisk != nil {
        cache.freeSpaceRevision &+= 1
      }
    }
    if let updatedCategories = response.categories {
      for (key, dto) in updatedCategories {
        guard
          let name = TorrentCategoryUtility.normalizeName(dto.name)
            ?? TorrentCategoryUtility.normalizeName(key)
        else { continue }
        let savePath = TorrentCategoryUtility.normalizeSavePath(dto.savePath)
        cache.categoriesByName[name] = TorrentCategory(name: name, savePath: savePath)
      }
    }
    if let removedCategories = response.categoriesRemoved {
      for rawName in removedCategories {
        if let name = TorrentCategoryUtility.normalizeName(rawName) {
          cache.categoriesByName.removeValue(forKey: name)
        }
      }
    }
    cache.lastRid = response.rid
    cache.syncGeneration &+= 1

    let emittedSnapshots = updatedHashes.compactMap { cache.torrentsByHash[$0] }
    let sessionStats = cache.serverState.toSessionStats(
      totalCount: cache.torrentsByHash.count,
      pausedCount: cache.pausedTorrentCount
    )
    return PendingMainDataSync(
      snapshotsToEmit: emittedSnapshots,
      sessionStats: sessionStats,
      rateAvailability: cache.serverState.rateAvailability,
      removedIDs: removedIDs,
      now: now
    )
  }

  private func buildMainDataResponse(
    from pending: PendingMainDataSync, preservePrimaryTracker: Bool
  ) -> TorrentDeltaResponse {
    let torrents = pending.snapshotsToEmit.map { snapshot in
      snapshot.toTorrent(
        cachedTrackers: cache.trackersByHash[snapshot.hash]?.snapshotTrackers(
          forRules: preservePrimaryTracker),
        preservePrimaryTracker: preservePrimaryTracker,
        properties: cache.propertiesByHash[snapshot.hash],
        inferredPrivate: cache.inferredPrivateByHash[snapshot.hash]
      )
    }
    var response = TorrentDeltaResponse(
      torrents: torrents,
      removedIDs: pending.removedIDs,
      hasUnresolvedIdentityChanges: false,
      sessionStats: pending.sessionStats
    )
    response.rateAvailability = pending.rateAvailability
    return response
  }
}
