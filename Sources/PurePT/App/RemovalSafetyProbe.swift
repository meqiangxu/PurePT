import CryptoKit
import Foundation
import OSLog
import PurePTCore

private let removalSafetyLogger = Logger(subsystem: "com.purept", category: "RemovalSafety")

/// Inputs used to compare payloads, excluding live transfer progress.
struct RemovalSafetyKey: Equatable {
  /// Compact structural fingerprint of the torrent inventory, cached per structural revision.
  struct PayloadFingerprint: Equatable, Sendable {
    let count: Int
    let digest: Data

    init(torrents: [Torrent]) {
      var hasher = SHA256()

      func feed(_ value: UInt64) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { hasher.update(bufferPointer: $0) }
      }

      func feed(_ value: Int64) {
        feed(UInt64(bitPattern: value))
      }

      func feed(_ string: String) {
        let bytes = Array(string.utf8)
        feed(UInt64(bytes.count))
        bytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
      }

      count = torrents.count
      feed(UInt64(torrents.count))
      for torrent in torrents {
        feed(torrent.id.rawValue)
        if let transmissionID = torrent.transmissionID {
          var present: UInt8 = 1
          withUnsafeBytes(of: &present) { hasher.update(bufferPointer: $0) }
          feed(Int64(transmissionID))
        } else {
          var absent: UInt8 = 0
          withUnsafeBytes(of: &absent) { hasher.update(bufferPointer: $0) }
        }
        feed(torrent.hashString)
        feed(torrent.addedDate.bitPattern)
        feed(torrent.downloadDir)
        feed(torrent.name)
        feed(torrent.totalSize)
        feed(UInt64(torrent.files.count))
        for file in torrent.files {
          feed(file.name)
        }
      }
      digest = Data(hasher.finalize())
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
  let payloadFingerprint: PayloadFingerprint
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

  func reclaimGroupingKey(
    deleteLocalData: Bool,
    isProbingSafety: Bool
  ) -> RemovalReclaimGroupingKey? {
    guard !isProbingSafety, deleteLocalData,
      shouldPreselectDeletion(for: key, hasCollisions: collisionReport.hasCollisions)
    else { return nil }
    return RemovalReclaimGroupingKey(safety: key, filesByTorrentID: result.filesByTorrentID)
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

/// Structural inputs stay stable across polls that only change transfer progress.
struct RemovalReclaimGroupingKey: Equatable {
  let safety: RemovalSafetyKey
  let fetchedPaths: [TorrentID: [String]]

  init(safety: RemovalSafetyKey, filesByTorrentID: [TorrentID: [TorrentFile]]) {
    self.safety = safety
    fetchedPaths = filesByTorrentID.mapValues { $0.map(\.name) }
  }
}

/// Maps selected payload groups to positions in the safety snapshot for progress updates.
struct RemovalReclaimGroups: Equatable {
  struct Member: Equatable {
    let index: Int
    let id: TorrentID
    let group: TorrentID
  }

  let key: RemovalReclaimGroupingKey
  let members: [Member]

  init(
    key: RemovalReclaimGroupingKey,
    torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]]
  ) throws {
    self.key = key
    let groups = try PayloadCollisionDetector.payloadGroups(
      for: torrents, filesByTorrentID: filesByTorrentID, checkCancellation: Task.checkCancellation
    )
    let selected = Set(key.safety.request.torrentIDs.map { groups[$0] ?? $0 })
    var relevant: [Member] = []
    for (index, torrent) in torrents.enumerated() {
      try Task.checkCancellation()
      let group = groups[torrent.id] ?? torrent.id
      if selected.contains(group) {
        relevant.append(Member(index: index, id: torrent.id, group: group))
      }
    }
    members = relevant
  }
}

/// Live bytes are independent of the RPC and hardlink checks in the safety key.
struct RemovalReclaimEstimateKey: Equatable {
  let groups: RemovalReclaimGroups
  let completedBytes: [Int64]

  func estimate() throws -> Int64 {
    var footprints: [TorrentID: [TorrentID: Int64]] = [:]
    for (member, bytes) in zip(groups.members, completedBytes) {
      try Task.checkCancellation()
      footprints[member.group, default: [:]][member.id] = bytes
    }
    return SeedingReclaimer.deduplicatedReclaimableBytes(
      for: Set(groups.key.safety.request.torrentIDs), groupFootprints: footprints
    )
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
  private func runReclaimWork<Value: Sendable>(
    for key: RemovalReclaimGroupingKey,
    operation: @escaping @Sendable () async throws -> Value
  ) async -> Value? {
    let request = key.safety.request
    guard !Task.isCancelled, hasAllRemovalTargets(for: request),
      key.safety == removalSafetyKey(for: request)
    else { return nil }
    let work = Task.detached(priority: .userInitiated) { try await operation() }
    do {
      let result = try await withTaskCancellationHandler {
        try await work.value
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled, key.safety == removalSafetyKey(for: request) else { return nil }
      return result
    } catch is CancellationError {
      return nil
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      removalSafetyLogger.error("Reclaim estimate failed: \(detail, privacy: .public)")
      return nil
    }
  }

  func removalReclaimGroupsOffMainActor(
    for key: RemovalReclaimGroupingKey,
    filesByTorrentID: [TorrentID: [TorrentFile]],
    grouper:
      @escaping @Sendable (
        RemovalReclaimGroupingKey, [Torrent], [TorrentID: [TorrentFile]]
      ) async throws -> RemovalReclaimGroups = RemovalReclaimGroups.init
  ) async -> RemovalReclaimGroups? {
    guard key.fetchedPaths == filesByTorrentID.mapValues({ $0.map(\.name) }) else { return nil }
    return await runReclaimWork(for: key) { [torrents] in
      try await grouper(key, torrents, filesByTorrentID)
    }
  }

  func estimateReclaimableBytesOffMainActor(
    for key: RemovalReclaimEstimateKey,
    estimator: @escaping @Sendable (RemovalReclaimEstimateKey) async throws -> Int64 = {
      try $0.estimate()
    }
  ) async -> RemovalReclaimEstimate? {
    let groups = key.groups
    guard key == removalReclaimEstimateKey(for: groups, liveKey: groups.key),
      let bytes = await runReclaimWork(for: groups.key, operation: { try await estimator(key) }),
      key == removalReclaimEstimateKey(for: groups, liveKey: groups.key)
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
