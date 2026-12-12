import Foundation

enum LocalFilePathResolver {
  static func normalizePOSIXPath(_ rawPath: String) -> String? {
    guard let components = absolutePathComponents(rawPath) else { return nil }
    return components.isEmpty ? "/" : "/\(components.joined(separator: "/"))"
  }

  static func absolutePathComponents(_ rawPath: String) -> [String]? {
    guard !rawPath.isEmpty,
      !rawPath.contains("\0"),
      rawPath.hasPrefix("/")
    else {
      return nil
    }

    if containsParentTraversal(rawPath) {
      return nil
    }

    let components =
      rawPath
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }

    return components
  }

  static func resolveBaseDirectory(downloadDir: String, profile: ServerProfile) -> URL? {
    guard let dirComponents = absolutePathComponents(downloadDir) else { return nil }

    var bestMatch: (remoteCount: Int, localPath: String)?
    for mapping in profile.remotePathMappings {
      guard let remoteComponents = absolutePathComponents(mapping.remotePrefix),
        let localNormalized = normalizePOSIXPath(mapping.localMountPrefix),
        dirComponents.starts(with: remoteComponents)
      else {
        continue
      }

      if let currentBest = bestMatch {
        if remoteComponents.count > currentBest.remoteCount {
          bestMatch = (remoteComponents.count, localNormalized)
        }
      } else {
        bestMatch = (remoteComponents.count, localNormalized)
      }
    }

    if let bestMatch {
      var url = URL(fileURLWithPath: bestMatch.localPath, isDirectory: true)
      for component in dirComponents.dropFirst(bestMatch.remoteCount) {
        url.appendPathComponent(component, isDirectory: true)
      }
      return url
    }

    guard profile.isLocal else { return nil }
    let normalizedDir = dirComponents.isEmpty ? "/" : "/\(dirComponents.joined(separator: "/"))"
    return URL(fileURLWithPath: normalizedDir, isDirectory: true)
  }

  static func resolveRelativePath(_ relativePath: String, within baseDirectory: URL) -> URL? {
    guard !relativePath.isEmpty,
      !relativePath.contains("\0"),
      !relativePath.hasPrefix("/"),
      !relativePath.hasPrefix("\\"),
      !containsParentTraversal(relativePath)
    else {
      return nil
    }

    let components =
      relativePath
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }

    guard !components.isEmpty else { return nil }

    var candidate = baseDirectory
    for (index, component) in components.enumerated() {
      let isLast = index == components.count - 1
      candidate.appendPathComponent(component, isDirectory: !isLast)
    }

    guard isStrictDescendant(candidate.standardizedFileURL, of: baseDirectory.standardizedFileURL)
    else {
      return nil
    }
    return candidate
  }

  static func isStrictDescendant(_ candidate: URL, of base: URL) -> Bool {
    let candidateComponents = candidate.standardizedFileURL.pathComponents
    let baseComponents = base.standardizedFileURL.pathComponents
    return candidateComponents.count > baseComponents.count
      && candidateComponents.starts(with: baseComponents)
  }

  static func resolveFileURL(
    downloadDir: String,
    relativePath: String,
    profile: ServerProfile
  ) -> URL? {
    guard let baseDirectory = resolveBaseDirectory(downloadDir: downloadDir, profile: profile)
    else {
      return nil
    }
    return resolveRelativePath(relativePath, within: baseDirectory)
  }

  static func resolveTorrentRoot(
    torrent: Torrent,
    profile: ServerProfile
  ) -> (targetURL: URL?, baseDirectory: URL)? {
    guard
      let baseDirectory = resolveBaseDirectory(
        downloadDir: torrent.downloadDir,
        profile: profile
      )
    else {
      return nil
    }
    let targetURL = resolveRelativePath(torrent.name, within: baseDirectory)
    return (targetURL: targetURL, baseDirectory: baseDirectory)
  }

  static func resolvePlayableFile(
    torrent: Torrent,
    entry: TorrentFileEntry,
    profile: ServerProfile,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
  ) -> URL? {
    guard entry.isCompleted else { return nil }
    guard
      let url = resolveFileURL(
        downloadDir: torrent.downloadDir,
        relativePath: entry.name,
        profile: profile
      )
    else {
      return nil
    }
    guard fileExists(url.path) else { return nil }
    return url
  }

  private static func containsParentTraversal(_ path: String) -> Bool {
    path
      .split { $0 == "/" || $0 == "\\" }
      .contains { $0 == ".." }
  }
}
