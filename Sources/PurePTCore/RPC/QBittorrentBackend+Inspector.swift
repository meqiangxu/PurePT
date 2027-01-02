import Foundation

extension QBittorrentBackend {
  // MARK: - File Lists, Tracker Probes & Inspector Queries

  /// Fetches lightweight file lists for collision checks using bounded concurrency.
  public func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    guard !ids.isEmpty else { return [:] }
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration

    var seen = Set<TorrentID>()
    let uniqueIDs = ids.filter { seen.insert($0).inserted }

    // Track missing mappings per scan so removing a torrent invalidates all pending writes.
    let scanID = UUID()
    cache.pendingFileIndexScans[scanID] = Set(
      uniqueIDs.map(\.rawValue).filter { cache.fileIndicesByHash[$0]?.isEmpty ?? true }
    )
    defer { cache.pendingFileIndexScans.removeValue(forKey: scanID) }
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
            cache.cacheResetGeneration == expectedResetGen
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
            cache.cacheResetGeneration == expectedResetGen
          else {
            group.cancelAll()
            throw TransmissionRPCError.profileChanged
          }
          entries[entry.id] = entry.files
          // A later sibling failure invalidates the collision report, but this hash's
          // wire indices are already known. Preserve any newer inspector mapping.
          let hash = entry.id.rawValue
          if !entry.indices.isEmpty,
            cache.pendingFileIndexScans[scanID]?.contains(hash) == true,
            cache.fileIndicesByHash[hash]?.isEmpty ?? true
          {
            cache.fileIndicesByHash[hash] = entry.indices
          }
          _ = try enqueueNext()
        }
        return entries
      }
    } catch is CancellationError {
      if Task.isCancelled {
        throw CancellationError()
      }
      if profileEpoch != expectedEpoch || cache.cacheResetGeneration != expectedResetGen {
        throw TransmissionRPCError.profileChanged
      }
      throw CancellationError()
    } catch {
      if profileEpoch != expectedEpoch || cache.cacheResetGeneration != expectedResetGen {
        throw TransmissionRPCError.profileChanged
      }
      throw error
    }

    try Task.checkCancellation()
    guard
      profileEpoch == expectedEpoch,
      cache.cacheResetGeneration == expectedResetGen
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
      cache.cacheResetGeneration == expectedResetGen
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
      cache.cacheResetGeneration == expectedResetGen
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

  private enum TrackerProbeOutcome: Sendable {
    case completed
    case failed
    case cancelled
    case profileChanged
  }

  @discardableResult
  func probeTrackersForSnapshots(
    _ snapshots: [QBittorrentTorrentSnapshot],
    now: Date,
    expectedEpoch: UInt64,
    expectedResetGen: UInt64,
    resolveTrackers: Bool = false,
    inspectAllErrors: Bool = false
  ) async -> (probed: Set<String>, incomplete: Bool) {
    // A full Errors view needs secondary failures on the first sync. The task
    // group still bounds concurrency; periodic polls retain the usual budget.
    let limit = inspectAllErrors ? snapshots.count : Self.maxTrackerProbesPerSync
    var expectedTrackers: [String: QBittorrentTorrentSnapshot] = [:]
    var candidates: [String] = []
    var retries: [(hash: String, lastProbe: Date)] = []
    candidates.reserveCapacity(min(snapshots.count, Self.maxTrackerProbesPerSync))
    var seen = Set<String>()

    for snapshot in snapshots {
      guard
        !Task.isCancelled,
        profileEpoch == expectedEpoch,
        cache.cacheResetGeneration == expectedResetGen,
        candidates.count < limit
      else {
        break
      }
      let needsErrorProbe =
        QBittorrentTorrentSnapshot.mapStatus(snapshot.state) != .stopped
        && snapshot.tracker.isEmpty && snapshot.trackersCount > 0
      let needsRuleProbe =
        resolveTrackers && (snapshot.tracker.isEmpty || snapshot.trackersCount != 1)
      let needsFullProbe =
        inspectAllErrors
        && (!snapshot.hasTrackersCount || snapshot.trackersCount > 1
          || (snapshot.trackersCount == 1 && snapshot.tracker.isEmpty))
      guard !snapshot.hash.isEmpty, needsErrorProbe || needsRuleProbe || needsFullProbe,
        seen.insert(snapshot.hash).inserted
      else { continue }

      if !inspectAllErrors, let entry = cache.trackersByHash[snapshot.hash],
        !entry.healthInvalidated,
        now.timeIntervalSince(entry.fetchedAt) < Self.trackerCacheTTL
      {
        continue
      }
      if !inspectAllErrors, let lastProbe = cache.trackerErrorProbeLastAttempt[snapshot.hash] {
        guard now.timeIntervalSince(lastProbe) >= Self.trackerErrorProbeCooldown else { continue }
        if resolveTrackers {
          retries.append((snapshot.hash, lastProbe))
          continue
        }
      }
      // Older servers omit the count. Only validate counts from this exact full sync.
      if inspectAllErrors && snapshot.hasTrackersCount {
        expectedTrackers[snapshot.hash] = snapshot
      }
      candidates.append(snapshot.hash)
    }
    // Give uninspected rows priority even when a large library takes longer than the TTL.
    let available = limit - candidates.count
    if available > 0 && !retries.isEmpty {
      retries.sort { $0.lastProbe < $1.lastProbe }
      candidates += retries.prefix(available).map(\.hash)
    }

    guard !candidates.isEmpty,
      !Task.isCancelled,
      profileEpoch == expectedEpoch,
      cache.cacheResetGeneration == expectedResetGen
    else {
      return ([], false)
    }

    let probeOperationID = UUID()
    cache.pendingFileIndexScans[probeOperationID] = Set(candidates)
    defer { cache.pendingFileIndexScans.removeValue(forKey: probeOperationID) }

    var completed = 0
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
            cache.cacheResetGeneration == expectedResetGen
          else {
            aborted = true
            return false
          }
          guard cache.pendingFileIndexScans[probeOperationID]?.contains(hash) == true else {
            continue
          }
          if !inspectAllErrors, let lastProbe = cache.trackerErrorProbeLastAttempt[hash],
            now.timeIntervalSince(lastProbe) < Self.trackerErrorProbeCooldown
          {
            continue
          }
          cache.trackerErrorProbeLastAttempt[hash] = now
          let expected = expectedTrackers[hash]
          group.addTask {
            do {
              try Task.checkCancellation()
              _ = try await self.resolveTrackers(
                for: hash,
                forceRefresh: true,
                expectedEpoch: expectedEpoch,
                expectedResetGen: expectedResetGen,
                operationID: probeOperationID,
                validateAgainst: expected
              )
              return (hash: hash, outcome: .completed)
            } catch is CancellationError {
              return (hash: hash, outcome: .cancelled)
            } catch TransmissionRPCError.profileChanged {
              return (hash: hash, outcome: .profileChanged)
            } catch {
              return (hash: hash, outcome: .failed)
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
            && cache.cacheResetGeneration == expectedResetGen
            && cache.trackerErrorProbeLastAttempt[result.hash] == now
          {
            cache.trackerErrorProbeLastAttempt.removeValue(forKey: result.hash)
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
          completed += 1
        case .failed:
          break
        }

        if Task.isCancelled
          || profileEpoch != expectedEpoch
          || cache.cacheResetGeneration != expectedResetGen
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
    return (Set(candidates), inspectAllErrors && completed != candidates.count)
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
    var didResolveTrackers = false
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
    operationID: UUID,
    expectedTrackerSnapshot: QBittorrentTorrentSnapshot? = nil
  ) async throws -> InspectorWorkResult {
    func checkSession() throws {
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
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
        operationID: operationID,
        validateAgainst: expectedTrackerSnapshot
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
      let shouldPopulateFiles = includeFiles || includeFileStats
      var files: [TorrentFile] = []
      var fileStats: [TorrentFileStat] = []
      if shouldPopulateFiles { files.reserveCapacity(sortedDTOs.count) }
      if includeFileStats { fileStats.reserveCapacity(sortedDTOs.count) }
      for dto in sortedDTOs {
        let (file, stat) = dto.toFileAndStat()
        if shouldPopulateFiles { files.append(file) }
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

  func fetchInspectorTorrents(
    ids: [TorrentID],
    includeFiles: Bool,
    includeFileStats: Bool,
    includePeers: Bool,
    includePieces: Bool,
    forceRefresh: Bool = false,
    requireCompleteTrackers: Bool = false
  ) async throws -> TorrentDeltaResponse {
    guard !ids.isEmpty else {
      return TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    let mustRefresh = forceRefresh || requireCompleteTrackers

    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let expectedSyncGen = cache.syncGeneration

    let operationID = UUID()
    cache.pendingFileIndexScans[operationID] = Set(ids.map(\.rawValue))
    defer { cache.pendingFileIndexScans.removeValue(forKey: operationID) }

    func requireSameSession() throws {
      try Task.checkCancellation()
      guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
    }

    func canWriteCache(for hash: String) -> Bool {
      profileEpoch == expectedEpoch
        && cache.cacheResetGeneration == expectedResetGen
        && cache.syncGeneration == expectedSyncGen
        && cache.pendingFileIndexScans[operationID]?.contains(hash) == true
    }

    var localSnapshotsByHash: [String: QBittorrentTorrentSnapshot] = [:]
    let missingHashes = ids.map(\.rawValue).filter {
      mustRefresh || cache.torrentsByHash[$0] == nil
    }
    if !missingHashes.isEmpty {
      let patches = try await fetchTorrentInfoPatches(
        hashes: missingHashes,
        expectedEpoch: expectedEpoch,
        expectedCacheResetGeneration: expectedResetGen
      )
      try requireSameSession()
      for patch in patches {
        let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
        guard !hash.isEmpty else {
          if mustRefresh {
            throw TransmissionRPCError.decodingError("Incomplete torrent inventory")
          }
          continue
        }
        if mustRefresh, localSnapshotsByHash[hash] != nil {
          throw TransmissionRPCError.decodingError(
            L10n.string("The daemon returned duplicate task identifiers.")
          )
        }
        localSnapshotsByHash[hash] = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
      }
      for (hash, snapshot) in localSnapshotsByHash where canWriteCache(for: hash) {
        cache.upsertTorrent(snapshot)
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
        cache.pendingFileIndexScans[operationID]?.contains(hash) == true,
        let snapshot = mustRefresh
          ? localSnapshotsByHash[hash] : (cache.torrentsByHash[hash] ?? localSnapshotsByHash[hash])
      else { continue }

      let cachedProperties = mustRefresh ? nil : cache.propertiesByHash[hash]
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
      let trackerSnapshotsByHash =
        requireCompleteTrackers ? partialResultsByHash.mapValues(\.snapshot) : [:]
      do {
        try await withThrowingTaskGroup(of: InspectorWorkResult.self) { group in
          var iterator = workItems.makeIterator()

          func enqueueNext() throws -> Bool {
            while let item = iterator.next() {
              try requireSameSession()
              guard cache.pendingFileIndexScans[operationID]?.contains(item.hash) == true else {
                continue
              }
              let expectedTrackerSnapshot = trackerSnapshotsByHash[item.hash]
              group.addTask {
                try await self.executeInspectorWorkItem(
                  item,
                  includeFiles: includeFiles,
                  includeFileStats: includeFileStats,
                  expectedEpoch: expectedEpoch,
                  expectedResetGen: expectedResetGen,
                  expectedSyncGen: expectedSyncGen,
                  operationID: operationID,
                  expectedTrackerSnapshot: expectedTrackerSnapshot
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
              if cache.pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.trackers = trackers
                partialResultsByHash[hash]?.didResolveTrackers = true
                partialResultsByHash[hash]?.inferredPrivate = inferredPrivate
              }
            case .properties(let hash, let decoded):
              if canWriteCache(for: hash) {
                cache.propertiesByHash[hash] = decoded
              }
              if cache.pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.properties = decoded
              }
            case .files(let hash, let indices, let files, let fileStats):
              if canWriteCache(for: hash) {
                cache.fileIndicesByHash[hash] = indices
              }
              if cache.pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.files = files
                partialResultsByHash[hash]?.fileStats = fileStats
              }
            case .peers(let hash, let peers):
              if cache.pendingFileIndexScans[operationID]?.contains(hash) == true {
                partialResultsByHash[hash]?.peers = peers
              }
            case .pieceStates(let hash, let piecesBase64):
              if cache.pendingFileIndexScans[operationID]?.contains(hash) == true {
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
        if profileEpoch != expectedEpoch || cache.cacheResetGeneration != expectedResetGen {
          throw TransmissionRPCError.profileChanged
        }
        throw CancellationError()
      } catch {
        if profileEpoch != expectedEpoch || cache.cacheResetGeneration != expectedResetGen {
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
      guard cache.pendingFileIndexScans[operationID]?.contains(hash) == true,
        let partial = partialResultsByHash[hash]
      else { continue }
      let latestSnapshot =
        mustRefresh ? partial.snapshot : (cache.torrentsByHash[hash] ?? partial.snapshot)
      if requireCompleteTrackers {
        guard partial.didResolveTrackers,
          Self.isTrackerListComplete(partial.trackers, for: latestSnapshot)
        else {
          throw TransmissionRPCError.decodingError(L10n.string("Tracker list is incomplete."))
        }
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

  func resolveTrackers(
    for hash: String,
    forceRefresh: Bool = false,
    expectedEpoch: UInt64? = nil,
    expectedResetGen: UInt64? = nil,
    expectedSyncGen: UInt64? = nil,
    operationID: UUID? = nil,
    validateAgainst: QBittorrentTorrentSnapshot? = nil
  ) async throws -> (trackers: [TrackerStat], inferredPrivate: Bool?) {
    let now = Date()
    if !forceRefresh,
      let cached = cache.trackersByHash[hash], !cached.healthInvalidated,
      now.timeIntervalSince(cached.fetchedAt) < Self.trackerCacheTTL
    {
      return (cached.trackers, cache.inferredPrivateByHash[hash])
    }
    let targetEpoch = expectedEpoch ?? profileEpoch
    let targetResetGen = expectedResetGen ?? cache.cacheResetGeneration
    guard profileEpoch == targetEpoch && cache.cacheResetGeneration == targetResetGen else {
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
    guard profileEpoch == targetEpoch && cache.cacheResetGeneration == targetResetGen else {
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
    if let validateAgainst, !Self.isTrackerListComplete(realTrackers, for: validateAgainst) {
      throw TransmissionRPCError.decodingError(L10n.string("Tracker list is incomplete."))
    }
    let isOperationActive: Bool
    if let operationID {
      isOperationActive = cache.pendingFileIndexScans[operationID]?.contains(hash) == true
    } else {
      isOperationActive = true
    }
    if (expectedSyncGen == nil || cache.syncGeneration == expectedSyncGen) && isOperationActive {
      if let inferredPrivate {
        cache.inferredPrivateByHash[hash] = inferredPrivate
      } else {
        cache.inferredPrivateByHash.removeValue(forKey: hash)
      }
      cache.trackersByHash[hash] = CachedTrackersEntry(trackers: realTrackers, fetchedAt: now)
    }
    return (realTrackers, inferredPrivate)
  }

  func resolveTrackerURL(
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

  static func validateNonNegativeFileIndices(_ indices: [Int]) throws -> [Int] {
    for index in indices where index < 0 {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be negative."))
    }
    return Array(Set(indices)).sorted()
  }

  static func sortFileDTOs(_ dtos: [QBittorrentFileDTO]) -> [QBittorrentFileDTO] {
    dtos.enumerated()
      .sorted { lhs, rhs in
        let lIdx = lhs.element.index ?? lhs.offset
        let rIdx = rhs.element.index ?? rhs.offset
        if lIdx != rIdx { return lIdx < rIdx }
        return lhs.offset < rhs.offset
      }
      .map(\.element)
  }

  static func extractFileIndices(from sortedDTOs: [QBittorrentFileDTO]) -> [Int] {
    sortedDTOs.enumerated().map { idx, dto in dto.index ?? idx }
  }

  func mapFileIndices(_ positions: [Int], for hash: String) -> [Int] {
    guard let cached = cache.fileIndicesByHash[hash] else { return positions }
    return positions.map { pos in
      pos < cached.count ? cached[pos] : pos
    }
  }

  enum FileMappingError: LocalizedError, Equatable, Sendable {
    case emptyDaemonFileList
    case invalidDaemonFileIDs
    case unknownMetainfoFileIndex(Int)
    case ambiguousFileMapping(String)

    var errorDescription: String? {
      switch self {
      case .emptyDaemonFileList:
        return L10n.string("The daemon returned an empty file list.")
      case .invalidDaemonFileIDs:
        return L10n.string("The daemon returned invalid or duplicate file IDs.")
      case .unknownMetainfoFileIndex(let index):
        return L10n.format("File index %lld was not found in the torrent metadata.", index)
      case .ambiguousFileMapping(let fileName):
        return L10n.format(
          "Could not uniquely match \"%@\" to a daemon file.",
          SensitiveTextRedactor.redactSensitiveText(fileName)
        )
      }
    }
  }

  static func normalizeTorrentFilePath(_ rawPath: String) -> String {
    rawPath
      .replacingOccurrences(of: "\\", with: "/")
      .split(separator: "/", omittingEmptySubsequences: true)
      .filter { $0 != "." }
      .joined(separator: "/")
  }

  static func mapParsedUnwantedFileIDs(
    metadata: TorrentFileMetadata,
    unwantedIndices: [Int],
    daemonFiles: [QBittorrentFileDTO]
  ) throws -> [Int] {
    guard !unwantedIndices.isEmpty else { return [] }
    guard !daemonFiles.isEmpty else { throw FileMappingError.emptyDaemonFileList }

    let filesByIndex = Dictionary(
      metadata.files.map { ($0.index, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var unwantedFiles: [TorrentParsedFile] = []
    unwantedFiles.reserveCapacity(unwantedIndices.count)
    for index in unwantedIndices {
      guard let file = filesByIndex[index] else {
        throw FileMappingError.unknownMetainfoFileIndex(index)
      }
      if !file.isPadding {
        unwantedFiles.append(file)
      }
    }
    guard !unwantedFiles.isEmpty else { return [] }

    let sortedDTOs = sortFileDTOs(daemonFiles)
    var wireIDs: [Int] = []
    wireIDs.reserveCapacity(sortedDTOs.count)
    var seenWireIDs = Set<Int>()
    for (offset, dto) in sortedDTOs.enumerated() {
      let wireID = dto.index ?? offset
      guard wireID >= 0, seenWireIDs.insert(wireID).inserted else {
        throw FileMappingError.invalidDaemonFileIDs
      }
      wireIDs.append(wireID)
    }

    let normalizedDaemonPaths = sortedDTOs.map { normalizeTorrentFilePath($0.name) }
    let rootPrefix = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedRoot = normalizeTorrentFilePath(rootPrefix)
    // A v2 file tree can be exposed verbatim or under the torrent name. Validate one
    // layout for the entire list: a nested path can also name a different top-level file.
    if metadata.filePathsIncludeRoot {
      let payload = metadata.files.filter { !$0.isPadding }
      let candidates = payload.count == sortedDTOs.count ? payload : metadata.files
      if candidates.count == sortedDTOs.count,
        Set(normalizedDaemonPaths).count == sortedDTOs.count
      {
        let offsets = Dictionary(
          uniqueKeysWithValues: normalizedDaemonPaths.enumerated().map { ($0.element, $0.offset) })
        for prefix in ["", normalizedRoot + "/"] {
          var mapping: [Int: Int] = [:]
          var claimed = Set<Int>()
          for file in candidates {
            let path = prefix + normalizeTorrentFilePath(file.relativePath)
            guard let offset = offsets[path], sortedDTOs[offset].size == file.length,
              claimed.insert(offset).inserted
            else { break }
            mapping[file.index] = wireIDs[offset]
          }
          if mapping.count == candidates.count {
            return Array(Set(unwantedFiles.compactMap { mapping[$0.index] })).sorted()
          }
        }
      }
      throw FileMappingError.ambiguousFileMapping(unwantedFiles[0].relativePath)
    }

    let includeRoot =
      !normalizedRoot.isEmpty
      && normalizedDaemonPaths.allSatisfy { $0.hasPrefix(normalizedRoot + "/") }

    func expectedPath(for file: TorrentParsedFile) -> String {
      if includeRoot {
        return normalizeTorrentFilePath(
          ([normalizedRoot] + file.pathComponents).joined(separator: "/")
        )
      }
      return normalizeTorrentFilePath(file.pathComponents.joined(separator: "/"))
    }

    func matches(parsed: TorrentParsedFile, daemonOffset: Int) -> Bool {
      let dto = sortedDTOs[daemonOffset]
      guard dto.size >= 0, dto.size == max(0, parsed.length) else { return false }
      return expectedPath(for: parsed) == normalizedDaemonPaths[daemonOffset]
    }

    func exactSequenceMapping(for candidates: [TorrentParsedFile]) -> [Int: Int]? {
      guard candidates.count == sortedDTOs.count else { return nil }
      var map: [Int: Int] = [:]
      map.reserveCapacity(candidates.count)
      for (offset, file) in candidates.enumerated() {
        guard matches(parsed: file, daemonOffset: offset) else { return nil }
        map[file.index] = wireIDs[offset]
      }
      return map
    }

    let payloadFiles = metadata.files.filter { !$0.isPadding }
    if let fullMap = exactSequenceMapping(for: payloadFiles)
      ?? exactSequenceMapping(for: metadata.files)
    {
      return Array(Set(unwantedFiles.compactMap { fullMap[$0.index] })).sorted()
    }

    var mapped: [Int] = []
    mapped.reserveCapacity(unwantedFiles.count)
    for file in unwantedFiles {
      let matchingOffsets = sortedDTOs.indices.filter { matches(parsed: file, daemonOffset: $0) }
      guard matchingOffsets.count == 1, let offset = matchingOffsets.first else {
        throw FileMappingError.ambiguousFileMapping(file.relativePath)
      }
      let claimingPayloadFiles = payloadFiles.filter { matches(parsed: $0, daemonOffset: offset) }
      guard claimingPayloadFiles.count == 1 else {
        throw FileMappingError.ambiguousFileMapping(file.relativePath)
      }
      mapped.append(wireIDs[offset])
    }
    return Array(Set(mapped)).sorted()
  }

  /// Requests raw torrent metainfo bytes from qBittorrent without mutating daemon state.
  public func exportTorrentFile(
    id: TorrentID,
    timeout: TimeInterval = 15,
    expectedEpoch: UInt64? = nil
  ) async throws -> TorrentExportResult {
    guard id.isCanonicalInfoHash else {
      return .conflict(
        reason: L10n.string("Torrent identifier is not a canonical infohash.")
      )
    }
    do {
      let response = try await requestResponse(
        endpoint: "torrents/export",
        method: "GET",
        queryItems: [URLQueryItem(name: "hash", value: id.rawValue)],
        timeout: timeout,
        expectedEpoch: expectedEpoch
      )
      guard !response.data.isEmpty else {
        return .unavailable(reason: L10n.string("Backend returned an empty torrent export."))
      }
      return .exported(data: response.data, contentType: response.contentType)
    } catch is CancellationError {
      throw CancellationError()
    } catch TransmissionRPCError.profileChanged {
      throw TransmissionRPCError.profileChanged
    } catch TransmissionRPCError.unauthorized, TransmissionRPCError.forbidden {
      return .denied(
        reason: L10n.string("qBittorrent denied permission to export this torrent file.")
      )
    } catch TransmissionRPCError.httpError(let statusCode, let message) {
      let safeDetail = SensitiveTextRedactor.redactSensitiveText(message ?? "")
      switch statusCode {
      case 404:
        return .missing(
          reason: L10n.string("qBittorrent could not find the original torrent file.")
        )
      case 409:
        let detail = safeDetail.isEmpty ? "Conflict" : safeDetail
        return .conflict(
          reason: L10n.format("qBittorrent reported a conflict exporting metadata: %@", detail)
        )
      case 405, 415, 501:
        return .unsupported(
          reason: L10n.string("This qBittorrent version does not support torrent export.")
        )
      default:
        let detail =
          safeDetail.isEmpty ? "HTTP \(statusCode)" : "HTTP \(statusCode): \(safeDetail)"
        return .unavailable(
          reason: L10n.format("qBittorrent torrent export failed (%@).", detail)
        )
      }
    } catch {
      return .unavailable(
        reason: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }
}
