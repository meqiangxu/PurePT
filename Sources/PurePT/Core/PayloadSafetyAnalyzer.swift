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

  /// Returns target and sibling torrent IDs lacking `files` whose `downloadDir` may overlap.
  static func candidateSiblingIDsForFileInspection(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxCandidates: Int = 200
  ) -> [Int] {
    guard !targets.isEmpty, maxCandidates > 0 else { return [] }

    let targetDirComponents = targets.compactMap { normalizedPathComponents($0.downloadDir) }
    guard !targetDirComponents.isEmpty else { return [] }

    var selectedIDs: [Int] = []
    var seen = Set<Int>()

    for target in targets where target.files.isEmpty {
      if seen.insert(target.id).inserted {
        selectedIDs.append(target.id)
        if selectedIDs.count >= maxCandidates { return selectedIDs }
      }
    }

    let targetIDs = Set(targets.map(\.id))
    for candidate in allTorrents where !targetIDs.contains(candidate.id) && candidate.files.isEmpty
    {
      guard let candidateComponents = normalizedPathComponents(candidate.downloadDir) else {
        continue
      }
      let overlapsTargetDir = targetDirComponents.contains { targetComponents in
        areNestingCompatible(targetComponents, candidateComponents)
      }
      if overlapsTargetDir, seen.insert(candidate.id).inserted {
        selectedIDs.append(candidate.id)
        if selectedIDs.count >= maxCandidates { return selectedIDs }
      }
    }

    return selectedIDs
  }

  // MARK: - Private Normalization Helpers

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

    return []
  }

  private static func filePathsOverlappingRoots(
    filePaths: Set<String>,
    roots: Set<String>
  ) -> Set<String> {
    guard !filePaths.isEmpty, !roots.isEmpty else { return [] }
    var matches: Set<String> = []
    for filePath in filePaths {
      for root in roots {
        if filePath == root || isStrictPathPrefix(root, of: filePath) {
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

  /// Returns `st_nlink` for regular files (`S_IFREG`) only; returns `nil` for directories,
  /// symlinks, or inaccessible paths.
  static func regularFileLinkCount(atPath path: String) -> Int? {
    guard !path.isEmpty, !path.contains("\0") else { return nil }
    var info = stat()
    guard Darwin.lstat(path, &info) == 0 else { return nil }
    guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
    return Int(info.st_nlink)
  }

  static func inspectTorrent(
    _ torrent: Torrent,
    files: [TorrentFile]? = nil,
    profile: ServerProfile,
    homeDirectory: String = NSHomeDirectory(),
    maxFiles: Int = 2_000,
    maxDepth: Int = 16
  ) async -> HardlinkInspectionSummary {
    let explicitFiles = (files?.isEmpty == false) ? files : nil
    let torrentFiles = torrent.files.isEmpty ? nil : torrent.files
    let effectiveFiles = explicitFiles ?? torrentFiles

    return await Task.detached(priority: .utility) {
      inspectTorrentSync(
        downloadDir: torrent.downloadDir,
        torrentName: torrent.name,
        files: effectiveFiles,
        profile: profile,
        homeDirectory: homeDirectory,
        maxFiles: maxFiles,
        maxDepth: maxDepth
      )
    }.value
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

    return await Task.detached(priority: .utility) {
      var totalInspectedFiles = 0
      var totalHardlinkedFiles = 0
      var hardlinkedTorrentCount = 0
      var maxLinkCount = 0
      var hasAnyInspected = false
      var hasUnavailableTargets = false
      var truncated = false
      var samples: [String] = []

      for torrent in torrents {
        if Task.isCancelled { break }
        let explicitFiles = filesByTorrentID[torrent.id]
        let effectiveFiles =
          (explicitFiles?.isEmpty == false)
          ? explicitFiles
          : (torrent.files.isEmpty ? nil : torrent.files)

        let summary = inspectTorrentSync(
          downloadDir: torrent.downloadDir,
          torrentName: torrent.name,
          files: effectiveFiles,
          profile: profile,
          homeDirectory: homeDirectory,
          maxFiles: maxFilesPerTorrent,
          maxDepth: maxDepth
        )

        switch summary.availability {
        case .unavailable:
          hasUnavailableTargets = true
        case .notFound:
          break
        case .inspected:
          hasAnyInspected = true
          totalInspectedFiles += summary.inspectedFileCount
          totalHardlinkedFiles += summary.hardlinkedFileCount
          if summary.hasHardlinks {
            hardlinkedTorrentCount += 1
          }
          maxLinkCount = max(maxLinkCount, summary.maxLinkCount)
          truncated = truncated || summary.truncated
          for sample in summary.sampleHardlinkedFiles where samples.count < maxSampleCount {
            if !samples.contains(sample) {
              samples.append(sample)
            }
          }
        }
      }

      return BatchHardlinkInspectionSummary(
        totalInspectedFiles: totalInspectedFiles,
        totalHardlinkedFiles: totalHardlinkedFiles,
        hardlinkedTorrentCount: hardlinkedTorrentCount,
        maxLinkCount: maxLinkCount,
        hasAnyInspected: hasAnyInspected,
        hasUnavailableTargets: hasUnavailableTargets,
        truncated: truncated,
        sampleHardlinkedFiles: samples
      )
    }.value
  }

  // MARK: - Synchronous Off-Main Helpers

  private static func inspectTorrentSync(
    downloadDir: String,
    torrentName: String,
    files: [TorrentFile]?,
    profile: ServerProfile,
    homeDirectory: String,
    maxFiles: Int,
    maxDepth: Int
  ) -> HardlinkInspectionSummary {
    guard !Task.isCancelled else { return .unavailable }
    guard
      let baseDirectory = LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: downloadDir,
        profile: profile,
        homeDirectory: homeDirectory
      )
    else {
      return .unavailable
    }

    var isBaseDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: baseDirectory.path, isDirectory: &isBaseDir),
      isBaseDir.boolValue
    else {
      return .unavailable
    }

    if let files, !files.isEmpty {
      return inspectKnownFileList(files, within: baseDirectory, maxFiles: maxFiles)
    }

    guard
      let rootURL = LocalFilePathResolver.resolveRelativePath(torrentName, within: baseDirectory)
    else {
      return .notFound
    }
    return inspectUnlistedRoot(rootURL, maxFiles: maxFiles, maxDepth: maxDepth)
  }

  private static func inspectKnownFileList(
    _ files: [TorrentFile],
    within baseDirectory: URL,
    maxFiles: Int
  ) -> HardlinkInspectionSummary {
    var inspectedFileCount = 0
    var hardlinkedFileCount = 0
    var maxLinkCount = 0
    var samples: [String] = []
    var truncated = false
    let limit = max(1, maxFiles)

    for file in files {
      if Task.isCancelled { break }
      if inspectedFileCount >= limit {
        truncated = true
        break
      }
      guard
        let fileURL = LocalFilePathResolver.resolveRelativePath(file.name, within: baseDirectory)
      else {
        continue
      }
      guard let linkCount = regularFileLinkCount(atPath: fileURL.path) else {
        continue
      }
      inspectedFileCount += 1
      maxLinkCount = max(maxLinkCount, linkCount)
      if linkCount > 1 {
        hardlinkedFileCount += 1
        if samples.count < maxSampleCount {
          samples.append(fileURL.lastPathComponent)
        }
      }
    }

    guard inspectedFileCount > 0 else { return .notFound }
    return HardlinkInspectionSummary(
      availability: .inspected,
      inspectedFileCount: inspectedFileCount,
      hardlinkedFileCount: hardlinkedFileCount,
      maxLinkCount: maxLinkCount,
      sampleHardlinkedFiles: samples,
      truncated: truncated
    )
  }

  private static func inspectUnlistedRoot(
    _ rootURL: URL,
    maxFiles: Int,
    maxDepth: Int
  ) -> HardlinkInspectionSummary {
    var rootStat = stat()
    guard Darwin.lstat(rootURL.path, &rootStat) == 0 else {
      return .notFound
    }

    let rootType = rootStat.st_mode & S_IFMT
    if rootType == S_IFLNK {
      return .notFound
    }
    if rootType == S_IFREG {
      let linkCount = Int(rootStat.st_nlink)
      let hasHardlink = linkCount > 1
      return HardlinkInspectionSummary(
        availability: .inspected,
        inspectedFileCount: 1,
        hardlinkedFileCount: hasHardlink ? 1 : 0,
        maxLinkCount: linkCount,
        sampleHardlinkedFiles: hasHardlink ? [rootURL.lastPathComponent] : [],
        truncated: false
      )
    }
    guard rootType == S_IFDIR else {
      return .notFound
    }

    var inspectedFileCount = 0
    var hardlinkedFileCount = 0
    var maxLinkCount = 0
    var samples: [String] = []
    var truncated = false

    let limit = max(1, maxFiles)
    let depthLimit = max(0, maxDepth)
    var stack: [(url: URL, depth: Int)] = [(rootURL, 0)]
    let fileManager = FileManager.default

    while let current = stack.popLast() {
      if Task.isCancelled { break }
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
        if Task.isCancelled { break }
        if inspectedFileCount >= limit {
          truncated = true
          break
        }

        var childStat = stat()
        guard Darwin.lstat(child.path, &childStat) == 0 else { continue }
        let fileType = childStat.st_mode & S_IFMT

        if fileType == S_IFREG {
          let linkCount = Int(childStat.st_nlink)
          inspectedFileCount += 1
          maxLinkCount = max(maxLinkCount, linkCount)
          if linkCount > 1 {
            hardlinkedFileCount += 1
            if samples.count < maxSampleCount {
              samples.append(child.lastPathComponent)
            }
          }
        } else if fileType == S_IFDIR, current.depth < depthLimit {
          stack.append((child, current.depth + 1))
        }
      }

      if truncated { break }
    }

    guard inspectedFileCount > 0 else { return .notFound }
    return HardlinkInspectionSummary(
      availability: .inspected,
      inspectedFileCount: inspectedFileCount,
      hardlinkedFileCount: hardlinkedFileCount,
      maxLinkCount: maxLinkCount,
      sampleHardlinkedFiles: samples,
      truncated: truncated
    )
  }
}
