import Foundation

/// Error thrown when an upload succeeded paused but post-add setup or start was blocked.
public struct PostAddOperationBlockedError: LocalizedError, Equatable, Sendable {
  /// Identifier of the torrent already created in a paused state on the daemon.
  public let torrentID: TorrentID
  /// Redacted display name of the added torrent.
  public let name: String
  /// True when requested unwanted file selections were applied before blocking.
  public let fileSelectionApplied: Bool
  /// Redacted detail describing why the post-add step was blocked.
  public let detail: String

  /// Creates a post-add blocked error preserving the added torrent identifier.
  public init(
    torrentID: TorrentID,
    name: String,
    fileSelectionApplied: Bool,
    detail: String
  ) {
    self.torrentID = torrentID
    self.name = SensitiveTextRedactor.redactSensitiveText(name)
    self.fileSelectionApplied = fileSelectionApplied
    self.detail = SensitiveTextRedactor.redactSensitiveText(detail)
  }

  /// Localized, passkey-redacted description of the post-add interruption.
  public var errorDescription: String? {
    if fileSelectionApplied {
      return L10n.format(
        "Added paused with your selected files and priorities, but starting failed: %@",
        detail
      )
    }
    return L10n.format(
      "Added \"%@\" stopped, but could not apply file selection: %@. "
        + "Review the torrent's files before starting it.",
      name,
      detail
    )
  }
}

extension QBittorrentBackend {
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
    try await addTorrent(
      metainfoBase64: metainfoBase64,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      category: nil,
      autoManaged: nil,
      filesUnwanted: filesUnwanted,
      canSubmit: canSubmit
    )
  }

  /// Adds a torrent from base64-encoded `.torrent` metainfo with optional category & autoTMM.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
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
    let normalizedCategory = TorrentCategoryUtility.normalizeName(category)
    let normalizedUnwanted = try Self.validateNonNegativeFileIndices(filesUnwanted)
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)

    let needsFileSelection: Bool
    if normalizedUnwanted.isEmpty {
      needsFileSelection = false
    } else if let metadata, !metadata.files.isEmpty {
      let filesByIndex = Dictionary(
        metadata.files.map { ($0.index, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      var hasUnwantedPayload = false
      for index in normalizedUnwanted {
        guard let file = filesByIndex[index] else {
          throw TransmissionRPCError.invalidArgument(
            L10n.format("File index %lld was not found in the torrent metadata.", index)
          )
        }
        if !file.isPadding {
          hasUnwantedPayload = true
        }
      }
      needsFileSelection = hasUnwantedPayload
    } else {
      needsFileSelection = true
    }

    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    try await refreshVersionsIfNeeded(expectedEpoch: expectedEpoch)
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let effectivePaused = needsFileSelection ? true : paused
    var fields = pauseFieldsForAddTorrent(paused: effectivePaused)
    if let trimmedDir, !trimmedDir.isEmpty {
      fields.append(("savepath", trimmedDir))
      fields.append(("autoTMM", autoManaged == true ? "true" : "false"))
    } else if let autoManaged {
      fields.append(("autoTMM", autoManaged ? "true" : "false"))
    }
    if let normalizedCategory {
      fields.append(("category", normalizedCategory))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let hash = metadata?.infoHash?.lowercased() ?? ""
    let canonicalID =
      TorrentID(validating: hash)
      ?? .fallback(
        transmissionID: QBittorrentTorrentSnapshot.nonTrappingFallbackID(for: metainfoBase64)
      )
    let displayName = SensitiveTextRedactor.redactSensitiveText(metadata?.name ?? "Torrent")

    let responseData: Data
    do {
      responseData = try await postMultipartTorrent(
        torrentData: torrentData,
        fields: fields,
        canSubmit: canSubmit,
        expectedEpoch: expectedEpoch
      )
    } catch let conflictError as TransmissionRPCError {
      if case .httpError(statusCode: 409, message: _) = conflictError,
        let duplicate = try await confirmDuplicateTorrentIfPresent(
          expectedHash: hash, alternate: metadata?.hybridInfoHashV2,
          fallbackID: canonicalID,
          fallbackName: displayName,
          expectedEpoch: expectedEpoch
        )
      {
        return duplicate
      }
      throw conflictError
    }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let body =
      String(data: responseData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.rpcError(result: "Fails.")
    }

    var effectiveTargetID = canonicalID
    if needsFileSelection {
      guard let metadata, !hash.isEmpty else {
        throw TransmissionRPCError.addedTorrentFileSelectionFailed(
          name: displayName,
          detail: L10n.string("Could not parse torrent metadata to map file selections.")
        )
      }
      effectiveTargetID = try await applyUnwantedFilesForAddedTorrent(
        canonicalID: canonicalID,
        hash: hash,
        displayName: displayName,
        metadata: metadata,
        unwantedIndices: normalizedUnwanted,
        expectedEpoch: expectedEpoch
      )
      guard profileEpoch == expectedEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if !paused {
        do {
          try await performStartOrStop(
            ids: [effectiveTargetID],
            isStart: true,
            expectedEpoch: expectedEpoch
          )
        } catch TransmissionRPCError.profileChanged
          where profileEpoch == expectedEpoch && BackendProfileBinding.submissionAllowed != nil
        {
          throw PostAddOperationBlockedError(
            torrentID: effectiveTargetID,
            name: displayName,
            fileSelectionApplied: true,
            detail: L10n.string("Server profile changed while the RPC request was in flight.")
          )
        }
      }
    }

    return AddTorrentResult(
      id: effectiveTargetID,
      transmissionID: 0,
      name: displayName,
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
    try await addTorrent(
      filenameOrMagnet: filenameOrMagnet,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      category: nil,
      autoManaged: nil,
      canSubmit: canSubmit
    )
  }

  /// Adds a torrent from a magnet URI or URL via `torrents/add` with optional category & autoTMM.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck? = nil
  ) async throws -> AddTorrentResult {
    let trimmed = filenameOrMagnet.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Torrent URL or magnet cannot be empty."))
    }

    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let normalizedCategory = TorrentCategoryUtility.normalizeName(category)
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
      fields.append(("autoTMM", autoManaged == true ? "true" : "false"))
    } else if let autoManaged {
      fields.append(("autoTMM", autoManaged ? "true" : "false"))
    }
    if let normalizedCategory {
      fields.append(("category", normalizedCategory))
    }
    if !normalizedLabels.isEmpty {
      fields.append(("tags", normalizedLabels.joined(separator: ",")))
    }

    let isSingleSource = !trimmed.contains(where: \.isNewline)
    let parsedMagnet = isSingleSource ? MagnetLinkParser.parseIdentities(trimmed) : nil
    let hash = parsedMagnet?.infoHash ?? ""
    let canonicalID =
      TorrentID(validating: hash)
      ?? .fallback(
        transmissionID: QBittorrentTorrentSnapshot.nonTrappingFallbackID(for: trimmed)
      )
    let displayName = SensitiveTextRedactor.redactTorrentSourceName(
      parsedMagnet?.name ?? trimmed,
      matchesSource: trimmed
    )

    let responseData: Data
    do {
      responseData = try await postForm(
        endpoint: "torrents/add",
        fields: fields,
        canSubmit: canSubmit,
        expectedEpoch: expectedEpoch
      )
    } catch let conflictError as TransmissionRPCError {
      if case .httpError(statusCode: 409, message: _) = conflictError,
        let duplicate = try await confirmDuplicateTorrentIfPresent(
          expectedHash: hash, alternate: parsedMagnet?.hybridInfoHashV2,
          fallbackID: canonicalID,
          fallbackName: displayName,
          expectedEpoch: expectedEpoch
        )
      {
        return duplicate
      }
      throw conflictError
    }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let body =
      String(data: responseData, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.rpcError(result: "Fails.")
    }

    return AddTorrentResult(
      id: canonicalID,
      transmissionID: 0,
      name: displayName,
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
      cache.trackersByHash.removeValue(forKey: id.rawValue)
      cache.trackerErrorProbeLastAttempt.removeValue(forKey: id.rawValue)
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
      cache.evict(hash: id.rawValue)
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
    let expectedResetGen = cache.cacheResetGeneration
    if cache.fileIndicesByHash[hash] == nil {
      do {
        let filesData = try await requestData(
          endpoint: "torrents/files",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)],
          expectedEpoch: targetEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
        try Task.checkCancellation()
        guard profileEpoch == targetEpoch && cache.cacheResetGeneration == expectedResetGen else {
          throw TransmissionRPCError.profileChanged
        }
        let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
        if !dtos.isEmpty {
          let sortedDTOs = Self.sortFileDTOs(dtos)
          cache.fileIndicesByHash[hash] = Self.extractFileIndices(from: sortedDTOs)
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
    guard profileEpoch == targetEpoch && cache.cacheResetGeneration == expectedResetGen else {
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

  enum ImportInventoryResult: Sendable {
    case clear(torrents: [Torrent])
    case matched(torrents: [Torrent], match: Torrent, matchedHash: String)
    case ambiguous(reason: String)
  }

  private static func nonEmptyNormalizedHash(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let normalized = TorrentID.normalize(raw)
    return normalized.isEmpty ? nil : normalized
  }

  // Keep the v2 hash until after matching. The ordinary Torrent model only carries
  // the daemon key, which can be truncated even when infohash_v2 is available.
  func fetchImportInventory(
    matching hash: String,
    alternate: String? = nil,
    timeout: TimeInterval = 10
  ) async throws -> ImportInventoryResult {
    try validateBoundProfile()
    let epoch = profileEpoch
    let data = try await requestData(
      endpoint: "torrents/info",
      method: "GET",
      timeout: timeout,
      expectedEpoch: epoch
    )
    try Task.checkCancellation()
    guard epoch == profileEpoch else { throw TransmissionRPCError.profileChanged }
    let patches = try decodeTorrentInfo(from: data)
    let hashes = [hash, alternate].compactMap(Self.nonEmptyNormalizedHash)
    var matched: (torrent: Torrent, matchedHash: String)?
    var torrents: [Torrent] = []
    for patch in patches {
      let key =
        Self.nonEmptyNormalizedHash(patch.hash)
        ?? Self.nonEmptyNormalizedHash(patch.infohashV1)
        ?? Self.nonEmptyNormalizedHash(patch.infohashV2)
        ?? ""
      let torrent = QBittorrentTorrentSnapshot(hash: key, patch: patch).toTorrent()
      torrents.append(torrent)
      if let matchedHash = hashes.first(where: {
        Self.torrentPatch(patch, matchesExpectedInfoHash: $0)
      }) {
        matched = (torrent, matchedHash)
      } else if hashes.contains(where: {
        key == $0 || ($0.count == 64 && key == String($0.prefix(40)))
      }) {
        // An ambiguous wire ID must never authorize edits to a different transfer.
        return .ambiguous(reason: L10n.string("Import could not be submitted."))
      }
    }
    if let matched {
      return .matched(torrents: torrents, match: matched.torrent, matchedHash: matched.matchedHash)
    }
    return .clear(torrents: torrents)
  }

  func importInventory(
    matching hash: String, alternate: String? = nil
  ) async throws -> (torrents: [Torrent], match: Torrent?) {
    switch try await fetchImportInventory(matching: hash, alternate: alternate) {
    case .clear(let torrents):
      return (torrents, nil)
    case .matched(let torrents, let match, _):
      return (torrents, match)
    case .ambiguous(let reason):
      throw TransmissionRPCError.invalidArgument(reason)
    }
  }

  /// Verifies ownership before applying mobile file selection on qBittorrent 5.2 or later.
  ///
  /// The daemon can acknowledge two overlapping uploads of the same hash.
  func addForMobileSetup(
    metadata: TorrentFileMetadata,
    downloadDir: String?,
    labels: [String] = [],
    category: String? = nil,
    unwanted: [Int],
    canSubmit: @escaping TorrentAddCheck
  ) async throws -> AddTorrentResult? {
    let epoch = profileEpoch
    try await refreshVersionsIfNeeded(expectedEpoch: epoch)
    // Version discovery is best effort. Only known legacy servers can omit verification.
    let legacy =
      cachedAppVersion.flatMap(QBittorrentWebAPIVersion.init(parsing:))
      .map { $0 < QBittorrentWebAPIVersion(major: 5, minor: 2, patch: 0) }
      ?? (cachedWebAPIVersion.map { $0 < QBittorrentWebAPIVersion(major: 2, minor: 15, patch: 0) }
        ?? false)
    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let normalizedCategory = TorrentCategoryUtility.normalizeName(category)
    let autoManaged: Bool? = downloadDir != nil ? false : nil
    guard let hash = metadata.infoHash else { return nil }
    if legacy && metadata.hybridInfoHashV2 == nil {
      return try await addTorrent(
        metainfoBase64: metadata.metainfoBase64,
        downloadDir: downloadDir,
        paused: true,
        labels: normalizedLabels,
        category: normalizedCategory,
        autoManaged: autoManaged,
        filesUnwanted: unwanted,
        canSubmit: canSubmit
      )
    }

    let marker = legacy ? nil : "PurePT-" + UUID().uuidString
    let uploadLabels =
      marker.map { TorrentLabelUtility.normalizeList(normalizedLabels + [$0]) }
      ?? normalizedLabels
    let result = try await addTorrent(
      metainfoBase64: metadata.metainfoBase64,
      downloadDir: downloadDir,
      paused: true,
      labels: uploadLabels,
      category: normalizedCategory,
      autoManaged: autoManaged,
      filesUnwanted: [],
      canSubmit: canSubmit
    )
    guard !result.isDuplicate else { return result }

    var hashes = hash.count == 64 ? [hash, String(hash.prefix(40))] : [hash]
    if let v2 = metadata.hybridInfoHashV2 {
      hashes.append(contentsOf: [v2, String(v2.prefix(40))])
    }
    var match: QBittorrentTorrentPatch?
    do {
      for attempt in 0..<6 {
        if attempt > 0 { try await retrySleep(100_000_000) }
        let patches = try await fetchTorrentInfoPatches(
          hashes: hashes, expectedEpoch: epoch, observeShareLimits: false)
        match = patches.first { patch in
          Self.torrentPatch(patch, matchesExpectedInfoHash: hash)
            || metadata.hybridInfoHashV2.map {
              Self.torrentPatch(patch, matchesExpectedInfoHash: $0)
            } == true
        }
        if match != nil { break }
      }
    } catch {
      // The upload was acknowledged. Stop here if we cannot prove ownership.
    }

    // Remove only this upload's temporary tag. Never replace the server's other labels.
    if let marker {
      _ = try? await postForm(
        endpoint: "torrents/deleteTags", fields: [("tags", marker)], expectedEpoch: epoch)
    }
    guard let match, let id = TorrentID(validating: match.hash ?? "") else { return nil }
    if let marker {
      guard let tags = match.tags else { return nil }
      guard TorrentLabelUtility.parseInput(tags).contains(marker) else {
        return AddTorrentResult(
          id: id, transmissionID: 0, name: match.name ?? result.name,
          hashString: id.rawValue, isDuplicate: true)
      }
    }
    let ignored = Set(metadata.files.filter(\.isPadding).map(\.index))
    let excluded = unwanted.filter { !ignored.contains($0) }
    var target = id
    if !excluded.isEmpty {
      target = try await applyUnwantedFilesForAddedTorrent(
        canonicalID: id, hash: id.rawValue, displayName: result.name, metadata: metadata,
        unwantedIndices: excluded, expectedEpoch: epoch)
    }
    return AddTorrentResult(
      id: target, transmissionID: 0, name: result.name, hashString: target.rawValue,
      isDuplicate: false)
  }

  /// Applies download priorities for parsed metainfo file indices using path+size matching and
  /// bounded HTTP 404 retry when qBittorrent has not yet indexed `torrents/files`.
  func setParsedFilesPriority(
    torrentID: TorrentID,
    metadata: TorrentFileMetadata,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws -> TorrentID {
    guard priority != .low else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("qBittorrent does not support Low file priority.")
      )
    }
    let normalized = try Self.validateNonNegativeFileIndices(fileIndices)
    guard !normalized.isEmpty else { return torrentID }
    try Task.checkCancellation()
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let qbPriority = priority == .high ? "6" : "1"

    var attempt = 0
    while true {
      guard profileEpoch == expectedEpoch, cache.cacheResetGeneration == expectedResetGen else {
        throw TransmissionRPCError.profileChanged
      }
      do {
        var target = torrentID
        if torrentID.rawValue.count == 64,
          let match = try await importInventory(matching: torrentID.rawValue).match
        {
          target = match.id
        }
        let hash = target.rawValue
        let filesData = try await requestData(
          endpoint: "torrents/files",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
        try Task.checkCancellation()
        guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen
        else {
          throw TransmissionRPCError.profileChanged
        }
        let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
        let mappedIDs = try Self.mapParsedUnwantedFileIDs(
          metadata: metadata,
          unwantedIndices: normalized,
          daemonFiles: dtos
        )
        guard !mappedIDs.isEmpty else {
          throw TransmissionRPCError.invalidArgument(
            L10n.string("No matching files found on qBittorrent for priority update.")
          )
        }
        let idList = mappedIDs.map(String.init).joined(separator: "|")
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
        return target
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
    let expectedResetGen = cache.cacheResetGeneration
    let expectedSyncGen = cache.syncGeneration
    let operationID = UUID()
    cache.pendingFileIndexScans[operationID] = [hash]
    defer { cache.pendingFileIndexScans.removeValue(forKey: operationID) }

    let filesData = try await requestData(
      endpoint: "torrents/files",
      method: "GET",
      queryItems: [URLQueryItem(name: "hash", value: hash)],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    try Task.checkCancellation()
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
    let sortedDTOs = Self.sortFileDTOs(dtos)
    if cache.syncGeneration == expectedSyncGen,
      cache.pendingFileIndexScans[operationID]?.contains(hash) == true
    {
      cache.fileIndicesByHash[hash] = Self.extractFileIndices(from: sortedDTOs)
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
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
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
    let expectedReset = cache.cacheResetGeneration
    // A newer edit supersedes this operation for overlapping hashes, even if the
    // numeric limits are unchanged or the torrent has never been cached.
    let operation = UUID()
    for id in ids { cache.pendingShareLimits[id.rawValue] = PendingShareLimitUpdate(id: operation) }
    defer {
      for id in ids where cache.pendingShareLimits[id.rawValue]?.id == operation {
        cache.pendingShareLimits.removeValue(forKey: id.rawValue)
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
        guard let pending = cache.pendingShareLimits[id.rawValue], pending.id == operation,
          pending.observed == nil || pending.observed == refreshed[id.rawValue]
        else { continue }
        cache.torrentsByHash[id.rawValue]?.ratioLimit = group.key.ratioLimit
        cache.torrentsByHash[id.rawValue]?.seedingTimeLimit = group.key.seedingTimeLimit
        cache.torrentsByHash[id.rawValue]?.inactiveSeedingTimeLimit =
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
    let expectedResetGen = cache.cacheResetGeneration

    var existingByHash: [String: Set<String>] = [:]
    var uncachedHashes: [String] = []
    for id in ids {
      if let snapshot = cache.torrentsByHash[id.rawValue] {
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

    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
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

    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let joinedTags = toAdd.joined(separator: ", ")
    for id in ids {
      cache.torrentsByHash[id.rawValue]?.tags = joinedTags
      cache.torrentsByHash[id.rawValue]?.hasTags = true
    }
  }

  /// Replaces labels using fresh `torrents/info` tags instead of cached state.
  func replaceVerifiedLabels(
    expectedLabelsByID: [TorrentID: [String]],
    newLabels: [String]
  ) async throws -> DaemonSafetyOperations.VerifiedLabelReplacementResult {
    let ids = expectedLabelsByID.keys.sorted()
    guard !ids.isEmpty else {
      return DaemonSafetyOperations.VerifiedLabelReplacementResult(appliedIDs: [], skippedByID: [:])
    }
    let targetLabels = Set(try Self.validateOutgoingLabels(newLabels))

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

    var countsByHash: [String: Int] = [:]
    var rawTagsByHash: [String: String?] = [:]
    for patch in patches {
      let hash = TorrentID.normalize(patch.hash ?? patch.infohashV1 ?? "")
      guard !hash.isEmpty else { continue }
      countsByHash[hash, default: 0] += 1
      rawTagsByHash[hash] = patch.tags
    }

    var appliedIDs: [TorrentID] = []
    var skippedByID: [TorrentID: BatchFailureCategory] = [:]
    var rawTagListByID: [TorrentID: [String]] = [:]
    var allExisting = Set<String>()

    for id in ids {
      guard let count = countsByHash[id.rawValue], count > 0 else {
        skippedByID[id] = .missingItem
        continue
      }
      guard count == 1, let rawTagsEntry = rawTagsByHash[id.rawValue], let rawTags = rawTagsEntry
      else {
        skippedByID[id] = .unverifiedTarget
        continue
      }
      let rawTagList =
        rawTags
        .split(separator: ",")
        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let normalizedCurrent = TorrentLabelUtility.normalizeList(rawTagList)
      let normalizedExpected = TorrentLabelUtility.normalizeList(expectedLabelsByID[id] ?? [])
      guard normalizedCurrent == normalizedExpected else {
        skippedByID[id] = .staleTarget
        continue
      }
      appliedIDs.append(id)
      rawTagListByID[id] = rawTagList
      allExisting.formUnion(rawTagList)
    }

    guard !appliedIDs.isEmpty else {
      return DaemonSafetyOperations.VerifiedLabelReplacementResult(
        appliedIDs: [],
        skippedByID: skippedByID
      )
    }

    let toRemove = allExisting.subtracting(targetLabels).sorted()
    let toRemoveSet = Set(toRemove)
    let toAdd = targetLabels.sorted()
    let missingAddTags = toAdd.filter { tag in
      appliedIDs.contains { !(rawTagListByID[$0]?.contains(tag) ?? false) }
    }
    let hashes = joinHashes(appliedIDs)

    var didRemoveTags = false
    if !toRemove.isEmpty {
      do {
        _ = try await postForm(
          endpoint: "torrents/removeTags",
          fields: [("hashes", hashes), ("tags", toRemove.joined(separator: ","))],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
        didRemoveTags = true
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        let incompleteByID = Dictionary(uniqueKeysWithValues: appliedIDs.map { ($0, category) })
        return DaemonSafetyOperations.VerifiedLabelReplacementResult(
          appliedIDs: [],
          skippedByID: skippedByID,
          incompleteByID: incompleteByID
        )
      }
    }
    if !missingAddTags.isEmpty {
      do {
        _ = try await postForm(
          endpoint: "torrents/addTags",
          fields: [("hashes", hashes), ("tags", missingAddTags.joined(separator: ","))],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
      } catch {
        if didRemoveTags,
          profileEpoch == expectedEpoch,
          cache.cacheResetGeneration == expectedResetGen,
          cache.syncGeneration == expectedSyncGen
        {
          for id in appliedIDs {
            let remaining = (rawTagListByID[id] ?? []).filter { !toRemoveSet.contains($0) }
            cache.torrentsByHash[id.rawValue]?.tags = remaining.joined(separator: ", ")
          }
        }
        let category = BatchFailureCategory.classify(error: error)
        let incompleteByID = Dictionary(uniqueKeysWithValues: appliedIDs.map { ($0, category) })
        return DaemonSafetyOperations.VerifiedLabelReplacementResult(
          appliedIDs: [],
          skippedByID: skippedByID,
          incompleteByID: incompleteByID,
          removedTagsBeforeFailure: didRemoveTags,
          removedTags: didRemoveTags ? toRemove : [],
          failedAddTags: missingAddTags
        )
      }
    }

    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      let incompleteByID = Dictionary(
        uniqueKeysWithValues: appliedIDs.map { ($0, BatchFailureCategory.profileChanged) }
      )
      return DaemonSafetyOperations.VerifiedLabelReplacementResult(
        appliedIDs: [],
        skippedByID: skippedByID,
        incompleteByID: incompleteByID
      )
    }
    if cache.syncGeneration == expectedSyncGen {
      let joinedTags = toAdd.joined(separator: ", ")
      for id in appliedIDs {
        cache.torrentsByHash[id.rawValue]?.tags = joinedTags
        cache.torrentsByHash[id.rawValue]?.hasTags = true
      }
    }
    return DaemonSafetyOperations.VerifiedLabelReplacementResult(
      appliedIDs: appliedIDs,
      skippedByID: skippedByID
    )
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

  // MARK: - Category Management

  /// Fetches server-configured categories from `GET torrents/categories`.
  public func getCategories() async throws -> [TorrentCategory] {
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    let data = try await requestData(
      endpoint: "torrents/categories",
      method: "GET",
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    let decoded = try decodeJSON([String: QBittorrentCategoryDTO].self, from: data)
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    var result: [String: TorrentCategory] = [:]
    result.reserveCapacity(decoded.count)
    for (key, dto) in decoded {
      guard
        let name = TorrentCategoryUtility.normalizeName(dto.name)
          ?? TorrentCategoryUtility.normalizeName(key)
      else { continue }
      let savePath = TorrentCategoryUtility.normalizeSavePath(dto.savePath)
      result[name] = TorrentCategory(name: name, savePath: savePath)
    }
    cache.categoriesByName = result
    return result.values.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  /// Creates a new qBittorrent category via `POST torrents/createCategory`.
  public func createCategory(name: String, savePath: String) async throws {
    guard let normalizedName = TorrentCategoryUtility.normalizeName(name) else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Category name cannot be empty."))
    }
    let normalizedPath = TorrentCategoryUtility.normalizeSavePath(savePath)
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    _ = try await postForm(
      endpoint: "torrents/createCategory",
      fields: [("category", normalizedName), ("savePath", normalizedPath)],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    cache.categoriesByName[normalizedName] = TorrentCategory(
      name: normalizedName,
      savePath: normalizedPath
    )
  }

  /// Updates an existing qBittorrent category's save path via `POST torrents/editCategory`.
  public func editCategory(name: String, savePath: String) async throws {
    guard let normalizedName = TorrentCategoryUtility.normalizeName(name) else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Category name cannot be empty."))
    }
    let normalizedPath = TorrentCategoryUtility.normalizeSavePath(savePath)
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    _ = try await postForm(
      endpoint: "torrents/editCategory",
      fields: [("category", normalizedName), ("savePath", normalizedPath)],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    cache.categoriesByName[normalizedName] = TorrentCategory(
      name: normalizedName,
      savePath: normalizedPath
    )
  }

  /// Removes one or more categories via `POST torrents/removeCategories`.
  public func removeCategories(names: [String]) async throws {
    let normalized = names.compactMap { TorrentCategoryUtility.normalizeName($0) }
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Category name cannot be empty."))
    }
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    _ = try await postForm(
      endpoint: "torrents/removeCategories",
      fields: [("categories", normalized.joined(separator: "\n"))],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    let removedSet = Set(normalized)
    for name in normalized {
      cache.categoriesByName.removeValue(forKey: name)
    }
    for (hash, snapshot) in cache.torrentsByHash {
      if let cat = snapshot.category, removedSet.contains(cat) {
        cache.torrentsByHash[hash]?.category = nil
      }
    }
  }

  /// Assigns or clears (`nil`/empty) the category on `ids` via `POST torrents/setCategory`.
  public func setTorrentCategory(ids: [TorrentID], category: String?) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let normalizedCategory: String?
    if let category {
      let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        normalizedCategory = nil
      } else {
        guard let valid = TorrentCategoryUtility.normalizeName(trimmed) else {
          throw TransmissionRPCError.invalidArgument(
            L10n.string("Category name cannot contain line breaks.")
          )
        }
        normalizedCategory = valid
      }
    } else {
      normalizedCategory = nil
    }
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    _ = try await postForm(
      endpoint: "torrents/setCategory",
      fields: [("hashes", joinHashes(ids)), ("category", normalizedCategory ?? "")],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    for id in ids {
      cache.torrentsByHash[id.rawValue]?.category = normalizedCategory
    }
  }

  /// Explicitly enables or disables automatic torrent management via `torrents/setAutoManagement`.
  public func setTorrentAutoManagement(ids: [TorrentID], enabled: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try validateBoundProfile()
    let expectedEpoch = profileEpoch
    let expectedResetGen = cache.cacheResetGeneration
    _ = try await postForm(
      endpoint: "torrents/setAutoManagement",
      fields: [("hashes", joinHashes(ids)), ("enable", enabled ? "true" : "false")],
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedResetGen
    )
    guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen else {
      throw TransmissionRPCError.profileChanged
    }
    for id in ids {
      cache.torrentsByHash[id.rawValue]?.autoTMM = enabled
    }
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
      cache.torrentsByHash[id.rawValue]?.savePath = trimmed
      cache.propertiesByHash.removeValue(forKey: id.rawValue)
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
        cache.trackersByHash.removeValue(forKey: id.rawValue)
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

  private func confirmDuplicateTorrentIfPresent(
    expectedHash: String, alternate: String?,
    fallbackID: TorrentID,
    fallbackName: String,
    expectedEpoch: UInt64
  ) async throws -> AddTorrentResult? {
    let normalizedHash = expectedHash.lowercased()
    guard TorrentID(validating: normalizedHash) != nil else { return nil }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let expected = [normalizedHash, alternate].compactMap { $0 }
    let queryHashes = expected.flatMap {
      $0.count == 64 ? [$0, String($0.prefix(40))] : [$0]
    }
    let patches: [QBittorrentTorrentPatch]
    do {
      patches = try await BackendProfileBinding.$submissionAllowed.withValue(nil) {
        try await fetchTorrentInfoPatches(
          hashes: queryHashes,
          expectedEpoch: expectedEpoch,
          observeShareLimits: false
        )
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch TransmissionRPCError.profileChanged {
      throw TransmissionRPCError.profileChanged
    } catch {
      return nil
    }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard
      let match = patches.first(where: { patch in
        expected.contains { Self.torrentPatch(patch, matchesExpectedInfoHash: $0) }
      })
    else {
      return nil
    }
    let daemonHash =
      match.hash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let resolvedID = TorrentID(validating: daemonHash) ?? fallbackID
    let resolvedHash = TorrentID(validating: daemonHash)?.rawValue ?? normalizedHash
    let patchName = match.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedName =
      patchName.isEmpty ? fallbackName : SensitiveTextRedactor.redactSensitiveText(patchName)
    return AddTorrentResult(
      id: resolvedID,
      transmissionID: 0,
      name: resolvedName,
      hashString: resolvedHash,
      isDuplicate: true
    )
  }

  private static func torrentPatch(
    _ patch: QBittorrentTorrentPatch,
    matchesExpectedInfoHash expectedHash: String
  ) -> Bool {
    let patchHash = patch.hash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let v1Hash = patch.infohashV1?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let v2Hash = patch.infohashV2?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if expectedHash.count == 64 {
      if let v2Hash, !v2Hash.isEmpty {
        return v2Hash == expectedHash
      }
      return patchHash == expectedHash
    }
    if let v1Hash, !v1Hash.isEmpty {
      return v1Hash == expectedHash
    }
    if let v2Hash, !v2Hash.isEmpty {
      return false
    }
    return patchHash == expectedHash
  }

  private func applyUnwantedFilesForAddedTorrent(
    canonicalID: TorrentID,
    hash: String,
    displayName: String,
    metadata: TorrentFileMetadata,
    unwantedIndices: [Int],
    expectedEpoch: UInt64
  ) async throws -> TorrentID {
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    var lastTargetID = canonicalID
    do {
      do {
        try await applyUnwantedFilesWithRetry(
          torrentID: canonicalID,
          metadata: metadata,
          unwantedIndices: unwantedIndices,
          expectedEpoch: expectedEpoch
        )
        return canonicalID
      } catch TransmissionRPCError.httpError(statusCode: 404, message: _) where hash.count == 64 {
        guard profileEpoch == expectedEpoch else {
          throw TransmissionRPCError.profileChanged
        }
        let truncated = String(hash.prefix(40))
        if let truncatedID = TorrentID(validating: truncated) {
          lastTargetID = truncatedID
          try await applyUnwantedFilesWithRetry(
            torrentID: truncatedID,
            metadata: metadata,
            unwantedIndices: unwantedIndices,
            expectedEpoch: expectedEpoch
          )
          return truncatedID
        }
        throw TransmissionRPCError.httpError(statusCode: 404, message: nil)
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch TransmissionRPCError.profileChanged {
      // A confirmed add already succeeded paused. A refreshed session can block
      // file setup without changing which profile acknowledged the upload.
      if profileEpoch == expectedEpoch,
        let confirmed = BackendProfileBinding.confirmedSession, sessionSyncState != confirmed
      {
        throw TransmissionRPCError.addedTorrentFileSelectionFailed(
          name: displayName, detail: L10n.string("Server Changed"))
      }
      if profileEpoch == expectedEpoch, BackendProfileBinding.submissionAllowed != nil {
        throw PostAddOperationBlockedError(
          torrentID: lastTargetID,
          name: displayName,
          fileSelectionApplied: false,
          detail: L10n.string("Server profile changed while the RPC request was in flight.")
        )
      }
      throw TransmissionRPCError.profileChanged
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw TransmissionRPCError.addedTorrentFileSelectionFailed(
        name: displayName,
        detail: rawDetail
      )
    }
  }

  private func applyUnwantedFilesWithRetry(
    torrentID: TorrentID,
    metadata: TorrentFileMetadata,
    unwantedIndices: [Int],
    expectedEpoch: UInt64
  ) async throws {
    var attempt = 0
    while true {
      guard profileEpoch == expectedEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      do {
        let hash = torrentID.rawValue
        let expectedResetGen = cache.cacheResetGeneration
        let filesData = try await requestData(
          endpoint: "torrents/files",
          method: "GET",
          queryItems: [URLQueryItem(name: "hash", value: hash)],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
        )
        try Task.checkCancellation()
        guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen
        else {
          throw TransmissionRPCError.profileChanged
        }
        let dtos = try decodeJSON([QBittorrentFileDTO].self, from: filesData)
        let mappedIDs = try Self.mapParsedUnwantedFileIDs(
          metadata: metadata,
          unwantedIndices: unwantedIndices,
          daemonFiles: dtos
        )
        if !dtos.isEmpty {
          let sortedDTOs = Self.sortFileDTOs(dtos)
          cache.fileIndicesByHash[hash] = Self.extractFileIndices(from: sortedDTOs)
        }
        guard !mappedIDs.isEmpty else { return }
        try Task.checkCancellation()
        guard profileEpoch == expectedEpoch && cache.cacheResetGeneration == expectedResetGen
        else {
          throw TransmissionRPCError.profileChanged
        }
        let idList = mappedIDs.map(String.init).joined(separator: "|")
        _ = try await postForm(
          endpoint: "torrents/filePrio",
          fields: [
            ("hash", hash),
            ("id", idList),
            ("priority", "0"),
          ],
          expectedEpoch: expectedEpoch,
          expectedCacheResetGeneration: expectedResetGen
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

  private func joinHashes(_ ids: [TorrentID]) -> String {
    ids.map(\.rawValue).joined(separator: "|")
  }
}
