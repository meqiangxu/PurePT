import Darwin
import Foundation

/// Reasons why deleting a torrent's local payload may affect another torrent on the same server.
enum CrossSeedCollisionReason: Equatable, Hashable, Sendable {
  case matchingInfoHash
  case identicalPayloadPath(String)
  case overlappingFilePaths(samplePaths: [String], totalCount: Int)

  var localizedBadgeLabel: String {
    switch self {
    case .matchingInfoHash:
      return L10n.string("Same info hash")
    case .identicalPayloadPath:
      return L10n.string("Same save path")
    case .overlappingFilePaths(_, let totalCount):
      return L10n.format("Overlapping files (%lld)", totalCount)
    }
  }
}

/// A sibling torrent that shares payload paths or info hash with one or more removal targets.
struct CrossSeedCollision: Identifiable, Equatable, Hashable, Sendable {
  let id: Int
  let siblingTorrent: Torrent
  let affectedTargetIDs: [Int]
  let reasons: [CrossSeedCollisionReason]
}

/// Summary of cross-seed collisions detected across non-target torrents on the same server.
struct CrossSeedCollisionReport: Equatable, Sendable {
  let collisions: [CrossSeedCollision]

  var hasCollisions: Bool {
    !collisions.isEmpty
  }

  var affectedSiblingCount: Int {
    collisions.count
  }

  static let empty = CrossSeedCollisionReport(collisions: [])
}

/// Result of fetching candidate target and sibling file lists for cross-seed collision checks.
struct CollisionFileFetchResult: Equatable, Sendable {
  enum Status: Equatable, Sendable {
    case skippedNoCandidates
    case succeeded
    case failed(String)
    case disconnected
    case staleEpoch
  }

  let filesByTorrentID: [Int: [TorrentFile]]
  let status: Status
  let requestedCandidateCount: Int
  let truncatedSiblings: Bool

  /// Fails closed when RPC inspection errored or the client was disconnected.
  var didFailClosed: Bool {
    switch status {
    case .failed, .disconnected:
      return true
    case .skippedNoCandidates, .succeeded, .staleEpoch:
      return false
    }
  }
}

/// Pure, unit-testable safety policy for `RemoveTorrentConfirmationSheet`.
enum RemovalConfirmationPolicy: Sendable {
  static func isConfirmDisabled(
    torrentCount: Int,
    deleteLocalData: Bool,
    isProbingSafety: Bool
  ) -> Bool {
    torrentCount == 0 || (deleteLocalData && isProbingSafety)
  }

  static func shouldAutoDisableDeleteLocalData(
    requiresRemovalWarning: Bool,
    hasCollisions: Bool,
    collisionProbeDidFail: Bool
  ) -> Bool {
    requiresRemovalWarning || hasCollisions || collisionProbeDidFail
  }

  static func shouldShowGreenReclaimClearedBanner(
    defaultDeleteLocalData: Bool,
    deleteLocalData: Bool,
    allTargetsSatisfied: Bool,
    requiresRemovalWarning: Bool,
    hasCollisions: Bool,
    hasProtectedCollidingSiblings: Bool,
    collisionProbeDidFail: Bool,
    isProbingSafety: Bool,
    hasExternalHardlinks: Bool
  ) -> Bool {
    defaultDeleteLocalData
      && deleteLocalData
      && allTargetsSatisfied
      && !requiresRemovalWarning
      && !hasCollisions
      && !hasProtectedCollidingSiblings
      && !collisionProbeDidFail
      && !isProbingSafety
      && !hasExternalHardlinks
  }
}

/// Selected target and prioritized sibling IDs for RPC file-list inspection.
struct FileInspectionCandidateSelection: Equatable, Sendable {
  let targetIDs: [Int]
  let siblingIDs: [Int]
  let totalCompatibleSiblings: Int

  var truncatedSiblings: Bool {
    totalCompatibleSiblings > siblingIDs.count
  }

  var allIDs: [Int] {
    targetIDs + siblingIDs
  }
}

/// Detects cross-seeded or path-overlapping sibling torrents before local data deletion.
enum PayloadCollisionDetector: Sendable {
  static func detectCollisions(
    targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [Int: [TorrentFile]] = [:]
  ) -> CrossSeedCollisionReport {
    guard !targets.isEmpty, !allTorrents.isEmpty else {
      return .empty
    }

    let targetIDs = Set(targets.map(\.id))
    let candidates = allTorrents.filter { !targetIDs.contains($0.id) }
    guard !candidates.isEmpty else {
      return .empty
    }

    let targetDescriptors = targets.map {
      makeDescriptor(for: $0, filesByTorrentID: filesByTorrentID)
    }

    var collisions: [CrossSeedCollision] = []
    for candidate in candidates {
      let candidateDescriptor = makeDescriptor(for: candidate, filesByTorrentID: filesByTorrentID)
      var matchedTargetIDs: [Int] = []
      var hasHashMatch = false
      var matchedPayloadPath: String?
      var overlappingPaths: Set<String> = []

      for target in targetDescriptors {
        var matchedThisTarget = false

        if let targetHash = target.normalizedHash,
          let candidateHash = candidateDescriptor.normalizedHash,
          targetHash == candidateHash
        {
          hasHashMatch = true
          matchedThisTarget = true
        }

        let commonRoots = target.payloadRoots.intersection(candidateDescriptor.payloadRoots)
        if let firstRoot = commonRoots.sorted().first {
          if matchedPayloadPath == nil {
            matchedPayloadPath = firstRoot
          }
          matchedThisTarget = true
        }

        let fileOverlaps = overlappingFilePaths(between: target, and: candidateDescriptor)
        if !fileOverlaps.isEmpty {
          overlappingPaths.formUnion(fileOverlaps)
          matchedThisTarget = true
        }

        if matchedThisTarget {
          matchedTargetIDs.append(target.torrent.id)
        }
      }

      guard !matchedTargetIDs.isEmpty else { continue }

      var reasons: [CrossSeedCollisionReason] = []
      if hasHashMatch {
        reasons.append(.matchingInfoHash)
      }
      if let matchedPayloadPath {
        reasons.append(.identicalPayloadPath(matchedPayloadPath))
      }
      if !overlappingPaths.isEmpty {
        let sortedOverlaps = overlappingPaths.sorted()
        reasons.append(
          .overlappingFilePaths(
            samplePaths: Array(sortedOverlaps.prefix(3)),
            totalCount: sortedOverlaps.count
          )
        )
      }

      collisions.append(
        CrossSeedCollision(
          id: candidate.id,
          siblingTorrent: candidate,
          affectedTargetIDs: matchedTargetIDs,
          reasons: reasons
        )
      )
    }

    collisions.sort { lhs, rhs in
      let lhsActive = lhs.siblingTorrent.status.isSeedingGroup || lhs.siblingTorrent.isActive
      let rhsActive = rhs.siblingTorrent.status.isSeedingGroup || rhs.siblingTorrent.isActive
      if lhsActive != rhsActive {
        return lhsActive && !rhsActive
      }
      let nameOrder = lhs.siblingTorrent.name.localizedCaseInsensitiveCompare(
        rhs.siblingTorrent.name
      )
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id < rhs.id
    }

    return CrossSeedCollisionReport(collisions: collisions)
  }

  /// Returns target and prioritized sibling torrent IDs lacking `files` whose `downloadDir`
  /// may overlap, decoupling target inspection from the sibling cap.
  static func selectCandidateIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxSiblings: Int = 200
  ) -> FileInspectionCandidateSelection {
    guard !targets.isEmpty else {
      return FileInspectionCandidateSelection(
        targetIDs: [],
        siblingIDs: [],
        totalCompatibleSiblings: 0
      )
    }

    var targetIDs: [Int] = []
    var seenTargetIDs = Set<Int>()
    var targetDescriptors: [InspectionTargetDescriptor] = []

    for target in targets {
      guard let dirComponents = normalizedPathComponents(target.downloadDir) else { continue }
      if target.files.isEmpty, seenTargetIDs.insert(target.id).inserted {
        targetIDs.append(target.id)
      }
      var rootComponentsList: [[String]] = []
      let trimmedName = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if let rootName = sanitizedSingleComponent(trimmedName) {
        rootComponentsList.append(dirComponents + [rootName])
      }
      for file in target.files {
        if let relComponents = sanitizedRelativeComponents(file.name),
          let topLevel = relComponents.first
        {
          let root = dirComponents + [topLevel]
          if !rootComponentsList.contains(root) {
            rootComponentsList.append(root)
          }
        }
      }
      targetDescriptors.append(
        InspectionTargetDescriptor(
          dirComponents: dirComponents,
          rootComponentsList: rootComponentsList,
          positiveTotalSize: target.totalSize > 0 ? target.totalSize : nil
        )
      )
    }

    guard !targetDescriptors.isEmpty else {
      return FileInspectionCandidateSelection(
        targetIDs: targetIDs,
        siblingIDs: [],
        totalCompatibleSiblings: 0
      )
    }

    let allTargetIDSet = Set(targets.map(\.id))
    var seenSiblingIDs = Set<Int>()
    var rankedSiblings: [(id: Int, tier: Int, index: Int)] = []

    for (index, candidate) in allTorrents.enumerated()
    where !allTargetIDSet.contains(candidate.id) && candidate.files.isEmpty {
      guard let candidateComponents = normalizedPathComponents(candidate.downloadDir) else {
        continue
      }

      let trimmedCandidateName = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let candidateRootComponents = sanitizedSingleComponent(trimmedCandidateName).map {
        candidateComponents + [$0]
      }

      var bestTier: Int?
      for targetDesc in targetDescriptors {
        guard areNestingCompatible(targetDesc.dirComponents, candidateComponents) else {
          continue
        }

        let tier: Int
        let isTargetRootNested = targetDesc.rootComponentsList.contains {
          candidateComponents.starts(with: $0)
        }
        let isCandidateRootNested =
          candidateRootComponents.map { targetDesc.dirComponents.starts(with: $0) } ?? false

        if isTargetRootNested || isCandidateRootNested {
          tier = 0
        } else {
          let isStrictlyNested = candidateComponents != targetDesc.dirComponents
          let matchesSize =
            targetDesc.positiveTotalSize != nil
            && candidate.totalSize > 0
            && candidate.totalSize == targetDesc.positiveTotalSize
          if isStrictlyNested && matchesSize {
            tier = 1
          } else if isStrictlyNested {
            tier = 2
          } else if matchesSize {
            tier = 3
          } else {
            tier = 4
          }
        }

        if let currentBest = bestTier {
          bestTier = min(currentBest, tier)
        } else {
          bestTier = tier
        }
      }

      if let bestTier, seenSiblingIDs.insert(candidate.id).inserted {
        rankedSiblings.append((id: candidate.id, tier: bestTier, index: index))
      }
    }

    rankedSiblings.sort { lhs, rhs in
      if lhs.tier != rhs.tier {
        return lhs.tier < rhs.tier
      }
      return lhs.index < rhs.index
    }

    let siblingLimit = max(0, maxSiblings)
    let siblingIDs = Array(rankedSiblings.prefix(siblingLimit).map(\.id))
    return FileInspectionCandidateSelection(
      targetIDs: targetIDs,
      siblingIDs: siblingIDs,
      totalCompatibleSiblings: rankedSiblings.count
    )
  }

  /// Returns target and sibling torrent IDs lacking `files` whose `downloadDir` may overlap.
  static func candidateSiblingIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxCandidates: Int = 200
  ) -> [Int] {
    guard maxCandidates > 0 else { return [] }
    return selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: maxCandidates
    ).allIDs
  }

  /// Groups torrents that share info hash, payload roots, file paths, or nested payload paths
  /// in O(N log N) time using Union-Find and a component-sorted prefix sweep.
  static func payloadGroups(
    for torrents: [Torrent],
    filesByTorrentID: [Int: [TorrentFile]] = [:]
  ) -> [Int: Int] {
    guard !torrents.isEmpty else { return [:] }

    var parent = Array(0..<torrents.count)
    func find(_ node: Int) -> Int {
      var current = node
      while parent[current] != current {
        parent[current] = parent[parent[current]]
        current = parent[current]
      }
      return current
    }
    func union(_ lhs: Int, _ rhs: Int) {
      let rootA = find(lhs)
      let rootB = find(rhs)
      if rootA != rootB {
        parent[rootB] = rootA
      }
    }

    var firstByHash: [String: Int] = [:]
    var firstByRoot: [String: Int] = [:]
    var firstByFilePath: [String: Int] = [:]
    var sweepEntries: [(components: [String], torrentIndex: Int, isUnloadedRoot: Bool)] = []

    for (index, torrent) in torrents.enumerated() {
      let descriptor = makeDescriptor(for: torrent, filesByTorrentID: filesByTorrentID)
      if let hash = descriptor.normalizedHash {
        if let existing = firstByHash[hash] {
          union(existing, index)
        } else {
          firstByHash[hash] = index
        }
      }
      for root in descriptor.payloadRoots {
        if let existing = firstByRoot[root] {
          union(existing, index)
        } else {
          firstByRoot[root] = index
        }
      }
      for filePath in descriptor.resolvedFilePaths {
        if let existing = firstByFilePath[filePath] {
          union(existing, index)
        } else {
          firstByFilePath[filePath] = index
        }
      }

      if descriptor.resolvedFilePaths.isEmpty {
        for root in descriptor.payloadRoots {
          if let components = normalizedPathComponents(root) {
            sweepEntries.append((components: components, torrentIndex: index, isUnloadedRoot: true))
          }
        }
      } else {
        for filePath in descriptor.resolvedFilePaths {
          if let components = normalizedPathComponents(filePath) {
            sweepEntries.append(
              (components: components, torrentIndex: index, isUnloadedRoot: false)
            )
          }
        }
      }
    }

    sweepEntries.sort { lhs, rhs in
      lhs.components.lexicographicallyPrecedes(rhs.components)
    }

    var ancestorStack: [(components: [String], torrentIndex: Int, isUnloadedRoot: Bool)] = []
    for entry in sweepEntries {
      while let last = ancestorStack.last,
        !entry.components.starts(with: last.components)
      {
        ancestorStack.removeLast()
      }
      for ancestor in ancestorStack where ancestor.isUnloadedRoot || entry.isUnloadedRoot {
        union(ancestor.torrentIndex, entry.torrentIndex)
      }
      ancestorStack.append(entry)
    }

    var minTorrentIDByRoot: [Int: Int] = [:]
    for (index, torrent) in torrents.enumerated() {
      let root = find(index)
      if let currentMin = minTorrentIDByRoot[root] {
        minTorrentIDByRoot[root] = min(currentMin, torrent.id)
      } else {
        minTorrentIDByRoot[root] = torrent.id
      }
    }

    var groupsByTorrentID: [Int: Int] = [:]
    groupsByTorrentID.reserveCapacity(torrents.count)
    for (index, torrent) in torrents.enumerated() {
      let root = find(index)
      groupsByTorrentID[torrent.id] = minTorrentIDByRoot[root] ?? torrent.id
    }
    return groupsByTorrentID
  }

  // MARK: - Private Normalization Helpers

  private struct InspectionTargetDescriptor {
    let dirComponents: [String]
    let rootComponentsList: [[String]]
    let positiveTotalSize: Int64?
  }

  private struct TorrentPayloadDescriptor {
    let torrent: Torrent
    let normalizedHash: String?
    let payloadRoots: Set<String>
    let resolvedFilePaths: Set<String>
  }

  private static func makeDescriptor(
    for torrent: Torrent,
    filesByTorrentID: [Int: [TorrentFile]]
  ) -> TorrentPayloadDescriptor {
    let trimmedHash = torrent.hashString.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let normalizedHash = trimmedHash.isEmpty ? nil : trimmedHash

    let effectiveFiles = filesByTorrentID[torrent.id] ?? torrent.files
    let normalizedDir = normalizeDirectoryPath(torrent.downloadDir)

    var payloadRoots: Set<String> = []
    var resolvedFilePaths: Set<String> = []

    if let normalizedDir {
      let trimmedName = torrent.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if let rootName = sanitizedSingleComponent(trimmedName) {
        payloadRoots.insert(joinPath(directory: normalizedDir, relative: rootName))
      }

      for file in effectiveFiles {
        guard let relComponents = sanitizedRelativeComponents(file.name),
          let topLevel = relComponents.first
        else {
          continue
        }
        payloadRoots.insert(joinPath(directory: normalizedDir, relative: topLevel))
        let joinedRelative = relComponents.joined(separator: "/")
        resolvedFilePaths.insert(joinPath(directory: normalizedDir, relative: joinedRelative))
      }
    }

    return TorrentPayloadDescriptor(
      torrent: torrent,
      normalizedHash: normalizedHash,
      payloadRoots: payloadRoots,
      resolvedFilePaths: resolvedFilePaths
    )
  }

  private static func overlappingFilePaths(
    between lhs: TorrentPayloadDescriptor,
    and rhs: TorrentPayloadDescriptor
  ) -> Set<String> {
    if !lhs.resolvedFilePaths.isEmpty && !rhs.resolvedFilePaths.isEmpty {
      return lhs.resolvedFilePaths.intersection(rhs.resolvedFilePaths)
    }

    if !lhs.resolvedFilePaths.isEmpty && rhs.resolvedFilePaths.isEmpty {
      return filePathsOverlappingRoots(filePaths: lhs.resolvedFilePaths, roots: rhs.payloadRoots)
    }

    if lhs.resolvedFilePaths.isEmpty && !rhs.resolvedFilePaths.isEmpty {
      return filePathsOverlappingRoots(filePaths: rhs.resolvedFilePaths, roots: lhs.payloadRoots)
    }

    var matches: Set<String> = []
    for lhsRoot in lhs.payloadRoots {
      for rhsRoot in rhs.payloadRoots {
        if isStrictPathPrefix(lhsRoot, of: rhsRoot) {
          matches.insert(rhsRoot)
        } else if isStrictPathPrefix(rhsRoot, of: lhsRoot) {
          matches.insert(lhsRoot)
        }
      }
    }
    return matches
  }

  private static func filePathsOverlappingRoots(
    filePaths: Set<String>,
    roots: Set<String>
  ) -> Set<String> {
    guard !filePaths.isEmpty, !roots.isEmpty else { return [] }
    var matches: Set<String> = []
    for filePath in filePaths {
      for root in roots {
        if filePath == root
          || isStrictPathPrefix(root, of: filePath)
          || isStrictPathPrefix(filePath, of: root)
        {
          matches.insert(filePath)
          break
        }
      }
    }
    return matches
  }

  private static func isStrictPathPrefix(_ prefix: String, of candidate: String) -> Bool {
    if prefix == "/" {
      return candidate.hasPrefix("/") && candidate.count > 1
    }
    return candidate.hasPrefix(prefix + "/")
  }

  private static func areNestingCompatible(_ lhs: [String], _ rhs: [String]) -> Bool {
    lhs.starts(with: rhs) || rhs.starts(with: lhs)
  }

  private static func normalizedPathComponents(_ rawDir: String) -> [String]? {
    let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
    if trimmed.hasPrefix("/") {
      return LocalFilePathResolver.absolutePathComponents(trimmed, expandTilde: false)
    }
    guard !containsParentTraversal(trimmed) else { return nil }
    let components =
      trimmed
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    return components.isEmpty ? nil : components
  }

  private static func normalizeDirectoryPath(_ rawDir: String) -> String? {
    let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
    if trimmed.hasPrefix("/") {
      return LocalFilePathResolver.normalizePOSIXPath(trimmed, expandTilde: false)
    }
    guard !containsParentTraversal(trimmed) else { return nil }
    let components =
      trimmed
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    return components.isEmpty ? nil : components.joined(separator: "/")
  }

  private static func sanitizedSingleComponent(_ raw: String) -> String? {
    guard !raw.isEmpty,
      !raw.contains("\0"),
      !raw.contains("/"),
      !raw.contains("\\"),
      raw != ".",
      raw != ".."
    else {
      return nil
    }
    return raw
  }

  private static func sanitizedRelativeComponents(_ rawPath: String) -> [String]? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      !trimmed.contains("\0"),
      !trimmed.hasPrefix("/"),
      !trimmed.hasPrefix("\\"),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let components =
      trimmed
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    return components.isEmpty ? nil : components
  }

  private static func joinPath(directory: String, relative: String) -> String {
    if directory == "/" {
      return "/\(relative)"
    }
    return "\(directory)/\(relative)"
  }

  private static func containsParentTraversal(_ path: String) -> Bool {
    path
      .split { $0 == "/" || $0 == "\\" }
      .contains { $0 == ".." }
  }
}

/// Summary of local regular-file POSIX hardlink inspection for a single torrent.
struct HardlinkInspectionSummary: Equatable, Sendable {
  enum Availability: Equatable, Sendable {
    case unavailable
    case notFound
    case inspected
  }

  let availability: Availability
  let inspectedFileCount: Int
  let hardlinkedFileCount: Int
  let maxLinkCount: Int
  let sampleHardlinkedFiles: [String]
  let truncated: Bool

  var hasHardlinks: Bool {
    hardlinkedFileCount > 0
  }

  static let unavailable = HardlinkInspectionSummary(
    availability: .unavailable,
    inspectedFileCount: 0,
    hardlinkedFileCount: 0,
    maxLinkCount: 0,
    sampleHardlinkedFiles: [],
    truncated: false
  )

  static let notFound = HardlinkInspectionSummary(
    availability: .notFound,
    inspectedFileCount: 0,
    hardlinkedFileCount: 0,
    maxLinkCount: 0,
    sampleHardlinkedFiles: [],
    truncated: false
  )
}

/// Aggregated hardlink inspection result across one or more torrents.
struct BatchHardlinkInspectionSummary: Equatable, Sendable {
  let totalInspectedFiles: Int
  let totalHardlinkedFiles: Int
  let hardlinkedTorrentCount: Int
  let maxLinkCount: Int
  let hasAnyInspected: Bool
  let hasUnavailableTargets: Bool
  let truncated: Bool
  let sampleHardlinkedFiles: [String]

  var hasHardlinks: Bool {
    totalHardlinkedFiles > 0
  }

  static let empty = BatchHardlinkInspectionSummary(
    totalInspectedFiles: 0,
    totalHardlinkedFiles: 0,
    hardlinkedTorrentCount: 0,
    maxLinkCount: 0,
    hasAnyInspected: false,
    hasUnavailableTargets: false,
    truncated: false,
    sampleHardlinkedFiles: []
  )
}

/// Inspects local or mounted torrent payloads off the main thread for POSIX regular-file hardlinks.
enum HardlinkDetector: Sendable {
  private static let maxSampleCount = 5

  private struct FileInodeKey: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
  }

  private struct InspectedFileRecord {
    let torrentIndex: Int
    let inodeKey: FileInodeKey
    let canonicalPath: String
    let linkCount: Int
    let displayName: String
  }

  private struct TorrentRawInspection {
    let availability: HardlinkInspectionSummary.Availability
    let records: [InspectedFileRecord]
    let truncated: Bool
    let cancelled: Bool
  }

  private static func regularFileStat(atPath path: String) -> (
    inodeKey: FileInodeKey, linkCount: Int
  )? {
    guard !path.isEmpty, !path.contains("\0") else { return nil }
    var info = stat()
    guard Darwin.lstat(path, &info) == 0 else { return nil }
    guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
    return (
      inodeKey: FileInodeKey(device: info.st_dev, inode: info.st_ino),
      linkCount: Int(info.st_nlink)
    )
  }

  /// Returns `st_nlink` for regular files (`S_IFREG`) only; returns `nil` for directories,
  /// symlinks, or inaccessible paths.
  static func regularFileLinkCount(atPath path: String) -> Int? {
    regularFileStat(atPath: path)?.linkCount
  }

  static func inspectTorrent(
    _ torrent: Torrent,
    files: [TorrentFile]? = nil,
    profile: ServerProfile,
    homeDirectory: String = NSHomeDirectory(),
    maxFiles: Int = 2_000,
    maxDepth: Int = 16
  ) async -> HardlinkInspectionSummary {
    guard !Task.isCancelled else {
      return HardlinkInspectionSummary(
        availability: .unavailable,
        inspectedFileCount: 0,
        hardlinkedFileCount: 0,
        maxLinkCount: 0,
        sampleHardlinkedFiles: [],
        truncated: true
      )
    }

    let explicitFiles = (files?.isEmpty == false) ? files : nil
    let torrentFiles = torrent.files.isEmpty ? nil : torrent.files
    let effectiveFiles = explicitFiles ?? torrentFiles

    let work = Task.detached(priority: .utility) {
      let raw = inspectTorrentRawSync(
        torrentIndex: 0,
        downloadDir: torrent.downloadDir,
        torrentName: torrent.name,
        files: effectiveFiles,
        profile: profile,
        homeDirectory: homeDirectory,
        maxFiles: maxFiles,
        maxDepth: maxDepth
      )
      if raw.cancelled {
        return HardlinkInspectionSummary(
          availability: .unavailable,
          inspectedFileCount: 0,
          hardlinkedFileCount: 0,
          maxLinkCount: 0,
          sampleHardlinkedFiles: [],
          truncated: true
        )
      }
      switch raw.availability {
      case .unavailable:
        return HardlinkInspectionSummary(
          availability: .unavailable,
          inspectedFileCount: 0,
          hardlinkedFileCount: 0,
          maxLinkCount: 0,
          sampleHardlinkedFiles: [],
          truncated: raw.truncated
        )
      case .notFound:
        return HardlinkInspectionSummary(
          availability: .notFound,
          inspectedFileCount: 0,
          hardlinkedFileCount: 0,
          maxLinkCount: 0,
          sampleHardlinkedFiles: [],
          truncated: raw.truncated
        )
      case .inspected:
        let aggregated = aggregateRecords(raw.records)
        return HardlinkInspectionSummary(
          availability: .inspected,
          inspectedFileCount: raw.records.count,
          hardlinkedFileCount: aggregated.totalHardlinkedFiles,
          maxLinkCount: aggregated.maxLinkCount,
          sampleHardlinkedFiles: aggregated.samples,
          truncated: raw.truncated
        )
      }
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  static func inspectBatch(
    torrents: [Torrent],
    filesByTorrentID: [Int: [TorrentFile]] = [:],
    profile: ServerProfile,
    homeDirectory: String = NSHomeDirectory(),
    maxFilesPerTorrent: Int = 2_000,
    maxDepth: Int = 16
  ) async -> BatchHardlinkInspectionSummary {
    guard !torrents.isEmpty else { return .empty }
    guard !Task.isCancelled else {
      return BatchHardlinkInspectionSummary(
        totalInspectedFiles: 0,
        totalHardlinkedFiles: 0,
        hardlinkedTorrentCount: 0,
        maxLinkCount: 0,
        hasAnyInspected: false,
        hasUnavailableTargets: true,
        truncated: true,
        sampleHardlinkedFiles: []
      )
    }

    let work = Task.detached(priority: .utility) {
      var allRecords: [InspectedFileRecord] = []
      var hasAnyInspected = false
      var hasUnavailableTargets = false
      var truncated = false
      var cancelled = false

      for (index, torrent) in torrents.enumerated() {
        if Task.isCancelled {
          cancelled = true
          break
        }
        let explicitFiles = filesByTorrentID[torrent.id]
        let effectiveFiles =
          (explicitFiles?.isEmpty == false)
          ? explicitFiles
          : (torrent.files.isEmpty ? nil : torrent.files)

        let raw = inspectTorrentRawSync(
          torrentIndex: index,
          downloadDir: torrent.downloadDir,
          torrentName: torrent.name,
          files: effectiveFiles,
          profile: profile,
          homeDirectory: homeDirectory,
          maxFiles: maxFilesPerTorrent,
          maxDepth: maxDepth
        )

        if raw.cancelled {
          cancelled = true
          break
        }

        truncated = truncated || raw.truncated
        switch raw.availability {
        case .unavailable:
          hasUnavailableTargets = true
        case .notFound:
          break
        case .inspected:
          hasAnyInspected = true
          allRecords.append(contentsOf: raw.records)
        }
      }

      if cancelled {
        return BatchHardlinkInspectionSummary(
          totalInspectedFiles: 0,
          totalHardlinkedFiles: 0,
          hardlinkedTorrentCount: 0,
          maxLinkCount: 0,
          hasAnyInspected: false,
          hasUnavailableTargets: true,
          truncated: true,
          sampleHardlinkedFiles: []
        )
      }

      let aggregated = aggregateRecords(allRecords)
      return BatchHardlinkInspectionSummary(
        totalInspectedFiles: allRecords.count,
        totalHardlinkedFiles: aggregated.totalHardlinkedFiles,
        hardlinkedTorrentCount: aggregated.hardlinkedTorrentIndices.count,
        maxLinkCount: aggregated.maxLinkCount,
        hasAnyInspected: hasAnyInspected,
        hasUnavailableTargets: hasUnavailableTargets,
        truncated: truncated,
        sampleHardlinkedFiles: aggregated.samples
      )
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  // MARK: - Synchronous Off-Main Helpers

  private static func aggregateRecords(
    _ records: [InspectedFileRecord]
  ) -> (
    totalHardlinkedFiles: Int,
    hardlinkedTorrentIndices: Set<Int>,
    maxLinkCount: Int,
    samples: [String]
  ) {
    guard !records.isEmpty else {
      return (0, [], 0, [])
    }

    var distinctPathsByInode: [FileInodeKey: Set<String>] = [:]
    var minLinkCountByInode: [FileInodeKey: Int] = [:]

    for record in records {
      distinctPathsByInode[record.inodeKey, default: []].insert(record.canonicalPath)
      if let existingMin = minLinkCountByInode[record.inodeKey] {
        minLinkCountByInode[record.inodeKey] = min(existingMin, record.linkCount)
      } else {
        minLinkCountByInode[record.inodeKey] = record.linkCount
      }
    }

    var totalHardlinkedFiles = 0
    var hardlinkedTorrentIndices = Set<Int>()
    var maxExternalLinkCount = 0
    var samples: [String] = []

    for record in records {
      let distinctBatchPaths = distinctPathsByInode[record.inodeKey]?.count ?? 1
      let minObservedLinkCount = minLinkCountByInode[record.inodeKey] ?? record.linkCount
      if minObservedLinkCount > distinctBatchPaths {
        totalHardlinkedFiles += 1
        hardlinkedTorrentIndices.insert(record.torrentIndex)
        maxExternalLinkCount = max(maxExternalLinkCount, record.linkCount)
        if samples.count < maxSampleCount && !samples.contains(record.displayName) {
          samples.append(record.displayName)
        }
      }
    }

    let finalMaxLinkCount = totalHardlinkedFiles > 0 ? maxExternalLinkCount : 1
    return (totalHardlinkedFiles, hardlinkedTorrentIndices, finalMaxLinkCount, samples)
  }

  private static func inspectTorrentRawSync(
    torrentIndex: Int,
    downloadDir: String,
    torrentName: String,
    files: [TorrentFile]?,
    profile: ServerProfile,
    homeDirectory: String,
    maxFiles: Int,
    maxDepth: Int
  ) -> TorrentRawInspection {
    guard !Task.isCancelled else {
      return TorrentRawInspection(
        availability: .unavailable,
        records: [],
        truncated: true,
        cancelled: true
      )
    }
    guard
      let baseDirectory = LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: downloadDir,
        profile: profile,
        homeDirectory: homeDirectory
      )
    else {
      return TorrentRawInspection(
        availability: .unavailable,
        records: [],
        truncated: false,
        cancelled: false
      )
    }

    var isBaseDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: baseDirectory.path, isDirectory: &isBaseDir),
      isBaseDir.boolValue,
      let preResolvedBase = LocalFilePathResolver.preResolveBaseDirectory(baseDirectory)
    else {
      return TorrentRawInspection(
        availability: .unavailable,
        records: [],
        truncated: false,
        cancelled: false
      )
    }

    if let files, !files.isEmpty {
      return inspectKnownFileList(
        files,
        within: preResolvedBase,
        torrentIndex: torrentIndex,
        maxFiles: maxFiles
      )
    }

    guard
      let rootResolved = LocalFilePathResolver.resolveRelativePathWithCanonical(
        torrentName,
        within: preResolvedBase
      )
    else {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: false,
        cancelled: false
      )
    }
    return inspectUnlistedRoot(
      rootResolved,
      torrentIndex: torrentIndex,
      maxFiles: maxFiles,
      maxDepth: maxDepth
    )
  }

  private static func inspectKnownFileList(
    _ files: [TorrentFile],
    within preResolvedBase: LocalFilePathResolver.ResolvedBaseDirectory,
    torrentIndex: Int,
    maxFiles: Int
  ) -> TorrentRawInspection {
    var records: [InspectedFileRecord] = []
    var attemptedEntries = 0
    var inspectedFiles = 0
    var truncated = false
    var cancelled = false
    let limit = max(1, maxFiles)

    for file in files {
      if Task.isCancelled {
        cancelled = true
        break
      }
      if inspectedFiles >= limit || attemptedEntries >= limit {
        truncated = true
        break
      }
      attemptedEntries += 1
      guard
        let resolved = LocalFilePathResolver.resolveRelativePathWithCanonical(
          file.name,
          within: preResolvedBase
        )
      else {
        continue
      }
      guard let statResult = regularFileStat(atPath: resolved.url.path) else {
        continue
      }
      inspectedFiles += 1
      records.append(
        InspectedFileRecord(
          torrentIndex: torrentIndex,
          inodeKey: statResult.inodeKey,
          canonicalPath: resolved.canonicalURL.path,
          linkCount: statResult.linkCount,
          displayName: resolved.url.lastPathComponent
        )
      )
    }

    if cancelled {
      return TorrentRawInspection(
        availability: .unavailable,
        records: [],
        truncated: true,
        cancelled: true
      )
    }

    guard !records.isEmpty else {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: truncated,
        cancelled: false
      )
    }
    return TorrentRawInspection(
      availability: .inspected,
      records: records,
      truncated: truncated,
      cancelled: false
    )
  }

  private static func inspectUnlistedRoot(
    _ rootResolved: (url: URL, canonicalURL: URL),
    torrentIndex: Int,
    maxFiles: Int,
    maxDepth: Int
  ) -> TorrentRawInspection {
    var rootStat = stat()
    guard Darwin.lstat(rootResolved.url.path, &rootStat) == 0 else {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: false,
        cancelled: false
      )
    }

    let rootType = rootStat.st_mode & S_IFMT
    if rootType == S_IFLNK {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: false,
        cancelled: false
      )
    }
    if rootType == S_IFREG {
      let record = InspectedFileRecord(
        torrentIndex: torrentIndex,
        inodeKey: FileInodeKey(device: rootStat.st_dev, inode: rootStat.st_ino),
        canonicalPath: rootResolved.canonicalURL.path,
        linkCount: Int(rootStat.st_nlink),
        displayName: rootResolved.url.lastPathComponent
      )
      return TorrentRawInspection(
        availability: .inspected,
        records: [record],
        truncated: false,
        cancelled: false
      )
    }
    guard rootType == S_IFDIR else {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: false,
        cancelled: false
      )
    }

    var records: [InspectedFileRecord] = []
    var attemptedEntries = 0
    var inspectedFiles = 0
    var truncated = false
    var cancelled = false

    let limit = max(1, maxFiles)
    let depthLimit = max(0, maxDepth)
    var stack: [(url: URL, canonicalURL: URL, depth: Int)] = [
      (rootResolved.url, rootResolved.canonicalURL, 0)
    ]
    let fileManager = FileManager.default

    while let current = stack.popLast() {
      if Task.isCancelled {
        cancelled = true
        break
      }
      guard
        let children = try? fileManager.contentsOfDirectory(
          at: current.url,
          includingPropertiesForKeys: nil,
          options: []
        )
      else {
        continue
      }

      for child in children {
        if Task.isCancelled {
          cancelled = true
          break
        }
        if inspectedFiles >= limit || attemptedEntries >= limit {
          truncated = true
          break
        }
        attemptedEntries += 1

        var childStat = stat()
        guard Darwin.lstat(child.path, &childStat) == 0 else { continue }
        let fileType = childStat.st_mode & S_IFMT

        if fileType == S_IFREG {
          let childCanonical = current.canonicalURL.appendingPathComponent(
            child.lastPathComponent,
            isDirectory: false
          )
          inspectedFiles += 1
          records.append(
            InspectedFileRecord(
              torrentIndex: torrentIndex,
              inodeKey: FileInodeKey(device: childStat.st_dev, inode: childStat.st_ino),
              canonicalPath: childCanonical.path,
              linkCount: Int(childStat.st_nlink),
              displayName: child.lastPathComponent
            )
          )
        } else if fileType == S_IFDIR {
          if current.depth < depthLimit {
            let childCanonical = current.canonicalURL.appendingPathComponent(
              child.lastPathComponent,
              isDirectory: true
            )
            stack.append((child, childCanonical, current.depth + 1))
          } else {
            truncated = true
          }
        }
      }

      if truncated || cancelled { break }
    }

    if cancelled {
      return TorrentRawInspection(
        availability: .unavailable,
        records: [],
        truncated: true,
        cancelled: true
      )
    }

    guard !records.isEmpty else {
      return TorrentRawInspection(
        availability: .notFound,
        records: [],
        truncated: truncated,
        cancelled: false
      )
    }
    return TorrentRawInspection(
      availability: .inspected,
      records: records,
      truncated: truncated,
      cancelled: false
    )
  }
}
