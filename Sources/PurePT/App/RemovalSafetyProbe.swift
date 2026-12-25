import Foundation
import OSLog
import PurePTCore

private let removalSafetyLogger = Logger(subsystem: "com.purept", category: "RemovalSafety")

/// Inputs used to compare payloads, excluding live transfer progress.
struct RemovalSafetyKey: Equatable {
  struct Payload: Equatable {
    let id: TorrentID
    let transmissionID: Int?
    let hash: String
    let addedDate: TimeInterval
    let directory: String
    let name: String
    let size: Int64
    let paths: [String]

    init(_ torrent: Torrent) {
      id = torrent.id
      transmissionID = torrent.transmissionID
      hash = torrent.hashString
      addedDate = torrent.addedDate
      directory = torrent.downloadDir
      name = torrent.name
      size = torrent.totalSize
      paths = torrent.files.map(\.name)
    }
  }

  let request: PendingRemovalRequest
  let epoch: Int
  let profileID: UUID
  let engine: EngineKind
  let endpoint: String
  let isConnected: Bool
  let isLocal: Bool
  let mappings: [RemotePathMapping]
  let payloads: [Payload]
  let inspectorID: TorrentID?
  let inspectorIdentityKey: String?
  let inspectorPaths: [String]
  let requiresWarning: Bool
}

/// File lists and hardlink observations are valid only for the snapshot that requested them.
struct RemovalSafetyProbe {
  let key: RemovalSafetyKey
  let result: CollisionFileFetchResult
  let hardlinks: BatchHardlinkInspectionSummary
  let collisionReport: CrossSeedCollisionReport

  func permitsDeletion(for liveKey: RemovalSafetyKey) -> Bool {
    key == liveKey && key.isConnected && !result.didFailClosed
  }

  func shouldPreselectDeletion(for liveKey: RemovalSafetyKey, hasCollisions: Bool) -> Bool {
    key.request.defaultDeleteLocalData
      && !RemovalConfirmationPolicy.shouldAutoDisableDeleteLocalData(
        requiresRemovalWarning: key.requiresWarning,
        hasCollisions: hasCollisions,
        collisionProbeDidFail: !permitsDeletion(for: liveKey)
      )
  }

  /// Confirmation covers only the file paths and hardlink observations shown to the user.
  func confirms(_ previous: Self) -> Bool {
    guard permitsDeletion(for: previous.key), previous.permitsDeletion(for: key),
      hardlinks == previous.hardlinks
    else { return false }
    let oldFiles = previous.result.filesByTorrentID
    return result.filesByTorrentID.count == oldFiles.count
      && result.filesByTorrentID.allSatisfy { id, files in
        guard let prior = oldFiles[id] else { return false }
        return files.elementsEqual(prior) { $0.name == $1.name }
      }
  }
}

/// Inputs that affect the deduplicated reclaim estimate for a removal sheet.
///
/// Separate from ``RemovalSafetyKey`` so completed-byte changes invalidate the estimate
/// without re-running file-list or hardlink safety verification.
struct RemovalReclaimEstimateKey: Equatable {
  struct TorrentSnapshot: Equatable {
    let id: TorrentID
    let hash: String
    let downloadDir: String
    let name: String
    let filePaths: [String]
    let completedBytes: Int64

    init(_ torrent: Torrent) {
      id = torrent.id
      hash = torrent.hashString
      downloadDir = torrent.downloadDir
      name = torrent.name
      filePaths = torrent.files.map(\.name)
      completedBytes = max(0, torrent.completedBytes)
    }
  }

  let request: PendingRemovalRequest
  let profileID: UUID
  let epoch: Int
  let targets: [TorrentSnapshot]
  let universe: [TorrentSnapshot]
  let fetchedFiles: [TorrentID: [String]]

  init(
    request: PendingRemovalRequest,
    profileID: UUID,
    epoch: Int,
    targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]]
  ) {
    self.request = request
    self.profileID = profileID
    self.epoch = epoch
    self.targets = targets.map(TorrentSnapshot.init)
    universe = allTorrents.map(TorrentSnapshot.init)
    var mapped: [TorrentID: [String]] = [:]
    mapped.reserveCapacity(filesByTorrentID.count)
    for (id, files) in filesByTorrentID {
      mapped[id] = files.map(\.name)
    }
    fetchedFiles = mapped
  }
}

/// Display-only reclaim estimate bound to the exact snapshot key that produced it.
///
/// Never authorizes or blocks local data deletion.
struct RemovalReclaimEstimate: Equatable {
  let key: RemovalReclaimEstimateKey
  let bytes: Int64

  func bytes(for liveKey: RemovalReclaimEstimateKey) -> Int64? {
    key == liveKey ? bytes : nil
  }
}

extension AppState {
  func estimateReclaimableBytesOffMainActor(
    for key: RemovalReclaimEstimateKey,
    filesByTorrentID: [TorrentID: [TorrentFile]],
    estimator:
      @escaping @Sendable ([Torrent], [Torrent], [TorrentID: [TorrentFile]]) throws ->
      Int64 = { targets, allTorrents, files in
        try SeedingReclaimer.estimatedReclaimableBytes(
          for: targets,
          allTorrents: allTorrents,
          filesByTorrentID: files,
          checkCancellation: Task.checkCancellation
        )
      }
  ) async -> RemovalReclaimEstimate? {
    let targets = liveTorrents(for: key.request)
    let allTorrents = torrents
    guard !targets.isEmpty,
      !Task.isCancelled,
      key == removalReclaimEstimateKey(for: key.request, filesByTorrentID: filesByTorrentID)
    else { return nil }
    let work = Task.detached(priority: .userInitiated) {
      try estimator(targets, allTorrents, filesByTorrentID)
    }
    let bytes: Int64
    do {
      bytes = try await withTaskCancellationHandler {
        try await work.value
      } onCancel: {
        work.cancel()
      }
    } catch is CancellationError {
      return nil
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      removalSafetyLogger.error("Reclaim estimate failed: \(detail, privacy: .public)")
      return nil
    }
    guard !Task.isCancelled,
      key == removalReclaimEstimateKey(for: key.request, filesByTorrentID: filesByTorrentID)
    else { return nil }
    return RemovalReclaimEstimate(key: key, bytes: bytes)
  }

  func checkRemovalSafety(for key: RemovalSafetyKey) async -> RemovalSafetyProbe? {
    let targets = liveTorrents(for: key.request)
    guard !targets.isEmpty, !Task.isCancelled, key == removalSafetyKey(for: key.request)
    else { return nil }
    // A partial batch must show incomplete verification, not clearance for the survivors.
    guard targets.map(\.id) == key.request.torrentIDs else {
      guard let collisionReport = await detectCrossSeedCollisionsOffMainActor(for: targets),
        !Task.isCancelled, key == removalSafetyKey(for: key.request)
      else { return nil }
      return RemovalSafetyProbe(
        key: key,
        result: CollisionFileFetchResult(
          filesByTorrentID: [:], status: .incomplete,
          requestedCandidateCount: 0, truncatedSiblings: false
        ),
        hardlinks: .empty,
        collisionReport: collisionReport
      )
    }
    let result = await fetchCandidateFilesForCollisionCheck(targets: targets)
    guard !Task.isCancelled, key == removalSafetyKey(for: key.request) else { return nil }
    let hardlinks = await inspectHardlinks(
      for: targets, filesByTorrentID: result.filesByTorrentID
    )
    guard !Task.isCancelled, key == removalSafetyKey(for: key.request) else { return nil }
    guard
      let collisionReport = await detectCrossSeedCollisionsOffMainActor(
        for: targets, extraFilesByTorrentID: result.filesByTorrentID
      ),
      !Task.isCancelled, key == removalSafetyKey(for: key.request)
    else { return nil }
    return RemovalSafetyProbe(
      key: key,
      result: result,
      hardlinks: hardlinks,
      collisionReport: collisionReport
    )
  }
}
