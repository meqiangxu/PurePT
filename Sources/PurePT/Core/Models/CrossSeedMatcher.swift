import Foundation

struct CrossSeedCandidate: Identifiable, Equatable, Hashable, Sendable {
  var id: Int { torrentID }
  let torrentID: Int
  let name: String
  let totalSize: Int64
  let downloadDir: String
  let primaryTrackerHost: String?
  let percentDone: Double
  let isCompleted: Bool
  let isDifferentTracker: Bool
}

enum CrossSeedMatcher: Sendable {
  static func normalizedName(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  static func findCandidates(
    for metadata: TorrentFileMetadata,
    in existingTorrents: [Torrent]
  ) -> [CrossSeedCandidate] {
    let targetName = normalizedName(metadata.name)
    guard !targetName.isEmpty, metadata.totalSize > 0 else {
      return []
    }

    let incomingHost = metadata.trackerHost.map(TrackerHitAndRunOverride.normalizeHost)
    let hasIncomingHost = incomingHost.map { !$0.isEmpty } ?? false

    var matched: [(candidate: CrossSeedCandidate, normalizedDir: String)] = []
    matched.reserveCapacity(existingTorrents.count)

    for torrent in existingTorrents {
      guard torrent.totalSize == metadata.totalSize,
        normalizedName(torrent.name) == targetName
      else {
        continue
      }

      let trimmedDir = torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
      let normalizedDir = MoveDataPolicy.normalizedPath(trimmedDir)
      guard !normalizedDir.isEmpty else {
        continue
      }

      let rawCandidateHost = torrent.primaryTrackerHost
      let normalizedCandidateHost = rawCandidateHost.map(TrackerHitAndRunOverride.normalizeHost)
      let effectiveHost =
        (normalizedCandidateHost?.isEmpty == false) ? normalizedCandidateHost : rawCandidateHost

      let isDifferentTracker: Bool
      if hasIncomingHost, let incomingHost,
        let candidateHost = normalizedCandidateHost, !candidateHost.isEmpty
      {
        isDifferentTracker = incomingHost != candidateHost
      } else {
        isDifferentTracker = false
      }

      let safePercent =
        torrent.percentDone.isFinite ? min(max(torrent.percentDone, 0), 1) : 0
      let candidate = CrossSeedCandidate(
        torrentID: torrent.id,
        name: torrent.name,
        totalSize: torrent.totalSize,
        downloadDir: trimmedDir,
        primaryTrackerHost: effectiveHost,
        percentDone: safePercent,
        isCompleted: torrent.isCompleted,
        isDifferentTracker: isDifferentTracker
      )
      matched.append((candidate: candidate, normalizedDir: normalizedDir))
    }

    matched.sort { lhs, rhs in
      let a = lhs.candidate
      let b = rhs.candidate
      if a.isCompleted != b.isCompleted {
        return a.isCompleted && !b.isCompleted
      }
      if a.percentDone != b.percentDone {
        return a.percentDone > b.percentDone
      }
      if a.isDifferentTracker != b.isDifferentTracker {
        return a.isDifferentTracker && !b.isDifferentTracker
      }
      return a.torrentID < b.torrentID
    }

    var seenDirs = Set<String>()
    var deduplicated: [CrossSeedCandidate] = []
    for entry in matched where seenDirs.insert(entry.normalizedDir).inserted {
      deduplicated.append(entry.candidate)
    }
    return deduplicated
  }
}
