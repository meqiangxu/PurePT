import Foundation

extension QBittorrentBackend {
  // MARK: - Chunked Queries & Share-Limit Snapshots

  // Fleet, inspector and list reads can see changes without advancing the sync cache.
  func decodeTorrentInfo(from data: Data) throws -> [QBittorrentTorrentPatch] {
    let patches = try decodeJSON([QBittorrentTorrentPatch].self, from: data)
    for patch in patches { observeShareLimits(patch) }
    return patches
  }

  func observeShareLimits(_ patch: QBittorrentTorrentPatch, fallbackHash: String? = nil) {
    if patch.shareLimitAction != nil { cache.hasReportedShareLimitAction = true }
    guard !cache.pendingShareLimits.isEmpty else { return }
    let hash = TorrentID.normalize(patch.hash ?? fallbackHash ?? patch.infohashV1 ?? "")
    guard cache.pendingShareLimits[hash] != nil else { return }
    if var snapshot = cache.torrentsByHash[hash] {
      snapshot.apply(patch)
      observeShareLimits(snapshot)
    } else {
      observeShareLimits(QBittorrentTorrentSnapshot(hash: hash, patch: patch))
    }
  }

  func observeShareLimits(_ snapshot: QBittorrentTorrentSnapshot) {
    if snapshot.shareLimitAction != nil { cache.hasReportedShareLimitAction = true }
    guard let pending = cache.pendingShareLimits[snapshot.hash] else { return }
    let limits = ShareLimitKey.from(snapshot)
    if let previous = pending.observed, previous != limits {
      cache.pendingShareLimits.removeValue(forKey: snapshot.hash)
    } else {
      cache.pendingShareLimits[snapshot.hash]?.observed = limits
    }
  }

  func validateShareLimits(
    _ ids: [TorrentID],
    operation: UUID,
    refreshed: [String: ShareLimitKey]? = nil,
    reset: UInt64
  ) throws {
    guard reset == cache.cacheResetGeneration else { throw TransmissionRPCError.profileChanged }
    for id in ids {
      guard let pending = cache.pendingShareLimits[id.rawValue], pending.id == operation,
        refreshed == nil || pending.observed == nil || pending.observed == refreshed?[id.rawValue],
        refreshed == nil || !cache.hasReportedShareLimitAction
          || refreshed?[id.rawValue]?.shareLimitAction != nil
      else {
        throw TransmissionRPCError.rpcError(
          result: L10n.string("Share limits changed during the update. Please try again.")
        )
      }
    }
  }

  func shareLimitSnapshots(
    ids: [TorrentID], requiresAction: Bool
  ) async throws -> [String: QBittorrentTorrentSnapshot] {
    let reset = cache.cacheResetGeneration
    var seen = Set<TorrentID>()
    let uniqueIDs = ids.filter { seen.insert($0).inserted }
    var snapshots: [String: QBittorrentTorrentSnapshot] = [:]
    var uncached: [String] = []
    var cached: [String] = []
    for id in uniqueIDs {
      if let snapshot = cache.torrentsByHash[id.rawValue] {
        snapshots[id.rawValue] = snapshot
        cached.append(id.rawValue)
      } else {
        uncached.append(id.rawValue)
      }
    }

    // Even a full sync can lag behind torrents/info after another client changes an
    // action. Refresh actions before writing limits, including potentially destructive ones.
    for (index, hashes) in [uncached, cached].enumerated() {
      if index == 1 && !requiresAction && !cache.hasReportedShareLimitAction
        && cachedWebAPIVersion != nil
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
        if patch.shareLimitAction != nil { cache.hasReportedShareLimitAction = true }
      }
    }

    if requiresAction || cache.hasReportedShareLimitAction,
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
  func fetchTorrentInfoPatches(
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
      if let expectedCacheResetGeneration,
        cache.cacheResetGeneration != expectedCacheResetGeneration
      {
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

  /// Fetches fresh `torrents/info` snapshots for `ids` without extra inspector requests.
  func fetchFreshTorrentsInfo(ids: [TorrentID]) async throws -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let patches = try await fetchTorrentInfoPatches(
      hashes: ids.map(\.rawValue),
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen,
      observeShareLimits: false
    )
    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    var seenHashes = Set<String>()
    var validatedPatches: [QBittorrentTorrentPatch] = []
    var results: [Torrent] = []
    validatedPatches.reserveCapacity(patches.count)
    results.reserveCapacity(patches.count)

    for patch in patches {
      let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      guard !hash.isEmpty else {
        throw TransmissionRPCError.decodingError("Incomplete torrent inventory")
      }
      guard seenHashes.insert(hash).inserted else {
        throw TransmissionRPCError.decodingError(
          L10n.string("The daemon returned duplicate task identifiers.")
        )
      }
      validatedPatches.append(patch)
      let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
      var torrent = snapshot.toTorrent()
      torrent.telemetry.labels = (patch.tags != nil)
      results.append(torrent)
    }
    for patch in validatedPatches {
      observeShareLimits(patch)
    }
    return results
  }

  /// Fetches fresh `torrents/info` label snapshots for `ids` without extra tracker requests.
  func fetchFreshTorrentsForLabels(ids: [TorrentID]) async throws -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let expectedSyncGen = cache.syncGeneration
    let patches = try await fetchTorrentInfoPatches(
      hashes: ids.map(\.rawValue),
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen,
      observeShareLimits: false
    )
    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    var patchCountsByHash: [String: Int] = [:]
    var results: [Torrent] = []
    results.reserveCapacity(patches.count)
    var entries: [(hash: String, rawTags: String?)] = []
    entries.reserveCapacity(patches.count)

    for patch in patches {
      let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      guard !hash.isEmpty else { continue }
      patchCountsByHash[hash, default: 0] += 1
      let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
      var torrent = snapshot.toTorrent()
      torrent.telemetry.labels = (patch.tags != nil)
      results.append(torrent)
      entries.append((hash: hash, rawTags: patch.tags))
    }

    if cache.syncGeneration == expectedSyncGen {
      for entry in entries where patchCountsByHash[entry.hash] == 1 {
        if let rawTags = entry.rawTags {
          cache.torrentsByHash[entry.hash]?.tags = rawTags
          cache.torrentsByHash[entry.hash]?.hasTags = true
        }
      }
    }
    return results
  }
}
