import Foundation

/// Existing torrent matched as a potential cross-seed payload target.
public struct CrossSeedCandidate: Identifiable, Equatable, Hashable, Sendable {
  /// Stable identifier matching `torrentID`.
  public var id: TorrentID { torrentID }
  /// Canonical identifier of the matching existing torrent.
  public let torrentID: TorrentID
  /// Display name of the matching torrent.
  public let name: String
  /// Total payload byte size.
  public let totalSize: Int64
  /// Download directory of the existing torrent.
  public let downloadDir: String
  /// Primary tracker host of the existing torrent, if known.
  public let primaryTrackerHost: String?
  /// Completion fraction in `0...1`.
  public let percentDone: Double
  /// True when the existing torrent has completed downloading.
  public let isCompleted: Bool
  /// True when the existing torrent uses a different tracker than the incoming `.torrent`.
  public let isDifferentTracker: Bool

  /// Creates a `CrossSeedCandidate`.
  public init(
    torrentID: TorrentID,
    name: String,
    totalSize: Int64,
    downloadDir: String,
    primaryTrackerHost: String?,
    percentDone: Double,
    isCompleted: Bool,
    isDifferentTracker: Bool
  ) {
    self.torrentID = torrentID
    self.name = name
    self.totalSize = totalSize
    self.downloadDir = downloadDir
    self.primaryTrackerHost = primaryTrackerHost
    self.percentDone = percentDone
    self.isCompleted = isCompleted
    self.isDifferentTracker = isDifferentTracker
  }
}

/// Finds existing torrents whose name and byte size match an incoming `.torrent` file.
public enum CrossSeedMatcher: Sendable {
  /// Normalizes a torrent name for case-insensitive matching.
  public static func normalizedName(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// Returns deduplicated candidate locations sorted by completion and tracker diversity.
  public static func findCandidates(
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
