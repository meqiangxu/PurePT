import Darwin
import Foundation

/// Safe POSIX path normalization, remote-to-local path mapping, and symlink-traversal validation.
public enum LocalFilePathResolver {
  /// Expands leading `~` or `~/` using `homeDirectory`.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if `rawPath`
  /// actually requires tilde expansion.
  public static func expandingTildePath(
    _ rawPath: String,
    homeDirectory: String? = nil
  ) -> String {
    expandingTildePath(
      rawPath,
      homeDirectoryProvider: { homeDirectory ?? NSHomeDirectory() }
    )
  }

  static func expandingTildePath(
    _ rawPath: String,
    homeDirectoryProvider: () -> String
  ) -> String {
    guard !rawPath.contains("\0") else { return rawPath }
    if rawPath == "~" {
      return homeDirectoryProvider()
    }
    if rawPath.hasPrefix("~/") {
      let homeDirectory = homeDirectoryProvider()
      let normalizedHome =
        homeDirectory.count > 1 && homeDirectory.hasSuffix("/")
        ? String(homeDirectory.dropLast())
        : homeDirectory
      if normalizedHome == "/" {
        return String(rawPath.dropFirst())
      }
      return normalizedHome + String(rawPath.dropFirst())
    }
    return rawPath
  }

  /// Normalizes an absolute POSIX path, rejecting null bytes and `..` traversal segments.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if tilde
  /// expansion is enabled and needed.
  public static func normalizePOSIXPath(
    _ rawPath: String,
    expandTilde: Bool = false,
    homeDirectory: String? = nil
  ) -> String? {
    normalizePOSIXPath(
      rawPath,
      expandTilde: expandTilde,
      homeDirectoryProvider: { homeDirectory ?? NSHomeDirectory() }
    )
  }

  static func normalizePOSIXPath(
    _ rawPath: String,
    expandTilde: Bool,
    homeDirectoryProvider: () -> String
  ) -> String? {
    guard
      let components = absolutePathComponents(
        rawPath,
        expandTilde: expandTilde,
        homeDirectoryProvider: homeDirectoryProvider
      )
    else {
      return nil
    }
    return components.isEmpty ? "/" : "/\(components.joined(separator: "/"))"
  }

  /// Splits an absolute POSIX path into sanitized components, rejecting `..` traversal.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if tilde
  /// expansion is enabled and needed.
  public static func absolutePathComponents(
    _ rawPath: String,
    expandTilde: Bool = false,
    homeDirectory: String? = nil
  ) -> [String]? {
    absolutePathComponents(
      rawPath,
      expandTilde: expandTilde,
      homeDirectoryProvider: { homeDirectory ?? NSHomeDirectory() }
    )
  }

  static func absolutePathComponents(
    _ rawPath: String,
    expandTilde: Bool,
    homeDirectoryProvider: () -> String
  ) -> [String]? {
    guard !rawPath.isEmpty,
      !rawPath.contains("\0")
    else {
      return nil
    }

    let candidatePath =
      expandTilde
      ? expandingTildePath(rawPath, homeDirectoryProvider: homeDirectoryProvider)
      : rawPath

    guard candidatePath.hasPrefix("/"),
      !containsParentTraversal(candidatePath)
    else {
      return nil
    }

    let components =
      candidatePath
      .split(separator: "/", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." }

    return components
  }

  /// Resolves a user-entered local directory path into a directory `URL`.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if tilde
  /// expansion is needed.
  public static func expandedLocalDirectoryURL(
    _ rawPath: String,
    homeDirectory: String? = nil
  ) -> URL? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      let normalized = normalizePOSIXPath(
        trimmed,
        expandTilde: true,
        homeDirectory: homeDirectory
      )
    else {
      return nil
    }
    return URL(fileURLWithPath: normalized, isDirectory: true)
  }

  /// Maps a daemon download directory to a local `URL` via `profile.remotePathMappings`.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if tilde
  /// expansion is needed.
  public static func resolveBaseDirectory(
    downloadDir: String,
    profile: ServerProfile,
    homeDirectory: String? = nil
  ) -> URL? {
    resolveBaseDirectory(
      downloadDir: downloadDir,
      profile: profile,
      homeDirectoryProvider: { homeDirectory ?? NSHomeDirectory() }
    )
  }

  static func resolveBaseDirectory(
    downloadDir: String,
    profile: ServerProfile,
    homeDirectoryProvider: () -> String
  ) -> URL? {
    lazy var homeDirectory = homeDirectoryProvider()
    guard
      let dirComponents = absolutePathComponents(
        downloadDir,
        expandTilde: profile.isLocal,
        homeDirectoryProvider: { homeDirectory }
      )
    else {
      return nil
    }

    var bestMatch: (remoteCount: Int, localPath: String)?
    for mapping in profile.remotePathMappings {
      guard
        let remoteComponents = absolutePathComponents(
          mapping.remotePrefix,
          expandTilde: false,
          homeDirectoryProvider: { homeDirectory }
        ),
        dirComponents.starts(with: remoteComponents),
        let localNormalized = normalizePOSIXPath(
          mapping.localMountPrefix,
          expandTilde: true,
          homeDirectoryProvider: { homeDirectory }
        )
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

  /// Maps a local folder `URL` back to a daemon-side POSIX path via `profile.remotePathMappings`.
  ///
  /// When `homeDirectory` is `nil`, `NSHomeDirectory()` is resolved lazily only if tilde
  /// expansion is needed.
  public static func reverseMapLocalDirectory(
    _ localURL: URL,
    profile: ServerProfile,
    homeDirectory: String? = nil
  ) -> String? {
    reverseMapLocalDirectory(
      localURL,
      profile: profile,
      homeDirectoryProvider: { homeDirectory ?? NSHomeDirectory() }
    )
  }

  static func reverseMapLocalDirectory(
    _ localURL: URL,
    profile: ServerProfile,
    homeDirectoryProvider: () -> String
  ) -> String? {
    lazy var homeDirectory = homeDirectoryProvider()
    let standardizedPath = localURL.standardizedFileURL.path
    guard
      let localComponents = absolutePathComponents(
        standardizedPath,
        expandTilde: true,
        homeDirectoryProvider: { homeDirectory }
      )
    else {
      return nil
    }

    var bestMatch: (localCount: Int, remoteComponents: [String])?
    for mapping in profile.remotePathMappings {
      guard
        let mappingRemoteComponents = absolutePathComponents(
          mapping.remotePrefix,
          expandTilde: false,
          homeDirectoryProvider: { homeDirectory }
        ),
        let mappingLocalComponents = absolutePathComponents(
          mapping.localMountPrefix,
          expandTilde: true,
          homeDirectoryProvider: { homeDirectory }
        ),
        localComponents.starts(with: mappingLocalComponents)
      else {
        continue
      }

      if let currentBest = bestMatch {
        if mappingLocalComponents.count > currentBest.localCount {
          bestMatch = (mappingLocalComponents.count, mappingRemoteComponents)
        }
      } else {
        bestMatch = (mappingLocalComponents.count, mappingRemoteComponents)
      }
    }

    if let bestMatch {
      let combined = bestMatch.remoteComponents + localComponents.dropFirst(bestMatch.localCount)
      return combined.isEmpty ? "/" : "/\(combined.joined(separator: "/"))"
    }

    guard profile.isLocal else { return nil }
    return localComponents.isEmpty ? "/" : "/\(localComponents.joined(separator: "/"))"
  }

  /// Pre-resolved canonical representation of a local base directory.
  public struct ResolvedBaseDirectory: Equatable, Sendable {
    /// Original base directory URL.
    public let rawURL: URL
    /// Standardized base directory URL.
    public let standardizedURL: URL
    /// Canonical symlink-resolved base directory URL.
    public let canonicalURL: URL
    /// Path components of `canonicalURL`.
    public let canonicalComponents: [String]
  }

  /// Pre-resolves `baseDirectory` to its canonical symlink-free form for descendant validation.
  public static func preResolveBaseDirectory(_ baseDirectory: URL) -> ResolvedBaseDirectory? {
    let standardizedURL = baseDirectory.standardizedFileURL
    guard let canonicalURL = resolveCanonicalURLResolvingSymlinks(standardizedURL) else {
      return nil
    }
    let pathComponents = canonicalURL.pathComponents
    guard pathComponents.first == "/" else { return nil }
    return ResolvedBaseDirectory(
      rawURL: baseDirectory,
      standardizedURL: standardizedURL,
      canonicalURL: canonicalURL,
      canonicalComponents: Array(pathComponents.dropFirst())
    )
  }

  /// Resolves a relative path inside `preResolvedBase` while rejecting symlink escapes.
  public static func resolveRelativePathWithCanonical(
    _ relativePath: String,
    within preResolvedBase: ResolvedBaseDirectory,
    maxSymlinkHops: Int = 40
  ) -> (url: URL, canonicalURL: URL)? {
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

    var candidate = preResolvedBase.rawURL
    for (index, component) in components.enumerated() {
      let isLast = index == components.count - 1
      candidate.appendPathComponent(component, isDirectory: !isLast)
    }

    let candidateComponents = candidate.standardizedFileURL.pathComponents
    let baseComponents = preResolvedBase.standardizedURL.pathComponents
    guard candidateComponents.count > baseComponents.count,
      candidateComponents.starts(with: baseComponents)
    else {
      return nil
    }

    var resolvedComponents = preResolvedBase.canonicalComponents
    var pending = components
    var hops = 0

    while !pending.isEmpty {
      let component = pending.removeFirst()
      if component.isEmpty || component == "." {
        continue
      }
      if component == ".." {
        if !resolvedComponents.isEmpty {
          resolvedComponents.removeLast()
        }
        continue
      }

      let probePath =
        resolvedComponents.isEmpty
        ? "/\(component)"
        : "/\(resolvedComponents.joined(separator: "/"))/\(component)"

      var statInfo = stat()
      if lstat(probePath, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFLNK {
        hops += 1
        guard hops <= maxSymlinkHops else { return nil }
        guard
          let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: probePath)
        else {
          return nil
        }
        if destination.hasPrefix("/") {
          resolvedComponents.removeAll()
        }
        let targetComponents =
          destination
          .split(separator: "/", omittingEmptySubsequences: true)
          .map(String.init)
        pending = targetComponents + pending
      } else {
        resolvedComponents.append(component)
      }
    }

    guard resolvedComponents.count > preResolvedBase.canonicalComponents.count,
      resolvedComponents.starts(with: preResolvedBase.canonicalComponents)
    else {
      return nil
    }

    let finalPath =
      resolvedComponents.isEmpty ? "/" : "/\(resolvedComponents.joined(separator: "/"))"
    let canonicalURL = URL(fileURLWithPath: finalPath, isDirectory: false).standardizedFileURL
    return (url: candidate, canonicalURL: canonicalURL)
  }

  /// Resolves a relative path safely within `preResolvedBase`.
  public static func resolveRelativePath(
    _ relativePath: String,
    within preResolvedBase: ResolvedBaseDirectory
  ) -> URL? {
    resolveRelativePathWithCanonical(relativePath, within: preResolvedBase)?.url
  }

  /// Resolves a relative path safely within `baseDirectory`.
  public static func resolveRelativePath(_ relativePath: String, within baseDirectory: URL) -> URL?
  {
    guard let preResolvedBase = preResolveBaseDirectory(baseDirectory) else {
      return nil
    }
    return resolveRelativePath(relativePath, within: preResolvedBase)
  }

  /// Returns true when `candidate` is strictly contained within `base` after resolving symlinks.
  public static func isStrictDescendant(_ candidate: URL, of base: URL) -> Bool {
    let candidateComponents = candidate.standardizedFileURL.pathComponents
    let baseComponents = base.standardizedFileURL.pathComponents
    guard candidateComponents.count > baseComponents.count,
      candidateComponents.starts(with: baseComponents)
    else {
      return false
    }

    guard let resolvedCandidate = resolveCanonicalURLResolvingSymlinks(candidate),
      let resolvedBase = resolveCanonicalURLResolvingSymlinks(base)
    else {
      return false
    }

    let resolvedCandidateComponents = resolvedCandidate.pathComponents
    let resolvedBaseComponents = resolvedBase.pathComponents
    return resolvedCandidateComponents.count > resolvedBaseComponents.count
      && resolvedCandidateComponents.starts(with: resolvedBaseComponents)
  }

  /// Resolves symlinks along `url` up to `maxSymlinkHops` without requiring the target to exist.
  public static func resolveCanonicalURLResolvingSymlinks(
    _ url: URL,
    maxSymlinkHops: Int = 40
  ) -> URL? {
    let standardized = url.standardizedFileURL
    let rawComponents = standardized.pathComponents
    guard rawComponents.first == "/" else { return nil }

    var resolvedComponents: [String] = []
    var pending = Array(rawComponents.dropFirst())
    var hops = 0

    while !pending.isEmpty {
      let component = pending.removeFirst()
      if component.isEmpty || component == "." {
        continue
      }
      if component == ".." {
        if !resolvedComponents.isEmpty {
          resolvedComponents.removeLast()
        }
        continue
      }

      let probePath =
        resolvedComponents.isEmpty
        ? "/\(component)"
        : "/\(resolvedComponents.joined(separator: "/"))/\(component)"

      var statInfo = stat()
      if lstat(probePath, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFLNK {
        hops += 1
        guard hops <= maxSymlinkHops else { return nil }
        guard
          let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: probePath)
        else {
          return nil
        }
        if destination.hasPrefix("/") {
          resolvedComponents.removeAll()
        }
        let targetComponents =
          destination
          .split(separator: "/", omittingEmptySubsequences: true)
          .map(String.init)
        pending = targetComponents + pending
      } else {
        resolvedComponents.append(component)
      }
    }

    let finalPath =
      resolvedComponents.isEmpty ? "/" : "/\(resolvedComponents.joined(separator: "/"))"
    return URL(fileURLWithPath: finalPath, isDirectory: url.hasDirectoryPath).standardizedFileURL
  }

  /// Resolves a relative file path inside `downloadDir` using `profile` path mappings.
  public static func resolveFileURL(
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

  /// Resolves the local root directory or file URL and base directory for `torrent`.
  public static func resolveTorrentRoot(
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

  /// Resolves a completed torrent file `entry` to an existing local playable `URL`.
  public static func resolvePlayableFile(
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
