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
  /// Pre-validated identity index rebound to `torrents` when a fast path proves identity parity.
  public let reboundIdentityIndex: TorrentDeltaIdentityIndex?

  /// Creates a delta merge result.
  public init(
    torrents: [Torrent],
    didChange: Bool,
    changedTorrents: [Torrent],
    actuallyRemovedIDs: [TorrentID],
    hasIdentityMismatch: Bool,
    reboundIdentityIndex: TorrentDeltaIdentityIndex? = nil
  ) {
    self.torrents = torrents
    self.didChange = didChange
    self.changedTorrents = changedTorrents
    self.actuallyRemovedIDs = actuallyRemovedIDs
    self.hasIdentityMismatch = hasIdentityMismatch
    self.reboundIdentityIndex = reboundIdentityIndex
  }

  /// Compares semantic merge output while ignoring cached identity-index metadata.
  public static func == (lhs: TorrentDeltaMergeResult, rhs: TorrentDeltaMergeResult) -> Bool {
    lhs.torrents == rhs.torrents
      && lhs.didChange == rhs.didChange
      && lhs.changedTorrents == rhs.changedTorrents
      && lhs.actuallyRemovedIDs == rhs.actuallyRemovedIDs
      && lhs.hasIdentityMismatch == rhs.hasIdentityMismatch
  }
}

/// Deterministic work counters captured when merging a delta with instrumentation.
struct TorrentDeltaMergeMetrics: Equatable, Sendable {
  var usedNoOpFastPath: Bool = false
  var usedSparseUpdateFastPath: Bool = false
  var allocatedLibraryBuffers: Bool = false
  var allocatedTransmissionIDMap: Bool = false
  var libraryRowsVisited: Int = 0
  var updatedRowsChecked: Int = 0
  var removedIDsChecked: Int = 0
  var equalityComparisons: Int = 0
}

/// A validated identity index for a torrent snapshot.
///
/// When torrent hashes and non-nil Transmission IDs are unique, checking for a no-op
/// takes time proportional to the size of the delta.
///
/// The index retains a copy-on-write reference to the exact validated `[Torrent]` buffer so
/// `TorrentDeltaMerger.mergeWithDiff(current:updated:removedIDs:identityIndex:)` automatically
/// fails closed to the general merge path if `current` is a different or stale array buffer,
/// even when `rowCount` happens to match.
public struct TorrentDeltaIdentityIndex: Sendable {
  /// Number of rows in the snapshot this index was built from.
  public let rowCount: Int
  /// True when every row has a distinct `TorrentID` and no two rows share a `transmissionID`.
  public let isUnambiguous: Bool
  fileprivate let indexByID: [TorrentID: Int]
  fileprivate let validatedSnapshot: [Torrent]

  /// Validates identity uniqueness across `torrents` and builds a reusable lookup index.
  public init(torrents: [Torrent]) {
    var indexByID: [TorrentID: Int] = [:]
    indexByID.reserveCapacity(torrents.count)
    var seenTransmissionIDs: Set<Int> = []
    seenTransmissionIDs.reserveCapacity(torrents.count)
    var isUnambiguous = true

    for (index, torrent) in torrents.enumerated() {
      if indexByID.updateValue(index, forKey: torrent.id) != nil {
        isUnambiguous = false
        break
      }
      if let txID = torrent.transmissionID, !seenTransmissionIDs.insert(txID).inserted {
        isUnambiguous = false
        break
      }
    }

    self.rowCount = torrents.count
    self.isUnambiguous = isUnambiguous
    self.indexByID = isUnambiguous ? indexByID : [:]
    self.validatedSnapshot = isUnambiguous ? torrents : []
  }

  private init(
    rowCount: Int,
    isUnambiguous: Bool,
    indexByID: [TorrentID: Int],
    validatedSnapshot: [Torrent]
  ) {
    self.rowCount = rowCount
    self.isUnambiguous = isUnambiguous
    self.indexByID = indexByID
    self.validatedSnapshot = validatedSnapshot
  }

  /// Returns true when `current` is backed by the exact same immutable array buffer
  /// that this index validated.
  public func matches(_ current: [Torrent]) -> Bool {
    guard isUnambiguous, rowCount == current.count else { return false }
    if rowCount == 0 {
      return true
    }
    return validatedSnapshot.withUnsafeBufferPointer { validatedBuffer in
      current.withUnsafeBufferPointer { currentBuffer in
        validatedBuffer.count == currentBuffer.count
          && validatedBuffer.baseAddress == currentBuffer.baseAddress
      }
    }
  }

  /// Rebinds this validated index to `updatedSnapshot` for in-place identity-preserving updates.
  ///
  /// Returns `nil` when `previousSnapshot` does not match or any row identity changed.
  public func rebindingAfterInPlaceUpdates(
    from previousSnapshot: [Torrent],
    to updatedSnapshot: [Torrent],
    changedTorrents: [Torrent],
    removedIDs: [TorrentID]
  ) -> TorrentDeltaIdentityIndex? {
    guard isUnambiguous,
      removedIDs.isEmpty,
      updatedSnapshot.count == rowCount,
      matches(previousSnapshot)
    else {
      return nil
    }

    for changed in changedTorrents {
      guard let rowIndex = indexByID[changed.id],
        rowIndex >= 0,
        rowIndex < rowCount,
        previousSnapshot[rowIndex].id == changed.id,
        updatedSnapshot[rowIndex].id == changed.id,
        previousSnapshot[rowIndex].transmissionID == changed.transmissionID,
        updatedSnapshot[rowIndex].transmissionID == changed.transmissionID
      else {
        return nil
      }
    }

    // A caller's change list may be incomplete. Before trusting a different buffer,
    // verify that every row still has its validated identity and position.
    if matches(updatedSnapshot) { return self }
    for row in previousSnapshot.indices {
      guard previousSnapshot[row].id == updatedSnapshot[row].id,
        previousSnapshot[row].transmissionID == updatedSnapshot[row].transmissionID
      else {
        return nil
      }
    }

    return TorrentDeltaIdentityIndex(
      rowCount: rowCount,
      isUnambiguous: true,
      indexByID: indexByID,
      validatedSnapshot: updatedSnapshot
    )
  }

  /// Rebinds this validated index directly after a sparse fast path guarantees identity parity.
  fileprivate func reboundTrusted(to updatedSnapshot: [Torrent]) -> TorrentDeltaIdentityIndex {
    TorrentDeltaIdentityIndex(
      rowCount: rowCount,
      isUnambiguous: true,
      indexByID: indexByID,
      validatedSnapshot: updatedSnapshot
    )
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

  /// Merges incremental updates and removals using an optional pre-validated identity index.
  ///
  /// Avoids full-library traversal and allocation on unambiguous no-op deltas. Fails closed to
  /// the general merge path if `identityIndex` is `nil`, ambiguous, or does not match the exact
  /// `current` array buffer.
  public static func mergeWithDiff(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID],
    identityIndex: TorrentDeltaIdentityIndex?
  ) -> TorrentDeltaMergeResult {
    var unusedMetrics: TorrentDeltaMergeMetrics?
    return mergeWithDiffCore(
      current: current,
      updated: updated,
      removedIDs: removedIDs,
      identityIndex: identityIndex,
      metrics: &unusedMetrics
    )
  }

  /// Merges incremental updates and removals, returning changed torrents and mismatch signals.
  public static func mergeWithDiff(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID]
  ) -> TorrentDeltaMergeResult {
    var unusedMetrics: TorrentDeltaMergeMetrics?
    return mergeWithDiffCore(
      current: current,
      updated: updated,
      removedIDs: removedIDs,
      identityIndex: nil,
      metrics: &unusedMetrics
    )
  }

  /// Internal helper returning deterministic operation counts alongside the merge result.
  static func mergeWithDiffRecordingMetrics(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID],
    identityIndex: TorrentDeltaIdentityIndex? = nil
  ) -> (result: TorrentDeltaMergeResult, metrics: TorrentDeltaMergeMetrics) {
    var metrics: TorrentDeltaMergeMetrics? = TorrentDeltaMergeMetrics()
    let result = mergeWithDiffCore(
      current: current,
      updated: updated,
      removedIDs: removedIDs,
      identityIndex: identityIndex,
      metrics: &metrics
    )
    return (result, metrics ?? TorrentDeltaMergeMetrics())
  }

  private static func mergeWithDiffCore(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID],
    identityIndex: TorrentDeltaIdentityIndex?,
    metrics: inout TorrentDeltaMergeMetrics?
  ) -> TorrentDeltaMergeResult {
    guard !updated.isEmpty || !removedIDs.isEmpty else {
      metrics?.usedNoOpFastPath = true
      let matchingIndex = (identityIndex?.matches(current) == true) ? identityIndex : nil
      return TorrentDeltaMergeResult(
        torrents: current,
        didChange: false,
        changedTorrents: [],
        actuallyRemovedIDs: [],
        hasIdentityMismatch: false,
        reboundIdentityIndex: matchingIndex
      )
    }

    if let identityIndex,
      identityIndex.matches(current),
      let sparseResult = trySparseInPlaceMerge(
        current: current,
        updated: updated,
        removedIDs: removedIDs,
        identityIndex: identityIndex,
        metrics: &metrics
      )
    {
      return sparseResult
    }

    metrics?.allocatedLibraryBuffers = true
    let expectedCapacity = current.count + updated.count
    let removedSet = Set(removedIDs)
    var updatedByID: [TorrentID: Torrent] = [:]
    updatedByID.reserveCapacity(updated.count)
    for torrent in updated {
      updatedByID[torrent.id] = torrent
    }

    var result: [Torrent] = []
    result.reserveCapacity(expectedCapacity)
    var seenIDs = Set<TorrentID>()
    seenIDs.reserveCapacity(expectedCapacity)
    var seenIDByTransmissionID: [Int: TorrentID] = [:]
    var changedTorrents: [Torrent] = []
    var actuallyRemovedIDs: [TorrentID] = []
    var hasIdentityMismatch = false

    for existing in current {
      metrics?.libraryRowsVisited += 1
      if removedSet.contains(existing.id) {
        if let replacement = updatedByID[existing.id],
          replacement.transmissionID != existing.transmissionID
        {
          // Same infohash was removed and re-added in one delta tick with a new backend ID.
          recordTransmissionIdentity(
            for: replacement,
            seenIDByTransmissionID: &seenIDByTransmissionID,
            reservedCapacity: expectedCapacity,
            mismatch: &hasIdentityMismatch
          )
          result.append(replacement)
          metrics?.equalityComparisons += 1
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
        metrics?.equalityComparisons += 1
        if replacement != existing {
          changedTorrents.append(replacement)
        }
      } else {
        appended = existing
      }
      recordTransmissionIdentity(
        for: appended,
        seenIDByTransmissionID: &seenIDByTransmissionID,
        reservedCapacity: expectedCapacity,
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
        reservedCapacity: expectedCapacity,
        mismatch: &hasIdentityMismatch
      )
      result.append(candidate)
      changedTorrents.append(candidate)
      seenIDs.insert(candidate.id)
    }

    metrics?.allocatedTransmissionIDMap = seenIDByTransmissionID.capacity > 0
    let didChange = !actuallyRemovedIDs.isEmpty || !changedTorrents.isEmpty
    return TorrentDeltaMergeResult(
      torrents: didChange ? result : current,
      didChange: didChange,
      changedTorrents: changedTorrents,
      actuallyRemovedIDs: actuallyRemovedIDs,
      hasIdentityMismatch: hasIdentityMismatch
    )
  }

  private static func trySparseInPlaceMerge(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID],
    identityIndex: TorrentDeltaIdentityIndex,
    metrics: inout TorrentDeltaMergeMetrics?
  ) -> TorrentDeltaMergeResult? {
    for removedID in removedIDs {
      metrics?.removedIDsChecked += 1
      if identityIndex.indexByID[removedID] != nil {
        return nil
      }
    }

    var seenUpdatedIndices: Set<Int> = []
    if updated.count > 1 {
      seenUpdatedIndices.reserveCapacity(updated.count)
    }
    var pendingUpdates: [(rowIndex: Int, torrent: Torrent)] = []

    for candidate in updated {
      metrics?.updatedRowsChecked += 1
      guard let rowIndex = identityIndex.indexByID[candidate.id],
        rowIndex >= 0,
        rowIndex < current.count,
        current[rowIndex].transmissionID == candidate.transmissionID
      else {
        return nil
      }
      if updated.count > 1, !seenUpdatedIndices.insert(rowIndex).inserted {
        return nil
      }
      metrics?.equalityComparisons += 1
      if current[rowIndex] != candidate {
        if pendingUpdates.isEmpty {
          pendingUpdates.reserveCapacity(updated.count)
        }
        pendingUpdates.append((rowIndex: rowIndex, torrent: candidate))
      }
    }

    guard !pendingUpdates.isEmpty else {
      metrics?.usedNoOpFastPath = true
      return TorrentDeltaMergeResult(
        torrents: current,
        didChange: false,
        changedTorrents: [],
        actuallyRemovedIDs: [],
        hasIdentityMismatch: false,
        reboundIdentityIndex: identityIndex
      )
    }

    if pendingUpdates.count > 1 {
      pendingUpdates.sort { $0.rowIndex < $1.rowIndex }
    }

    var updatedTorrents = current
    var changedTorrents: [Torrent] = []
    changedTorrents.reserveCapacity(pendingUpdates.count)
    for update in pendingUpdates {
      updatedTorrents[update.rowIndex] = update.torrent
      changedTorrents.append(update.torrent)
    }

    metrics?.usedSparseUpdateFastPath = true
    return TorrentDeltaMergeResult(
      torrents: updatedTorrents,
      didChange: true,
      changedTorrents: changedTorrents,
      actuallyRemovedIDs: [],
      hasIdentityMismatch: false,
      reboundIdentityIndex: identityIndex.reboundTrusted(to: updatedTorrents)
    )
  }

  private static func recordTransmissionIdentity(
    for torrent: Torrent,
    seenIDByTransmissionID: inout [Int: TorrentID],
    reservedCapacity: Int,
    mismatch: inout Bool
  ) {
    guard let txID = torrent.transmissionID else { return }
    if seenIDByTransmissionID.isEmpty {
      seenIDByTransmissionID.reserveCapacity(reservedCapacity)
    }
    if let existingID = seenIDByTransmissionID[txID] {
      if existingID != torrent.id {
        mismatch = true
      }
    } else {
      seenIDByTransmissionID[txID] = torrent.id
    }
  }
}
