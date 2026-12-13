import Foundation

struct PollingBackoffPolicy: Equatable, Sendable {
  static let disconnectedSchedule: [TimeInterval] = [1.5, 3.0, 6.0, 15.0]
  static let occludedIdleInterval: TimeInterval = 10.0

  private(set) var consecutiveFailures: Int = 0

  mutating func recordSuccess() {
    consecutiveFailures = 0
  }

  mutating func recordFailure() {
    consecutiveFailures += 1
  }

  mutating func reset() {
    consecutiveFailures = 0
  }

  func nextDelay(
    baseInterval: TimeInterval,
    isOccluded: Bool = false,
    isIdle: Bool = false
  ) -> TimeInterval {
    let clampedBase = AppState.sanitizePollingInterval(baseInterval)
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

struct TorrentDeltaMergeResult: Equatable, Sendable {
  let torrents: [Torrent]
  let didChange: Bool
  let changedTorrents: [Torrent]
  let actuallyRemovedIDs: [Int]
}

enum TorrentDeltaMerger {
  static func merge(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [Int]
  ) -> [Torrent] {
    mergeWithDiff(current: current, updated: updated, removedIDs: removedIDs).torrents
  }

  static func mergeWithDiff(
    current: [Torrent],
    updated: [Torrent],
    removedIDs: [Int]
  ) -> TorrentDeltaMergeResult {
    guard !updated.isEmpty || !removedIDs.isEmpty else {
      return TorrentDeltaMergeResult(
        torrents: current,
        didChange: false,
        changedTorrents: [],
        actuallyRemovedIDs: []
      )
    }

    let removedSet = Set(removedIDs)
    var updatedByID: [Int: Torrent] = [:]
    updatedByID.reserveCapacity(updated.count)
    for torrent in updated {
      updatedByID[torrent.id] = torrent
    }

    var result: [Torrent] = []
    result.reserveCapacity(current.count + updated.count)
    var seenIDs = Set<Int>()
    var changedTorrents: [Torrent] = []
    var actuallyRemovedIDs: [Int] = []

    for existing in current {
      if removedSet.contains(existing.id) {
        actuallyRemovedIDs.append(existing.id)
        continue
      }
      if let replacement = updatedByID[existing.id] {
        result.append(replacement)
        if replacement != existing {
          changedTorrents.append(replacement)
        }
      } else {
        result.append(existing)
      }
      seenIDs.insert(existing.id)
    }

    for candidate in updated
    where !removedSet.contains(candidate.id) && !seenIDs.contains(candidate.id) {
      result.append(candidate)
      changedTorrents.append(candidate)
      seenIDs.insert(candidate.id)
    }

    let didChange = !actuallyRemovedIDs.isEmpty || !changedTorrents.isEmpty
    return TorrentDeltaMergeResult(
      torrents: didChange ? result : current,
      didChange: didChange,
      changedTorrents: changedTorrents,
      actuallyRemovedIDs: actuallyRemovedIDs
    )
  }
}
