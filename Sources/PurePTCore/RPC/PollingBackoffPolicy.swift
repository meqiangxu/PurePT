import Foundation

/// Adaptive backoff policy and polling-interval sanitizer for Transmission polling.
public struct PollingBackoffPolicy: Equatable, Sendable {
  /// Default polling interval in seconds.
  public static let defaultPollingInterval: Double = 1.5
  /// Minimum allowed polling interval in seconds.
  public static let minPollingInterval: Double = 0.5
  /// Maximum allowed polling interval in seconds.
  public static let maxPollingInterval: Double = 30.0
  /// Exponential-style retry delays (in seconds) after consecutive RPC failures.
  public static let disconnectedSchedule: [TimeInterval] = [1.5, 3.0, 6.0, 15.0]
  /// Reduced polling interval (in seconds) when the app is occluded and idle.
  public static let occludedIdleInterval: TimeInterval = 10.0

  /// Number of consecutive failed poll attempts since the last success or reset.
  public private(set) var consecutiveFailures: Int = 0

  /// Creates a clean polling backoff state.
  public init() {}

  /// Clamps a raw polling interval to valid finite bounds.
  public static func sanitizePollingInterval(_ interval: Double) -> Double {
    guard interval.isFinite else { return defaultPollingInterval }
    return min(max(interval, minPollingInterval), maxPollingInterval)
  }

  /// Resets the failure streak after a successful poll.
  public mutating func recordSuccess() {
    consecutiveFailures = 0
  }

  /// Increments the consecutive failure streak after a failed poll.
  public mutating func recordFailure() {
    consecutiveFailures += 1
  }

  /// Clears any accumulated failure streak.
  public mutating func reset() {
    consecutiveFailures = 0
  }

  /// Computes the next polling delay in seconds given connection health and window state.
  public func nextDelay(
    baseInterval: TimeInterval,
    isOccluded: Bool = false,
    isIdle: Bool = false
  ) -> TimeInterval {
    let clampedBase = Self.sanitizePollingInterval(baseInterval)
    if consecutiveFailures > 0 {
      let index = min(consecutiveFailures - 1, Self.disconnectedSchedule.count - 1)
      return max(clampedBase, Self.disconnectedSchedule[index])
    }
    if isOccluded && isIdle {
      return max(clampedBase, Self.occludedIdleInterval)
    }
    return clampedBase
  }
}

/// Output produced by merging a `recently-active` delta into the active torrent list.
public struct TorrentDeltaMergeResult: Equatable, Sendable {
  /// Final merged list of active torrents.
  public let torrents: [Torrent]
  /// True when any torrent was added, updated, or removed.
  public let didChange: Bool
  /// Torrents that were inserted or had field changes.
  public let changedTorrents: [Torrent]
  /// Canonical IDs of torrents that were removed by the delta.
  public let actuallyRemovedIDs: [TorrentID]
  /// True when Transmission numeric IDs collided or shifted unexpectedly, requiring a full sync.
  public let hasIdentityMismatch: Bool

  /// Creates a delta merge result.
  public init(
    torrents: [Torrent],
    didChange: Bool,
    changedTorrents: [Torrent],
    actuallyRemovedIDs: [TorrentID],
    hasIdentityMismatch: Bool
  ) {
    self.torrents = torrents
    self.didChange = didChange
    self.changedTorrents = changedTorrents
    self.actuallyRemovedIDs = actuallyRemovedIDs
    self.hasIdentityMismatch = hasIdentityMismatch
  }
}

/// Merges incremental `recently-active` torrent updates onto an existing snapshot by `TorrentID`.
public enum TorrentDeltaMerger {
  /// Returns the merged torrent array for a delta tick.
  public static func merge(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID]
  ) -> [Torrent] {
    mergeWithDiff(current: current, updated: updated, removedIDs: removedIDs).torrents
  }

  /// Merges incremental updates and removals, returning changed torrents and mismatch signals.
  public static func mergeWithDiff(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID]
  ) -> TorrentDeltaMergeResult {
    guard !updated.isEmpty || !removedIDs.isEmpty else {
      return TorrentDeltaMergeResult(
        torrents: current,
        didChange: false,
        changedTorrents: [],
        actuallyRemovedIDs: [],
        hasIdentityMismatch: false
      )
    }

    let removedSet = Set(removedIDs)
    var updatedByID: [TorrentID: Torrent] = [:]
    updatedByID.reserveCapacity(updated.count)
    for torrent in updated {
      updatedByID[torrent.id] = torrent
    }

    var result: [Torrent] = []
    result.reserveCapacity(current.count + updated.count)
    var seenIDs = Set<TorrentID>()
    var seenIDByTransmissionID: [Int: TorrentID] = [:]
    seenIDByTransmissionID.reserveCapacity(current.count + updated.count)
    var changedTorrents: [Torrent] = []
    var actuallyRemovedIDs: [TorrentID] = []
    var hasIdentityMismatch = false

    for existing in current {
      if removedSet.contains(existing.id) {
        if let replacement = updatedByID[existing.id],
          replacement.transmissionID != existing.transmissionID
        {
          // Same infohash was removed and re-added in one delta tick with a new backend ID.
          recordTransmissionIdentity(
            for: replacement,
            seenIDByTransmissionID: &seenIDByTransmissionID,
            mismatch: &hasIdentityMismatch
          )
          result.append(replacement)
          if replacement != existing {
            changedTorrents.append(replacement)
          }
          seenIDs.insert(existing.id)
          continue
        }
        actuallyRemovedIDs.append(existing.id)
        continue
      }

      let appended: Torrent
      if let replacement = updatedByID[existing.id] {
        if let existingTxID = existing.transmissionID,
          let replacementTxID = replacement.transmissionID,
          existingTxID != replacementTxID
        {
          hasIdentityMismatch = true
        }
        appended = replacement
        if replacement != existing {
          changedTorrents.append(replacement)
        }
      } else {
        appended = existing
      }
      recordTransmissionIdentity(
        for: appended,
        seenIDByTransmissionID: &seenIDByTransmissionID,
        mismatch: &hasIdentityMismatch
      )
      result.append(appended)
      seenIDs.insert(existing.id)
    }

    for candidate in updated
    where !removedSet.contains(candidate.id) && !seenIDs.contains(candidate.id) {
      recordTransmissionIdentity(
        for: candidate,
        seenIDByTransmissionID: &seenIDByTransmissionID,
        mismatch: &hasIdentityMismatch
      )
      result.append(candidate)
      changedTorrents.append(candidate)
      seenIDs.insert(candidate.id)
    }

    let didChange = !actuallyRemovedIDs.isEmpty || !changedTorrents.isEmpty
    return TorrentDeltaMergeResult(
      torrents: didChange ? result : current,
      didChange: didChange,
      changedTorrents: changedTorrents,
      actuallyRemovedIDs: actuallyRemovedIDs,
      hasIdentityMismatch: hasIdentityMismatch
    )
  }

  private static func recordTransmissionIdentity(
    for torrent: Torrent,
    seenIDByTransmissionID: inout [Int: TorrentID],
    mismatch: inout Bool
  ) {
    guard let txID = torrent.transmissionID else { return }
    if let existingID = seenIDByTransmissionID[txID] {
      if existingID != torrent.id {
        mismatch = true
      }
    } else {
      seenIDByTransmissionID[txID] = torrent.id
    }
  }
}
