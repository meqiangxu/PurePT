import Darwin
import Foundation

/// Reasons why deleting a torrent's local payload may affect another torrent on the same server.
public enum CrossSeedCollisionReason: Equatable, Hashable, Sendable {
  /// Sibling torrent shares the same BitTorrent info hash.
  case matchingInfoHash
  /// Sibling torrent shares the exact payload root directory or file path.
  case identicalPayloadPath(String)
  /// Sibling torrent shares one or more individual file paths.
  case overlappingFilePaths(samplePaths: [String], totalCount: Int)

  /// Localized short badge label describing the collision reason.
  public var localizedBadgeLabel: String {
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
public struct CrossSeedCollision: Identifiable, Equatable, Hashable, Sendable {
  /// Canonical identifier of the sibling torrent.
  public let id: TorrentID
  /// Sibling torrent sharing payload data with removal targets.
  public let siblingTorrent: Torrent
  /// Canonical IDs of removal targets colliding with this sibling.
  public let affectedTargetIDs: [TorrentID]
  /// Detected collision reasons.
  public let reasons: [CrossSeedCollisionReason]

  /// Creates a `CrossSeedCollision`.
  public init(
    id: TorrentID,
    siblingTorrent: Torrent,
    affectedTargetIDs: [TorrentID],
    reasons: [CrossSeedCollisionReason]
  ) {
    self.id = id
    self.siblingTorrent = siblingTorrent
    self.affectedTargetIDs = affectedTargetIDs
    self.reasons = reasons
  }

  fileprivate var isActiveSibling: Bool {
    siblingTorrent.status.isSeedingGroup || siblingTorrent.isActive
  }

  fileprivate static func displayOrder(_ lhs: Self, _ rhs: Self) -> Bool {
    if lhs.isActiveSibling != rhs.isActiveSibling {
      return lhs.isActiveSibling
    }
    let nameOrder = lhs.siblingTorrent.name.localizedCaseInsensitiveCompare(
      rhs.siblingTorrent.name
    )
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    return lhs.id < rhs.id
  }
}

/// Summary of cross-seed collisions detected across non-target torrents on the same server.
public struct CrossSeedCollisionReport: Equatable, Sendable {
  /// Detected sibling collisions.
  public let collisions: [CrossSeedCollision]

  /// Creates a `CrossSeedCollisionReport`.
  public init(collisions: [CrossSeedCollision]) {
    self.collisions = collisions
  }

  /// True when at least one sibling collision was detected.
  public var hasCollisions: Bool {
    !collisions.isEmpty
  }

  /// Count of colliding sibling torrents.
  public var affectedSiblingCount: Int {
    collisions.count
  }

  /// Refreshes display data for unchanged payloads without repeating path detection.
  public func refreshingSiblings(_ lookup: (TorrentID, Int?) -> Torrent?) -> Self {
    var needsSort = false
    var updated = collisions.map { collision in
      guard let sibling = lookup(collision.id, collision.siblingTorrent.transmissionID) else {
        return collision
      }
      let live = CrossSeedCollision(
        id: collision.id,
        siblingTorrent: sibling,
        affectedTargetIDs: collision.affectedTargetIDs,
        reasons: collision.reasons
      )
      if live.isActiveSibling != collision.isActiveSibling {
        needsSort = true
      }
      return live
    }
    if needsSort {
      updated.sort(by: CrossSeedCollision.displayOrder)
    }
    return Self(collisions: updated)
  }

  /// Empty collision report with no collisions.
  public static let empty = CrossSeedCollisionReport(collisions: [])
}

/// Result of fetching candidate target and sibling file lists for cross-seed collision checks.
public struct CollisionFileFetchResult: Equatable, Sendable {
  /// Outcome status of the file-list RPC probe.
  public enum Status: Equatable, Sendable {
    /// No candidates required RPC file inspection.
    case skippedNoCandidates
    /// RPC file inspection succeeded.
    case succeeded
    /// A requested torrent or its file list was missing from the response.
    case incomplete
    /// RPC file inspection failed with a redacted error message.
    case failed(String)
    /// Daemon was disconnected before inspection could run.
    case disconnected
    /// Active server profile changed while inspection was in flight.
    case staleEpoch
  }

  /// File lists keyed by canonical `TorrentID`.
  public let filesByTorrentID: [TorrentID: [TorrentFile]]
  /// Probe outcome status.
  public let status: Status
  /// Total candidate torrent count queried.
  public let requestedCandidateCount: Int
  /// True when sibling inspection was capped below total compatible siblings.
  public let truncatedSiblings: Bool

  /// Creates a `CollisionFileFetchResult`.
  public init(
    filesByTorrentID: [TorrentID: [TorrentFile]],
    status: Status,
    requestedCandidateCount: Int,
    truncatedSiblings: Bool
  ) {
    self.filesByTorrentID = filesByTorrentID
    self.status = status
    self.requestedCandidateCount = requestedCandidateCount
    self.truncatedSiblings = truncatedSiblings
  }

  /// Only complete inspection of every candidate can clear a deletion.
  public var didFailClosed: Bool {
    guard !truncatedSiblings else { return true }
    switch status {
    case .failed, .disconnected, .staleEpoch, .incomplete:
      return true
    case .skippedNoCandidates:
      return requestedCandidateCount != 0
    case .succeeded:
      return filesByTorrentID.count != requestedCandidateCount
        || filesByTorrentID.values.contains(where: \.isEmpty)
    }
  }
}

/// Pure, unit-testable safety policy for `RemoveTorrentConfirmationSheet`.
public enum RemovalConfirmationPolicy: Sendable {
  /// Returns true when the confirmation button must remain disabled.
  public static func isConfirmDisabled(
    torrentCount: Int,
    deleteLocalData: Bool,
    isProbingSafety: Bool
  ) -> Bool {
    torrentCount == 0 || (deleteLocalData && isProbingSafety)
  }

  /// Returns true when `deleteLocalData` should be unchecked automatically for safety.
  public static func shouldAutoDisableDeleteLocalData(
    requiresRemovalWarning: Bool,
    hasCollisions: Bool,
    collisionProbeDidFail: Bool
  ) -> Bool {
    requiresRemovalWarning || hasCollisions || collisionProbeDidFail
  }

  /// Returns true when all safety checks passed and deleting local data is cleared.
  public static func shouldShowGreenReclaimClearedBanner(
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

  /// Returns true when the non-H&R reclaim estimate banner should display `estimatedBytes`.
  public static func shouldShowReclaimEstimateBanner(
    defaultDeleteLocalData: Bool,
    deleteLocalData: Bool,
    isProbingSafety: Bool,
    collisionProbeDidFail: Bool,
    hasCollisions: Bool,
    hasProtectedCollidingSiblings: Bool,
    estimatedBytes: Int64?
  ) -> Bool {
    guard let estimatedBytes, estimatedBytes > 0 else { return false }
    return defaultDeleteLocalData
      && deleteLocalData
      && !isProbingSafety
      && !collisionProbeDidFail
      && !hasCollisions
      && !hasProtectedCollidingSiblings
  }
}

/// Selected target and prioritized sibling IDs for RPC file-list inspection.
public struct FileInspectionCandidateSelection: Equatable, Sendable {
  /// Target torrent IDs missing file lists.
  public let targetIDs: [TorrentID]
  /// Prioritized compatible sibling torrent IDs missing file lists.
  public let siblingIDs: [TorrentID]
  /// Total compatible siblings found before applying `maxSiblings`.
  public let totalCompatibleSiblings: Int
  /// A target or compatible sibling has paths the detector cannot inspect.
  public let hasUninspectablePaths: Bool

  /// Creates a `FileInspectionCandidateSelection`.
  public init(
    targetIDs: [TorrentID],
    siblingIDs: [TorrentID],
    totalCompatibleSiblings: Int,
    hasUninspectablePaths: Bool = false
  ) {
    self.targetIDs = targetIDs
    self.siblingIDs = siblingIDs
    self.totalCompatibleSiblings = totalCompatibleSiblings
    self.hasUninspectablePaths = hasUninspectablePaths
  }

  /// True when compatible siblings exceeded the selection cap.
  public var truncatedSiblings: Bool {
    totalCompatibleSiblings > siblingIDs.count
  }

  /// Combined target and sibling IDs to inspect.
  public var allIDs: [TorrentID] {
    targetIDs + siblingIDs
  }
}

/// Detects cross-seeded or path-overlapping sibling torrents before local data deletion.
public enum PayloadCollisionDetector: Sendable {
  /// A partial file list cannot establish that two payloads are disjoint.
  public static func canInspectFiles(_ files: [TorrentFile]) -> Bool {
    !files.isEmpty && files.allSatisfy { sanitizedRelativeComponents($0.name) != nil }
  }

  /// Validates every relative file path using the path semantics inferred from `downloadDir`.
  public static func canInspectFiles(_ files: [TorrentFile], downloadDir: String) -> Bool {
    guard let parsedDir = parseDirectoryPath(downloadDir) else { return false }
    return canInspectFiles(files, isWindowsPath: parsedDir.isCaseInsensitive)
  }

  /// Detects infohash, payload root, and file-path collisions between `targets` and `allTorrents`.
  public static func detectCollisions(
    targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> CrossSeedCollisionReport {
    detectCollisions(
      targets: targets,
      allTorrents: allTorrents,
      filesByTorrentID: filesByTorrentID,
      checkCancellation: {}
    )
  }

  /// Stops a scan if the supplied check throws, without returning partial collision data.
  public static func detectCollisions(
    targets: [Torrent],
    allTorrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:],
    checkCancellation: () throws -> Void
  ) rethrows -> CrossSeedCollisionReport {
    try checkCancellation()
    guard !targets.isEmpty, !allTorrents.isEmpty else {
      return .empty
    }

    let targetIdentities = Set(
      targets.map { TargetIdentity(id: $0.id, transmissionID: $0.transmissionID) }
    )
    let candidates = allTorrents.filter {
      !targetIdentities.contains(TargetIdentity(id: $0.id, transmissionID: $0.transmissionID))
    }
    guard !candidates.isEmpty else {
      return .empty
    }

    let doubleSlashMode = resolveDoubleSlashMode(for: targets + candidates)
    let targetDescriptors = try targets.map {
      try makeDescriptor(
        for: $0,
        filesByTorrentID: filesByTorrentID,
        doubleSlashMode: doubleSlashMode,
        checkCancellation: checkCancellation
      )
    }

    var targetsByHash: [String: [Int]] = [:]
    var targetsByRoot: [String: [Int]] = [:]
    var targetsByFilePath: [String: [Int]] = [:]
    var targetsByAncestorOfFilePath: [String: AncestorBucket] = [:]
    var unloadedTargetsByRoot: [String: [Int]] = [:]
    var unloadedTargetsByAncestorOfRoot: [String: AncestorBucket] = [:]

    for (index, target) in targetDescriptors.enumerated() {
      try checkCancellation()
      if let hash = target.normalizedHash {
        targetsByHash[hash, default: []].append(index)
      }
      let isUnloaded = target.resolvedFilePaths.isEmpty
      for root in target.payloadRoots {
        try checkCancellation()
        targetsByRoot[root, default: []].append(index)
        if isUnloaded {
          unloadedTargetsByRoot[root, default: []].append(index)
          forEachStrictAncestor(of: root) { ancestor in
            unloadedTargetsByAncestorOfRoot[ancestor, default: AncestorBucket()].append(
              targetIndex: index,
              path: root
            )
          }
        }
      }
      for filePath in target.resolvedFilePaths {
        try checkCancellation()
        targetsByFilePath[filePath, default: []].append(index)
        forEachStrictAncestor(of: filePath) { ancestor in
          targetsByAncestorOfFilePath[ancestor, default: AncestorBucket()].append(
            targetIndex: index,
            path: filePath
          )
        }
      }
    }

    var collisions: [CrossSeedCollision] = []
    for candidate in candidates {
      let candidateDescriptor = try makeDescriptor(
        for: candidate,
        filesByTorrentID: filesByTorrentID,
        doubleSlashMode: doubleSlashMode,
        checkCancellation: checkCancellation
      )
      var matchedTargetIndices: Set<Int> = []
      var hasHashMatch = false
      var overlappingPaths: Set<String> = []

      if let candidateHash = candidateDescriptor.normalizedHash,
        let hashTargets = targetsByHash[candidateHash]
      {
        hasHashMatch = true
        matchedTargetIndices.formUnion(hashTargets)
      }

      for root in candidateDescriptor.payloadRoots {
        try checkCancellation()
        if let rootTargets = targetsByRoot[root] {
          matchedTargetIndices.formUnion(rootTargets)
        }
      }

      if !candidateDescriptor.resolvedFilePaths.isEmpty {
        for filePath in candidateDescriptor.resolvedFilePaths {
          try checkCancellation()
          var matchedFile = false
          if let loadedTargets = targetsByFilePath[filePath] {
            matchedTargetIndices.formUnion(loadedTargets)
            matchedFile = true
          }
          if let unloadedExact = unloadedTargetsByRoot[filePath] {
            matchedTargetIndices.formUnion(unloadedExact)
            matchedFile = true
          }
          if !unloadedTargetsByRoot.isEmpty {
            forEachStrictAncestor(of: filePath) { ancestor in
              if let unloadedParent = unloadedTargetsByRoot[ancestor] {
                matchedTargetIndices.formUnion(unloadedParent)
                matchedFile = true
              }
            }
          }
          if let unloadedChild = unloadedTargetsByAncestorOfRoot[filePath] {
            matchedTargetIndices.formUnion(unloadedChild.targetIndices)
            matchedFile = true
          }
          if matchedFile {
            overlappingPaths.insert(filePath)
          }
        }
      } else {
        for root in candidateDescriptor.payloadRoots {
          if let exactFiles = targetsByFilePath[root] {
            matchedTargetIndices.formUnion(exactFiles)
            overlappingPaths.insert(root)
          }
          if let childFileBucket = targetsByAncestorOfFilePath[root] {
            matchedTargetIndices.formUnion(childFileBucket.targetIndices)
            overlappingPaths.formUnion(childFileBucket.paths)
          }
          if !targetsByFilePath.isEmpty || !unloadedTargetsByRoot.isEmpty {
            forEachStrictAncestor(of: root) { ancestor in
              if let parentFiles = targetsByFilePath[ancestor] {
                matchedTargetIndices.formUnion(parentFiles)
                overlappingPaths.insert(ancestor)
              }
              if let unloadedParents = unloadedTargetsByRoot[ancestor] {
                matchedTargetIndices.formUnion(unloadedParents)
                overlappingPaths.insert(root)
              }
            }
          }
          if let unloadedChildren = unloadedTargetsByAncestorOfRoot[root] {
            matchedTargetIndices.formUnion(unloadedChildren.targetIndices)
            overlappingPaths.formUnion(unloadedChildren.paths)
          }
        }
      }

      guard !matchedTargetIndices.isEmpty else { continue }

      let sortedIndices = matchedTargetIndices.sorted()
      let matchedTargetIDs = sortedIndices.map { targetDescriptors[$0].torrent.id }
      var matchedPayloadPath: String?
      for idx in sortedIndices {
        let commonRoots = targetDescriptors[idx].payloadRoots.intersection(
          candidateDescriptor.payloadRoots
        )
        if let firstRoot = commonRoots.sorted().first {
          matchedPayloadPath = firstRoot
          break
        }
      }

      var reasons: [CrossSeedCollisionReason] = []
      if hasHashMatch {
        reasons.append(.matchingInfoHash)
      }
      if let matchedPayloadPath {
        reasons.append(.identicalPayloadPath(matchedPayloadPath))
      }
      if !overlappingPaths.isEmpty {
        reasons.append(
          .overlappingFilePaths(
            samplePaths: try samplePaths(
              from: overlappingPaths, checkCancellation: checkCancellation
            ),
            totalCount: overlappingPaths.count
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

    try checkCancellation()
    collisions.sort(by: CrossSeedCollision.displayOrder)
    try checkCancellation()

    return CrossSeedCollisionReport(collisions: collisions)
  }

  /// Returns target and prioritized sibling torrent IDs lacking `files` whose `downloadDir`
  /// may overlap, decoupling target inspection from the sibling cap.
  public static func selectCandidateIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxSiblings: Int = 200
  ) -> FileInspectionCandidateSelection {
    selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: maxSiblings,
      checkCancellation: {}
    )
  }

  /// Returns target and prioritized sibling torrent IDs lacking `files` while stopping
  /// if `checkCancellation` throws.
  public static func selectCandidateIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxSiblings: Int = 200,
    checkCancellation: () throws -> Void
  ) rethrows -> FileInspectionCandidateSelection {
    try checkCancellation()
    guard !targets.isEmpty else {
      return FileInspectionCandidateSelection(
        targetIDs: [],
        siblingIDs: [],
        totalCompatibleSiblings: 0
      )
    }

    let doubleSlashMode = resolveDoubleSlashMode(for: allTorrents + targets)
    var targetIDs: [TorrentID] = []
    var seenTargetIDs = Set<TorrentID>()
    var targetTrie = InspectionTargetTrie()
    var hasValidTarget = false
    var hasUninspectablePaths = (doubleSlashMode == .ambiguous)

    for (targetIndex, target) in targets.enumerated() {
      if targetIndex & 63 == 0 {
        try checkCancellation()
      }
      guard let parsedDir = parseDirectoryPath(target.downloadDir, doubleSlashMode: doubleSlashMode)
      else {
        hasUninspectablePaths = true
        continue
      }
      hasValidTarget = true
      if target.files.isEmpty, seenTargetIDs.insert(target.id).inserted {
        targetIDs.append(target.id)
      }
      let positiveTotalSize: Int64? = target.totalSize > 0 ? target.totalSize : nil
      let nodeIndex = targetTrie.insert(
        dirComponents: parsedDir.components,
        positiveTotalSize: positiveTotalSize
      )
      let trimmedName = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if let rootName = sanitizedSingleComponent(trimmedName) {
        let folded = parsedDir.isCaseInsensitive ? rootName.lowercased() : rootName
        targetTrie.insertRootName(folded, at: nodeIndex)
      }
      for (fileIndex, file) in target.files.enumerated() {
        if fileIndex & 255 == 0 {
          try checkCancellation()
        }
        guard
          let relComponents = sanitizedRelativeComponents(
            file.name, isWindowsPath: parsedDir.isCaseInsensitive
          ),
          let topLevel = relComponents.first
        else {
          hasUninspectablePaths = true
          continue
        }
        let folded = parsedDir.isCaseInsensitive ? topLevel.lowercased() : topLevel
        targetTrie.insertRootName(folded, at: nodeIndex)
      }
    }

    guard hasValidTarget else {
      return FileInspectionCandidateSelection(
        targetIDs: targetIDs,
        siblingIDs: [],
        totalCompatibleSiblings: 0,
        hasUninspectablePaths: hasUninspectablePaths
      )
    }

    let targetIdentities = Set(
      targets.map { TargetIdentity(id: $0.id, transmissionID: $0.transmissionID) }
    )
    var seenSiblingIDs = Set<TorrentID>()
    var rankedSiblings: [(id: TorrentID, tier: Int, index: Int)] = []

    for (index, candidate) in allTorrents.enumerated()
    where !targetIdentities.contains(
      TargetIdentity(id: candidate.id, transmissionID: candidate.transmissionID)
    ) {
      if index & 255 == 0 {
        try checkCancellation()
      }
      guard
        let parsedCandidateDir = parseDirectoryPath(
          candidate.downloadDir, doubleSlashMode: doubleSlashMode
        )
      else {
        hasUninspectablePaths = true
        continue
      }
      let candidateComponents = parsedCandidateDir.components
      if !candidate.files.isEmpty {
        if targetTrie.hasNestingCompatibleTarget(for: candidateComponents),
          !canInspectFiles(candidate.files, isWindowsPath: parsedCandidateDir.isCaseInsensitive)
        {
          hasUninspectablePaths = true
        }
        continue
      }

      let trimmedCandidateName = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let candidateRootName = sanitizedSingleComponent(trimmedCandidateName).map { name in
        parsedDirFolded(name, isCaseInsensitive: parsedCandidateDir.isCaseInsensitive)
      }
      let positiveCandidateSize: Int64? = candidate.totalSize > 0 ? candidate.totalSize : nil

      if let bestTier = targetTrie.bestTier(
        for: candidateComponents,
        candidateRootName: candidateRootName,
        positiveCandidateSize: positiveCandidateSize
      ), seenSiblingIDs.insert(candidate.id).inserted {
        rankedSiblings.append((id: candidate.id, tier: bestTier, index: index))
      }
    }

    try checkCancellation()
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
      totalCompatibleSiblings: rankedSiblings.count,
      hasUninspectablePaths: hasUninspectablePaths
    )
  }

  /// Returns target and sibling torrent IDs lacking `files` whose `downloadDir` may overlap.
  public static func candidateSiblingIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxCandidates: Int = 200
  ) -> [TorrentID] {
    guard maxCandidates > 0 else { return [] }
    return selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: maxCandidates
    ).allIDs
  }

  /// Groups torrents that share info hash, payload roots, file paths, or nested payload paths
  /// in O(N log N) time using Union-Find and a component-sorted prefix sweep.
  public static func payloadGroups(
    for torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> [TorrentID: TorrentID] {
    payloadGroups(for: torrents, filesByTorrentID: filesByTorrentID, checkCancellation: {})
  }

  /// Groups torrents while stopping if `checkCancellation` throws.
  public static func payloadGroups(
    for torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:],
    checkCancellation: () throws -> Void
  ) rethrows -> [TorrentID: TorrentID] {
    try checkCancellation()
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

    let doubleSlashMode = resolveDoubleSlashMode(for: torrents)
    var firstByHash: [String: Int] = [:]
    var firstByRoot: [String: Int] = [:]
    var firstByFilePath: [String: Int] = [:]
    var sweepEntries: [(components: [String], torrentIndex: Int, isUnloadedRoot: Bool)] = []

    for (index, torrent) in torrents.enumerated() {
      try checkCancellation()
      let descriptor = try makeDescriptor(
        for: torrent,
        filesByTorrentID: filesByTorrentID,
        doubleSlashMode: doubleSlashMode,
        checkCancellation: checkCancellation
      )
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

    try checkCancellation()
    sweepEntries.sort { lhs, rhs in
      lhs.components.lexicographicallyPrecedes(rhs.components)
    }

    var ancestorStack: [(components: [String], torrentIndex: Int, isUnloadedRoot: Bool)] = []
    for entry in sweepEntries {
      try checkCancellation()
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

    try checkCancellation()
    var minTorrentIDByRoot: [Int: TorrentID] = [:]
    for (index, torrent) in torrents.enumerated() {
      let root = find(index)
      if let currentMin = minTorrentIDByRoot[root] {
        minTorrentIDByRoot[root] = min(currentMin, torrent.id)
      } else {
        minTorrentIDByRoot[root] = torrent.id
      }
    }

    try checkCancellation()
    var groupsByTorrentID: [TorrentID: TorrentID] = [:]
    groupsByTorrentID.reserveCapacity(torrents.count)
    for (index, torrent) in torrents.enumerated() {
      try checkCancellation()
      let root = find(index)
      groupsByTorrentID[torrent.id] = minTorrentIDByRoot[root] ?? torrent.id
    }
    return groupsByTorrentID
  }

  // MARK: - Private Normalization Helpers

  private struct AncestorBucket {
    var targetIndices: [Int] = []
    var paths: [String] = []

    mutating func append(targetIndex: Int, path: String) {
      if targetIndices.last != targetIndex {
        targetIndices.append(targetIndex)
      }
      paths.append(path)
    }
  }

  private static func parsedDirFolded(_ name: String, isCaseInsensitive: Bool) -> String {
    isCaseInsensitive ? name.lowercased() : name
  }

  /// Arena-backed prefix trie indexing target directories, root names, and sizes for O(depth)
  /// candidate compatibility and priority tier queries without quadratic scans.
  private struct InspectionTargetTrie {
    private struct Node {
      var children: [String: Int] = [:]
      var hasTarget = false
      var targetRootNames: Set<String> = []
      var targetSizes: Set<Int64> = []
      var hasStrictDescendantTarget = false
      var strictDescendantSizes: Set<Int64> = []
    }

    private var nodes: [Node] = [Node()]

    mutating func insert(dirComponents: [String], positiveTotalSize: Int64?) -> Int {
      var nodeIndex = 0
      for component in dirComponents {
        nodes[nodeIndex].hasStrictDescendantTarget = true
        if let positiveTotalSize {
          nodes[nodeIndex].strictDescendantSizes.insert(positiveTotalSize)
        }
        if let next = nodes[nodeIndex].children[component] {
          nodeIndex = next
        } else {
          let next = nodes.count
          nodes.append(Node())
          nodes[nodeIndex].children[component] = next
          nodeIndex = next
        }
      }
      nodes[nodeIndex].hasTarget = true
      if let positiveTotalSize {
        nodes[nodeIndex].targetSizes.insert(positiveTotalSize)
      }
      return nodeIndex
    }

    mutating func insertRootName(_ rootName: String, at nodeIndex: Int) {
      nodes[nodeIndex].targetRootNames.insert(rootName)
    }

    func hasNestingCompatibleTarget(for candidateComponents: [String]) -> Bool {
      var nodeIndex = 0
      for component in candidateComponents {
        if nodes[nodeIndex].hasTarget {
          return true
        }
        guard let next = nodes[nodeIndex].children[component] else {
          return false
        }
        nodeIndex = next
      }
      return nodes[nodeIndex].hasTarget || nodes[nodeIndex].hasStrictDescendantTarget
    }

    func bestTier(
      for candidateComponents: [String],
      candidateRootName: String?,
      positiveCandidateSize: Int64?
    ) -> Int? {
      var nodeIndex = 0
      var bestTier: Int?

      for component in candidateComponents {
        let node = nodes[nodeIndex]
        if node.hasTarget {
          if node.targetRootNames.contains(component) {
            return 0
          }
          let matchesSize = positiveCandidateSize.map { node.targetSizes.contains($0) } ?? false
          let tier = matchesSize ? 1 : 2
          bestTier = bestTier.map { min($0, tier) } ?? tier
        }
        guard let next = node.children[component] else {
          return bestTier
        }
        nodeIndex = next
      }

      let node = nodes[nodeIndex]
      if node.hasTarget {
        let matchesSize = positiveCandidateSize.map { node.targetSizes.contains($0) } ?? false
        let tier = matchesSize ? 3 : 4
        bestTier = bestTier.map { min($0, tier) } ?? tier
      }
      if node.hasStrictDescendantTarget {
        if let candidateRootName, node.children[candidateRootName] != nil {
          return 0
        }
        let matchesSize =
          positiveCandidateSize.map { node.strictDescendantSizes.contains($0) } ?? false
        let tier = matchesSize ? 1 : 2
        bestTier = bestTier.map { min($0, tier) } ?? tier
      }
      return bestTier
    }
  }

  private struct TargetIdentity: Hashable {
    let id: TorrentID
    let transmissionID: Int?
  }

  private struct TorrentPayloadDescriptor {
    let torrent: Torrent
    let normalizedHash: String?
    let payloadRoots: Set<String>
    let resolvedFilePaths: Set<String>
  }

  private enum DoubleSlashMode {
    case unc
    case posix
    case ambiguous
  }

  private struct ParsedDirectoryPath {
    let normalizedPath: String
    let components: [String]
    let isCaseInsensitive: Bool
  }

  private static func resolveDoubleSlashMode(for torrents: [Torrent]) -> DoubleSlashMode {
    var hasAmbiguousDoubleSlash = false
    var hasSingleSlashPOSIX = false
    var hasWindowsPath = false

    for torrent in torrents {
      let trimmed = torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix("\\\\") || hasWindowsDrivePrefix(trimmed) {
        hasWindowsPath = true
      } else if trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") {
        if trimmed.contains("\\") {
          hasWindowsPath = true
        } else {
          hasAmbiguousDoubleSlash = true
        }
      } else if trimmed.hasPrefix("/"), !hasLeadingMixedSlashPrefix(trimmed) {
        hasSingleSlashPOSIX = true
      }
      if hasAmbiguousDoubleSlash && hasSingleSlashPOSIX && hasWindowsPath {
        return .ambiguous
      }
    }

    if hasAmbiguousDoubleSlash && hasSingleSlashPOSIX {
      return hasWindowsPath ? .ambiguous : .posix
    }
    return .unc
  }

  private static func hasLeadingMixedSlashPrefix(_ path: String) -> Bool {
    guard path.hasPrefix("/") else { return false }
    guard let firstNonForwardSlash = path.firstIndex(where: { $0 != "/" }) else {
      return false
    }
    return path[firstNonForwardSlash] == "\\"
  }

  private static func canInspectFiles(_ files: [TorrentFile], isWindowsPath: Bool) -> Bool {
    !files.isEmpty
      && files.allSatisfy {
        sanitizedRelativeComponents($0.name, isWindowsPath: isWindowsPath) != nil
      }
  }

  private static func forEachStrictAncestor(of path: String, _ body: (String) -> Void) {
    guard path.count > 1 else { return }

    if hasWindowsDriveRootPrefix(path) {
      let rootEnd = path.index(path.startIndex, offsetBy: 3)
      guard rootEnd < path.endIndex else { return }
      body(String(path[..<rootEnd]))
      var index = rootEnd
      while index < path.endIndex {
        if path[index] == "/" {
          body(String(path[..<index]))
        }
        index = path.index(after: index)
      }
      return
    }

    if path.hasPrefix("//"), !path.hasPrefix("///") {
      let afterPrefix = path.index(path.startIndex, offsetBy: 2)
      guard let serverSlash = path[afterPrefix...].firstIndex(of: "/") else { return }
      let afterServer = path.index(after: serverSlash)
      guard let shareSlash = path[afterServer...].firstIndex(of: "/") else { return }
      var index = shareSlash
      while index < path.endIndex {
        if path[index] == "/" {
          body(String(path[..<index]))
        }
        index = path.index(after: index)
      }
      return
    }

    var index = path.startIndex
    while index < path.endIndex {
      if path[index] == "/" {
        body(index == path.startIndex ? "/" : String(path[..<index]))
      }
      index = path.index(after: index)
    }
  }

  private static func samplePaths(
    from paths: Set<String>, limit: Int = 3, checkCancellation: () throws -> Void
  ) rethrows -> [String] {
    guard limit > 0 else { return [] }
    guard paths.count > limit else { return paths.sorted() }
    var smallest: [String] = []
    smallest.reserveCapacity(limit + 1)
    for path in paths {
      try checkCancellation()
      if smallest.count == limit, let last = smallest.last, path >= last {
        continue
      }
      let insertIndex = smallest.firstIndex(where: { path < $0 }) ?? smallest.count
      smallest.insert(path, at: insertIndex)
      if smallest.count > limit {
        smallest.removeLast()
      }
    }
    return smallest
  }

  private static func makeDescriptor(
    for torrent: Torrent,
    filesByTorrentID: [TorrentID: [TorrentFile]],
    doubleSlashMode: DoubleSlashMode = .unc,
    checkCancellation: () throws -> Void
  ) rethrows -> TorrentPayloadDescriptor {
    try checkCancellation()
    let trimmedHash = torrent.hashString.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let normalizedHash = trimmedHash.isEmpty ? nil : trimmedHash

    let effectiveFiles = filesByTorrentID[torrent.id] ?? torrent.files
    let parsedDir = parseDirectoryPath(torrent.downloadDir, doubleSlashMode: doubleSlashMode)

    var payloadRoots: Set<String> = []
    var resolvedFilePaths: Set<String> = []

    if let parsedDir {
      let trimmedName = torrent.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if let rootName = sanitizedSingleComponent(trimmedName) {
        let effectiveRoot = parsedDir.isCaseInsensitive ? rootName.lowercased() : rootName
        payloadRoots.insert(
          joinPath(directory: parsedDir.normalizedPath, relative: effectiveRoot)
        )
      }

      for file in effectiveFiles {
        try checkCancellation()
        guard
          let relComponents = sanitizedRelativeComponents(
            file.name, isWindowsPath: parsedDir.isCaseInsensitive
          ),
          let topLevel = relComponents.first
        else {
          continue
        }
        let effectiveComponents =
          parsedDir.isCaseInsensitive ? relComponents.map { $0.lowercased() } : relComponents
        let effectiveTopLevel = parsedDir.isCaseInsensitive ? topLevel.lowercased() : topLevel
        payloadRoots.insert(
          joinPath(directory: parsedDir.normalizedPath, relative: effectiveTopLevel)
        )
        let joinedRelative = effectiveComponents.joined(separator: "/")
        resolvedFilePaths.insert(
          joinPath(directory: parsedDir.normalizedPath, relative: joinedRelative)
        )
      }
    }

    return TorrentPayloadDescriptor(
      torrent: torrent,
      normalizedHash: normalizedHash,
      payloadRoots: payloadRoots,
      resolvedFilePaths: resolvedFilePaths
    )
  }

  private static func areNestingCompatible(_ lhs: [String], _ rhs: [String]) -> Bool {
    lhs.starts(with: rhs) || rhs.starts(with: lhs)
  }

  private static func normalizedPathComponents(_ rawDir: String) -> [String]? {
    parseDirectoryPath(rawDir)?.components
  }

  private static func parseDirectoryPath(
    _ rawDir: String,
    doubleSlashMode: DoubleSlashMode = .unc
  ) -> ParsedDirectoryPath? {
    let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }

    if hasLeadingMixedSlashPrefix(trimmed) {
      return nil
    }
    if trimmed.hasPrefix("\\\\") {
      guard !rawDir.hasSuffix(" ") else { return nil }
      return parseUNCPath(trimmed)
    }
    if trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") {
      if trimmed.contains("\\") {
        guard !rawDir.hasSuffix(" ") else { return nil }
        return parseUNCPath(trimmed)
      }
      switch doubleSlashMode {
      case .unc:
        guard !rawDir.hasSuffix(" ") else { return nil }
        return parseUNCPath(trimmed)
      case .posix:
        break
      case .ambiguous:
        return nil
      }
    }
    if trimmed.hasPrefix("\\") {
      return nil
    }
    if hasWindowsDrivePrefix(trimmed) {
      guard !rawDir.hasSuffix(" ") else { return nil }
      return parseWindowsDrivePath(trimmed)
    }
    if trimmed.hasPrefix("/") {
      guard
        let components = LocalFilePathResolver.absolutePathComponents(
          trimmed, expandTilde: false
        )
      else {
        return nil
      }
      let normalized = components.isEmpty ? "/" : "/\(components.joined(separator: "/"))"
      return ParsedDirectoryPath(
        normalizedPath: normalized,
        components: components,
        isCaseInsensitive: false
      )
    }
    guard !containsParentTraversal(trimmed) else { return nil }
    let components =
      trimmed
      .split { $0 == "/" || $0 == "\\" }
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    guard !components.isEmpty else { return nil }
    return ParsedDirectoryPath(
      normalizedPath: components.joined(separator: "/"),
      components: components,
      isCaseInsensitive: false
    )
  }

  private static func parseWindowsDrivePath(_ trimmed: String) -> ParsedDirectoryPath? {
    guard hasWindowsDriveRootPrefix(trimmed),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let driveLower = String(trimmed.prefix(1)).lowercased()
    let driveRoot = "\(driveLower):/"
    let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: 3)
    let rawComponents = trimmed[remainderStart...]
      .split { $0 == "/" || $0 == "\\" }
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }

    for component in rawComponents where !isValidWindowsComponent(component) {
      return nil
    }

    let foldedComponents = rawComponents.map { $0.lowercased() }
    let normalizedPath =
      foldedComponents.isEmpty
      ? driveRoot
      : "\(driveRoot)\(foldedComponents.joined(separator: "/"))"
    return ParsedDirectoryPath(
      normalizedPath: normalizedPath,
      components: [driveRoot] + foldedComponents,
      isCaseInsensitive: true
    )
  }

  private static func parseUNCPath(_ trimmed: String) -> ParsedDirectoryPath? {
    guard !trimmed.hasPrefix("\\\\\\"),
      !trimmed.hasPrefix("///"),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let afterPrefix = trimmed.index(trimmed.startIndex, offsetBy: 2)
    // Preserve empty segments for server/share validation so "\\server\\share" fails closed.
    let rawSegments = trimmed[afterPrefix...].split(
      omittingEmptySubsequences: false,
      whereSeparator: { $0 == "/" || $0 == "\\" }
    )
    guard rawSegments.count >= 2 else { return nil }

    let server = String(rawSegments[0])
    let share = String(rawSegments[1])
    guard isValidUNCServerComponent(server),
      isValidWindowsComponent(share),
      share != "."
    else {
      return nil
    }

    let restComponents =
      rawSegments
      .dropFirst(2)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    for component in restComponents where !isValidWindowsComponent(component) {
      return nil
    }

    let shareRoot = "//\(server.lowercased())/\(share.lowercased())"
    let foldedRest = restComponents.map { $0.lowercased() }
    let normalizedPath =
      foldedRest.isEmpty
      ? shareRoot
      : "\(shareRoot)/\(foldedRest.joined(separator: "/"))"
    return ParsedDirectoryPath(
      normalizedPath: normalizedPath,
      components: [shareRoot] + foldedRest,
      isCaseInsensitive: true
    )
  }

  private static func hasWindowsDrivePrefix(_ path: String) -> Bool {
    var iterator = path.makeIterator()
    guard let first = iterator.next(),
      first.isASCII && first.isLetter,
      let second = iterator.next(),
      second == ":"
    else {
      return false
    }
    return true
  }

  private static func hasWindowsDriveRootPrefix(_ path: String) -> Bool {
    var iterator = path.makeIterator()
    guard let first = iterator.next(),
      first.isASCII && first.isLetter,
      let second = iterator.next(),
      second == ":",
      let third = iterator.next(),
      third == "/" || third == "\\"
    else {
      return false
    }
    return true
  }

  private static func isValidWindowsComponent(_ component: String) -> Bool {
    !component.isEmpty
      && !component.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" || $0 == ":" })
      && component != ".."
      && !component.hasSuffix(" ")
      && !component.hasSuffix(".")
  }

  private static func isValidUNCServerComponent(_ component: String) -> Bool {
    isValidWindowsComponent(component) && component != "." && component != "?"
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

  private static func sanitizedRelativeComponents(
    _ rawPath: String,
    isWindowsPath: Bool = false
  ) -> [String]? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      !trimmed.contains("\0"),
      !trimmed.hasPrefix("/"),
      !trimmed.hasPrefix("\\"),
      !hasWindowsDriveRootPrefix(trimmed),
      !(isWindowsPath && hasWindowsDrivePrefix(trimmed)),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let components =
      trimmed
      .split { $0 == "/" || $0 == "\\" }
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }
    guard !components.isEmpty else { return nil }
    if isWindowsPath {
      guard !rawPath.hasSuffix(" "),
        !components.contains(where: { !isValidWindowsComponent($0) })
      else {
        return nil
      }
    }
    return components
  }

  private static func joinPath(directory: String, relative: String) -> String {
    if directory.hasSuffix("/") {
      return "\(directory)\(relative)"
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
public struct HardlinkInspectionSummary: Equatable, Sendable {
  /// Availability status of local filesystem inspection.
  public enum Availability: Equatable, Sendable {
    /// Local filesystem root could not be resolved or accessed.
    case unavailable
    /// No payload files were found at the expected local path.
    case notFound
    /// Payload files were stat-inspected successfully.
    case inspected
  }

  /// Inspection availability result.
  public let availability: Availability
  /// Total regular files inspected.
  public let inspectedFileCount: Int
  /// Count of files with external POSIX hardlinks (`st_nlink > 1`).
  public let hardlinkedFileCount: Int
  /// Maximum link count observed among inspected files.
  public let maxLinkCount: Int
  /// Sample file names with external hardlinks.
  public let sampleHardlinkedFiles: [String]
  /// True when inspection hit file count or directory depth limits.
  public let truncated: Bool

  /// Creates a `HardlinkInspectionSummary`.
  public init(
    availability: Availability,
    inspectedFileCount: Int,
    hardlinkedFileCount: Int,
    maxLinkCount: Int,
    sampleHardlinkedFiles: [String],
    truncated: Bool
  ) {
    self.availability = availability
    self.inspectedFileCount = inspectedFileCount
    self.hardlinkedFileCount = hardlinkedFileCount
    self.maxLinkCount = maxLinkCount
    self.sampleHardlinkedFiles = sampleHardlinkedFiles
    self.truncated = truncated
  }

  /// True when at least one externally hardlinked file was found.
  public var hasHardlinks: Bool {
    hardlinkedFileCount > 0
  }

  /// Summary representing an unavailable local path.
  public static let unavailable = HardlinkInspectionSummary(
    availability: .unavailable,
    inspectedFileCount: 0,
    hardlinkedFileCount: 0,
    maxLinkCount: 0,
    sampleHardlinkedFiles: [],
    truncated: false
  )

  /// Summary representing missing payload files on disk.
  public static let notFound = HardlinkInspectionSummary(
    availability: .notFound,
    inspectedFileCount: 0,
    hardlinkedFileCount: 0,
    maxLinkCount: 0,
    sampleHardlinkedFiles: [],
    truncated: false
  )
}

/// Aggregated hardlink inspection result across one or more torrents.
public struct BatchHardlinkInspectionSummary: Equatable, Sendable {
  /// Total regular files inspected across all targets.
  public let totalInspectedFiles: Int
  /// Total files possessing external hardlinks beyond the inspected batch.
  public let totalHardlinkedFiles: Int
  /// Count of torrents containing at least one externally hardlinked file.
  public let hardlinkedTorrentCount: Int
  /// Maximum link count observed.
  public let maxLinkCount: Int
  /// True when at least one target could be inspected on disk.
  public let hasAnyInspected: Bool
  /// True when at least one target's local path was unavailable.
  public let hasUnavailableTargets: Bool
  /// True when inspection hit traversal limits.
  public let truncated: Bool
  /// Sample file names exhibiting external hardlinks.
  public let sampleHardlinkedFiles: [String]

  /// Creates a `BatchHardlinkInspectionSummary`.
  public init(
    totalInspectedFiles: Int,
    totalHardlinkedFiles: Int,
    hardlinkedTorrentCount: Int,
    maxLinkCount: Int,
    hasAnyInspected: Bool,
    hasUnavailableTargets: Bool,
    truncated: Bool,
    sampleHardlinkedFiles: [String]
  ) {
    self.totalInspectedFiles = totalInspectedFiles
    self.totalHardlinkedFiles = totalHardlinkedFiles
    self.hardlinkedTorrentCount = hardlinkedTorrentCount
    self.maxLinkCount = maxLinkCount
    self.hasAnyInspected = hasAnyInspected
    self.hasUnavailableTargets = hasUnavailableTargets
    self.truncated = truncated
    self.sampleHardlinkedFiles = sampleHardlinkedFiles
  }

  /// True when at least one file has external hardlinks outside the batch.
  public var hasHardlinks: Bool {
    totalHardlinkedFiles > 0
  }

  /// Empty batch hardlink summary.
  public static let empty = BatchHardlinkInspectionSummary(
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
public enum HardlinkDetector: Sendable {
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
  public static func regularFileLinkCount(atPath path: String) -> Int? {
    regularFileStat(atPath: path)?.linkCount
  }

  /// Inspects a single torrent's local payload off the main thread for external hardlinks.
  public static func inspectTorrent(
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

  /// Inspects a batch of torrents off the main thread for external POSIX hardlinks.
  public static func inspectBatch(
    torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:],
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
