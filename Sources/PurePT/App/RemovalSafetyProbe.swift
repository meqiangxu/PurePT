import Foundation
import PurePTCore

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

extension AppState {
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
